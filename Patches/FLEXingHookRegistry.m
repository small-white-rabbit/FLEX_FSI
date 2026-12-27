//
//  FLEXingHookRegistry.m
//  FlexPatch — 全局钩子仲裁实现
//

#import "FLEXingHookRegistry.h"
#import <stdlib.h>

@interface FLEXingHookOwner : NSObject
@property (nonatomic, copy) NSString *owner;
@property (nonatomic, assign) IMP installed;
@property (nonatomic, assign) IMP previous;
@property (nonatomic, assign) BOOL revoked;
/// 前驱写回口：撤销中间节点后，仲裁器把重算出的前驱回写给 trampoline 的读取位置。
@property (nonatomic, copy, nullable) void (^previousSink)(IMP previous);
@end

@implementation FLEXingHookOwner
@end

static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingHookChains(void) {
    static NSMutableDictionary *chains;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ chains = [NSMutableDictionary dictionary]; });
    return chains;
}

static NSLock *FLEXingHookLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSString *FLEXingHookKey(Class cls, SEL sel, BOOL isClassMethod) {
    if (!cls || !sel) return nil;
    const char *cn = class_getName(cls);
    if (!cn) return nil;
    return [NSString stringWithFormat:@"%c|%s|%s", isClassMethod ? 'M' : 'C', cn, sel_getName(sel)];
}

/// 只查 cls 本类方法表（不走继承链、不触发 +initialize）。
static Method FLEXingFindOwnMethod(Class cls, SEL sel) {
    if (!cls || !sel) return NULL;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == sel) { found = list[i]; break; }
    }
    free(list);
    return found;
}

Method FLEXingHookRegistryEnsureOwnMethod(Class cls, SEL sel, Method method) {
    if (!cls || !sel) return NULL;
    if (method && method_getName(method) != sel) return NULL;
    Method own = FLEXingFindOwnMethod(cls, sel);
    if (own) return own;
    if (!method) return NULL;
    IMP imp = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (!imp || !types) return NULL;
    // 继承方法落地到 cls 自身：此后 method_setImplementation / MSHookMessageEx 只改 cls，
    // 不会波及父类和其它未接管的兄弟子类。
    class_addMethod(cls, sel, imp, types);
    return FLEXingFindOwnMethod(cls, sel);
}

/// 重算链上每个存活 owner 的前驱并回写，返回重链后的链顶 IMP（无存活 owner 时返回 base）。
/// 撤销链中间节点后，上层 trampoline 才能跳过它，不会继续执行已停用的 Hook。
/// 前驱取「下方最近的、IMP 与自己不同的存活节点」，跳过中间已撤销节点；
/// 多个 owner 共用同一个 trampoline（转发引擎的 _objc_msgForward）时彼此不互指，避免自链递归。
/// 调用方必须已持有 FLEXingHookLock。
static IMP FLEXingHookRelinkLocked(NSMutableDictionary *chain) {
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    IMP base = (IMP)[chain[@"base"] pointerValue];
    IMP top = base;
    for (NSUInteger i = 0; i < owners.count; i++) {
        FLEXingHookOwner *entry = owners[i];
        if (entry.revoked || !entry.installed) continue;
        IMP previous = base;
        for (NSInteger j = (NSInteger)i - 1; j >= 0; j--) {
            FLEXingHookOwner *below = owners[(NSUInteger)j];
            if (below.revoked || !below.installed) continue;
            if (below.installed != entry.installed) { previous = below.installed; break; }
        }
        if (entry.previous != previous) {
            entry.previous = previous;
            void (^sink)(IMP) = entry.previousSink;
            if (sink) sink(previous);
        }
        top = entry.installed;
    }
    return top;
}

/// 方法当前 IMP 是否仍在仲裁链手里（base 或某个 owner 的 installed）。
/// 外部模块（例如 MotionAdShield）直接 method_setImplementation 抢到链顶时，
/// 还原绝不能把它的钩子覆盖成链上的过期实现。
static BOOL FLEXingHookChainOwnsIMPLocked(NSMutableDictionary *chain, IMP imp) {
    if (!imp) return NO;
    if (imp == (IMP)[chain[@"base"] pointerValue]) return YES;
    for (FLEXingHookOwner *e in chain[@"owners"]) {
        if (e.installed == imp) return YES;
    }
    return NO;
}

IMP FLEXingHookRegistryInstall(Method method, Class cls, SEL sel, BOOL isClassMethod,
                               NSString *owner, IMP hookIMP) {
    if (!method || !cls || !sel || !hookIMP || owner.length == 0) return NULL;
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NULL;

    NSLock *lock = FLEXingHookLock();
    [lock lock];
    // 防御性收口：即便调用方传了继承 Method，也必须落到 cls 本类 Method 上再改，
    // 保证链 key（cls）与 chain[@"method"] 指向同一个类的方法表。
    method = FLEXingHookRegistryEnsureOwnMethod(cls, sel, method);
    if (!method) { [lock unlock]; return NULL; }
    IMP current = method_getImplementation(method);
    NSMutableDictionary *chain = FLEXingHookChains()[key];
    if (!chain) {
        chain = [@{
            @"base": [NSValue valueWithPointer:current],
            @"method": [NSValue valueWithPointer:method],
            @"owners": [NSMutableArray array],
        } mutableCopy];
        FLEXingHookChains()[key] = chain;
    } else {
        // 已有链必须继续作用在同一个本类 Method 上，绝不跨类串链。
        Method chainedMethod = (Method)[chain[@"method"] pointerValue];
        if (chainedMethod != method) { [lock unlock]; return NULL; }
    }
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    // 链上已无存活 owner、方法 IMP 又被外部模块接管：以当前 IMP 作为新的还原基准，
    // 避免还原时跨过外部钩子写回旧 base。
    BOOL hasLiveOwner = NO;
    for (FLEXingHookOwner *e in owners) if (!e.revoked) { hasLiveOwner = YES; break; }
    if (!hasLiveOwner && current != (IMP)[chain[@"base"] pointerValue]) {
        chain[@"base"] = [NSValue valueWithPointer:current];
        [owners removeAllObjects];
    }
    // 同一 owner 重复安装：不叠加，直接把上次那条置为 revoked，避免自链递归。
    for (FLEXingHookOwner *old in owners) {
        if ([old.owner isEqualToString:owner] && !old.revoked) old.revoked = YES;
    }
    FLEXingHookOwner *entry = [FLEXingHookOwner new];
    entry.owner = owner;
    entry.installed = hookIMP;
    entry.previous = current;
    [owners addObject:entry];
    method_setImplementation(method, hookIMP);
    // 重复安装把同名旧节点置为 revoked 后，可能留下「已撤销节点夹在存活节点中间」的旧绑定，
    // 这里统一重链一次；新节点真正可用的前驱由重链结果决定（正常情况就是 current）。
    FLEXingHookRelinkLocked(chain);
    IMP effectivePrevious = entry.previous;
    [lock unlock];
    return effectivePrevious;
}

void FLEXingHookRegistrySetPreviousSink(Class cls, SEL sel, BOOL isClassMethod, NSString *owner,
                                        void (^sink)(IMP previous)) {
    if (!cls || !sel || owner.length == 0 || !sink) return;
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return;

    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSMutableDictionary *chain = FLEXingHookChains()[key];
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    for (FLEXingHookOwner *e in owners.reverseObjectEnumerator) {
        if (!e.revoked && [e.owner isEqualToString:owner]) { e.previousSink = sink; break; }
    }
    [lock unlock];
}

BOOL FLEXingHookRegistryRestore(Class cls, SEL sel, BOOL isClassMethod, NSString *owner) {
    if (!cls || !sel || owner.length == 0) return NO;
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NO;

    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSMutableDictionary *chain = FLEXingHookChains()[key];
    NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    if (!owners) { [lock unlock]; return NO; }

    FLEXingHookOwner *mine = nil;
    for (FLEXingHookOwner *e in owners.reverseObjectEnumerator) {
        if (!e.revoked && [e.owner isEqualToString:owner]) { mine = e; break; }
    }
    if (!mine) {
        for (FLEXingHookOwner *e in owners.reverseObjectEnumerator) {
            if ([e.owner isEqualToString:owner]) { mine = e; break; }
        }
    }
    if (!mine) { [lock unlock]; return NO; }

    Method m = (Method)[chain[@"method"] pointerValue];
    if (!m) { [lock unlock]; return NO; }

    mine.revoked = YES;
    // 关键：无论撤销的是链顶还是中间节点，都要重链存活节点的前驱。
    // 只标记 revoked 而不重链时，撤销中间节点后上层的 trampoline 仍会调用到它，
    // 表现为「规则已停用但 Hook 还在执行」。
    IMP newTop = FLEXingHookRelinkLocked(chain);
    // 只有当前 IMP 仍属于本链时才改写：被外部模块抢到链顶时保持原样，不动别人的钩子。
    if (FLEXingHookChainOwnsIMPLocked(chain, method_getImplementation(m)) &&
        method_getImplementation(m) != newTop) {
        method_setImplementation(m, newTop);
    }

    // 清掉已撤销记录；全空就删链。存活节点顺序保持不变，前驱绑定已在上一步重算。
    NSMutableArray *keep = [NSMutableArray array];
    for (FLEXingHookOwner *e in owners) if (!e.revoked) [keep addObject:e];
    if (keep.count == 0) {
        [FLEXingHookChains() removeObjectForKey:key];
    } else {
        chain[@"owners"] = keep;
    }
    [lock unlock];
    return YES;
}

BOOL FLEXingHookRegistryHasLiveChain(Class cls, SEL sel, BOOL isClassMethod) {
    NSString *key = FLEXingHookKey(cls, sel, isClassMethod);
    if (key.length == 0) return NO;
    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSDictionary *chain = FLEXingHookChains()[key];
    NSArray<FLEXingHookOwner *> *owners = chain[@"owners"];
    BOOL live = NO;
    for (FLEXingHookOwner *e in owners) {
        if (!e.revoked && e.installed) { live = YES; break; }
    }
    [lock unlock];
    return live;
}

NSDictionary<NSString *, id> *FLEXingHookRegistryDiagnostics(void) {
    NSLock *lock = FLEXingHookLock();
    [lock lock];
    NSMutableArray *chains = [NSMutableArray array];
    NSMutableArray *conflicts = [NSMutableArray array];
    for (NSString *key in FLEXingHookChains()) {
        NSMutableDictionary *chain = FLEXingHookChains()[key];
        NSMutableArray<FLEXingHookOwner *> *owners = chain[@"owners"];
        NSMutableArray *rows = [NSMutableArray array];
        NSInteger live = 0;
        for (FLEXingHookOwner *e in owners) {
            [rows addObject:@{
                @"owner": e.owner ?: @"",
                @"revoked": @(e.revoked),
                @"installed": @((uintptr_t)e.installed),
            }];
            if (!e.revoked) live++;
        }
        [chains addObject:@{ @"key": key, @"liveOwners": @(live), @"owners": rows }];
        if (live > 1) [conflicts addObject:@{ @"key": key, @"liveOwners": @(live) }];
    }
    [lock unlock];
    return @{
        @"chainCount": @(chains.count),
        @"conflictCount": @(conflicts.count),
        @"conflicts": conflicts,
        @"chains": chains,
    };
}