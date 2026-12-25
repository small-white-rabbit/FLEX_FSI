//
//  FLEXingLaunchFlowSkipper.m
//  FlexPatch — 启动广告流程级跳过实现
//
//  反射安全约定（与项目既有模块一致）：
//  · 枚举方法只用 class_copyMethodList + class_getSuperclass，不用 class_getInstanceMethod /
//    class_getClassMethod / isSubclassOfClass:，避免触发 +initialize 或消息转发；
//  · 不直接 object_getIvar 解引用 ivar，delegate 读取前校验 getter 签名并包 @try；
//  · 所有钩子经 FLEXingHookRegistryInstall / Restore 安装与撤销；
//  · 只处理非浮点、非结构体/联合/数组、非变参危险签名（用户参数 ≤ 6），block 先 copy 再异步调用。
//

#import "FLEXingLaunchFlowSkipper.h"
#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingHookRegistry.h"
#import "FLEXingRuleModel.h"
#import "FLEXingLaunchGuard.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingPackManager.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <strings.h>
#import <stdlib.h>
#import <stdint.h>

static NSString * const kLFSStateFileName = @"com.github.devnoname120.flexing.launchflow.plist";
static const NSTimeInterval kLFSStableDelay = 8.0;
static const NSUInteger kLFSMaxTotalHooks = 48;
static const NSUInteger kLFSMaxClassesScanned = 450;
static const NSInteger kLFSMaxGateCallsPerMethod = 200;
static const NSInteger kLFSMaxHomeCalls = 4;

#pragma mark - 内部状态

@interface FLEXingLFSHookRecord : NSObject
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) Class registryClass;
@property (nonatomic, assign) SEL selector;
@property (nonatomic, assign) BOOL isClassMethod;
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *owner;
@property (nonatomic, copy) NSString *role;
@property (nonatomic, copy) NSString *label;
@end

@implementation FLEXingLFSHookRecord
@end

static NSLock *gLFSLock = nil;
static NSMutableArray<FLEXingLFSHookRecord *> *gLFSHooks = nil;
static NSMutableSet<NSString *> *gLFSHookKeys = nil;
static NSMapTable *gLFSCallbackHistory = nil;   // weak receiver -> { selName: uptime }
static NSMapTable *gLFSHomeHistory = nil;       // weak receiver -> { selName: uptime }
static NSMutableDictionary<NSString *, NSNumber *> *gLFSGateHitsByKey = nil;

static volatile int32_t gLFSActiveFlag = 0;     // 原子读，热路径首道闸
static BOOL gLFSWindowOpen = NO;                // 仅主线程读写
static NSString *gLFSBundleID = nil;
static NSUInteger gLFSGeneration = 0;
static NSString *gLFSConfigSignature = nil;
static NSTimeInterval gLFSWindowSeconds = 12.0;
static NSInteger gLFSMaxStageSkips = 8;

static NSInteger gLFSStageSkips = 0;
static NSInteger gLFSGateBlocks = 0;
static NSInteger gLFSRouteIntercepts = 0;
static NSInteger gLFSBlockCallbacks = 0;
static NSInteger gLFSDelegateCallbacks = 0;
static NSInteger gLFSHomeCalls = 0;
static NSInteger gLFSAlreadyHome = 0;
static NSInteger gLFSCallbackSuppressed = 0;

static BOOL gLFSStateChecked = NO;
static BOOL gLFSCooldown = NO;
static BOOL gLFSPendingMarked = NO;
static BOOL gLFSDarwinRegistered = NO;
static NSString *gLFSDowngradeNote = nil;
static NSMutableArray<NSString *> *gLFSLog = nil;

static NSDictionary *gLFSFlowSnapshot = nil;
static NSArray<NSDictionary *> *gLFSCompPatterns = nil;
static NSArray<NSDictionary *> *gLFSHomePatterns = nil;
static NSArray<NSDictionary *> *gLFSExactHomes = nil;
static NSSet<NSString *> *gLFSFlowClasses = nil;
static NSMutableSet<NSString *> *gLFSHintCompletionNames = nil; // 精确线索里核验过的安全结束/失败回调 selector 名（只用于查找，不装钩）
static NSInteger gLFSHintHookCount = 0;

static void FLEXingLFSNote(NSString *event, NSString *detail);
static void FLEXingLFSPublishWindowOpen(BOOL open);

static void FLEXingLFSEnsureGlobals(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLFSLock = [NSLock new];
        gLFSHooks = [NSMutableArray array];
        gLFSHookKeys = [NSMutableSet set];
        gLFSCallbackHistory = [NSMapTable weakToStrongObjectsMapTable];
        gLFSHomeHistory = [NSMapTable weakToStrongObjectsMapTable];
        gLFSLog = [NSMutableArray array];
        gLFSCompPatterns = @[];
        gLFSHomePatterns = @[];
        gLFSExactHomes = @[];
        gLFSFlowClasses = [NSSet set];
        gLFSFlowSnapshot = @{};
        gLFSHintCompletionNames = [NSMutableSet set];
    });
}

static void FLEXingLFSNote(NSString *event, NSString *detail) {
    FLEXingTraceLaunch(event, detail ?: @"");
    @synchronized ([NSNull null]) {
        if (!gLFSLog) gLFSLog = [NSMutableArray array];
        [gLFSLog addObject:[NSString stringWithFormat:@"%@ %@", event ?: @"", detail ?: @""]];
        while (gLFSLog.count > 32) [gLFSLog removeObjectAtIndex:0];
    }
}

static NSTimeInterval FLEXingLFSUptime(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

#pragma mark - 类与方法查找（纯运行时，不触发转发）

static BOOL FLEXingLFSIsSystemClassName(const char *cn) {
    if (!cn) return YES;
    return strncmp(cn, "NS", 2) == 0 || strncmp(cn, "UI", 2) == 0 || strncmp(cn, "_UI", 3) == 0 ||
           strncmp(cn, "_NS", 3) == 0 || strncmp(cn, "CA", 2) == 0 || strncmp(cn, "WK", 2) == 0 ||
           strncmp(cn, "OS", 2) == 0 || strncmp(cn, "Swift", 5) == 0;
}

static Method FLEXingLFSFindMethod(Class startCls, SEL sel, BOOL isClassMethod,
                                   BOOL stopAtSystem, Class *outOwner) {
    if (!startCls || !sel) return NULL;
    Class cls = startCls;
    Class rootMeta = object_getClass(NSObject.class);
    NSInteger guard = 0;
    while (cls && guard++ < 10) {
        const char *cn = class_getName(cls);
        if (stopAtSystem && FLEXingLFSIsSystemClassName(cn)) return NULL;
        unsigned int count = 0;
        Method *list = class_copyMethodList(cls, &count);
        Method found = NULL;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(list[i]) == sel) { found = list[i]; break; }
        }
        free(list);
        if (found) {
            if (outOwner) *outOwner = cls;
            return found;
        }
        if (isClassMethod && cls == rootMeta) break;
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static char FLEXingLFSFirstCharAfterQualifiers(const char *raw) {
    if (!raw) return 0;
    NSUInteger i = 0;
    while (raw[i] && strchr("rnNoORV", raw[i])) i++;
    return raw[i];
}

static NSString *FLEXingLFSStrippedType(Method m, unsigned int index, BOOL isReturn) {
    char buf[128] = {0};
    if (isReturn) method_getReturnType(m, buf, sizeof(buf));
    else method_getArgumentType(m, index, buf, sizeof(buf));
    NSUInteger i = 0;
    while (buf[i] && strchr("rnNoORV", buf[i])) i++;
    if (buf[i] == 0) return @"";
    return [NSString stringWithUTF8String:buf + i] ?: @"";
}

static char FLEXingLFSReturnChar(Method m) {
    char rt[32] = {0};
    method_getReturnType(m, rt, sizeof(rt));
    return FLEXingLFSFirstCharAfterQualifiers(rt);
}

static BOOL FLEXingLFSIntegralType(char t) {
    return t != 0 && strchr("cCsSiIlLqQB", t) != NULL;
}

/// 校验方法签名是否适合用固定 6 槽位 block IMP 接管。
static BOOL FLEXingLFSSafeABI(Method m, NSString *role, NSUInteger *outUserArgc,
                              NSArray<NSString *> **outArgTypes, char *outRetChar) {
    if (!m) return NO;
    char rt = FLEXingLFSReturnChar(m);
    if (rt == 'f' || rt == 'd' || rt == '{' || rt == '(' || rt == '[' || rt == '?' || rt == 0) return NO;
    if ([role isEqualToString:@"adGate"]) {
        if (rt != 'B' && rt != 'c') return NO;
    } else if ([role isEqualToString:@"sourceLoad"]) {
        if (rt != '@') return NO;
    } else if (!([role isEqualToString:@"stageEntry"])) {
        if (rt != 'v') return NO;
    }
    unsigned int argcAll = method_getNumberOfArguments(m);
    if (argcAll < 2) return NO;
    NSUInteger userArgc = argcAll - 2;
    NSUInteger maxAllowed = [role isEqualToString:@"adGate"] ? 2 : ([role isEqualToString:@"sourceLoad"] ? 4 : 6);
    if (userArgc > maxAllowed) return NO;
    NSMutableArray<NSString *> *types = [NSMutableArray arrayWithCapacity:userArgc];
    for (unsigned int a = 2; a < argcAll; a++) {
        NSString *enc = FLEXingLFSStrippedType(m, a, NO);
        if (enc.length == 0) return NO;
        char t = enc.UTF8String ? enc.UTF8String[0] : 0;
        BOOL ok = (t == '@' || t == '#' || t == ':' || t == '*' || t == '^' || FLEXingLFSIntegralType(t));
        if (!ok) return NO;
        [types addObject:enc];
    }
    if (outUserArgc) *outUserArgc = userArgc;
    if (outArgTypes) *outArgTypes = types;
    if (outRetChar) *outRetChar = rt;
    return YES;
}

#pragma mark - 模式匹配（与 Python 测试镜像一致）

/// 与 FLEXingInferTokens / inference_mirror.infer_tokens 一致的 camelCase 分词。
static NSSet<NSString *> *FLEXingLFSTokens(NSString *text) {
    NSMutableSet<NSString *> *toks = [NSMutableSet set];
    if (text.length == 0) return toks;
    NSMutableString *cur = [NSMutableString string];
    unichar prev = 0;
    NSUInteger n = text.length;
    for (NSUInteger i = 0; i < n; i++) {
        unichar ch = [text characterAtIndex:i];
        BOOL asciiLower = (ch >= 'a' && ch <= 'z');
        BOOL asciiUpper = (ch >= 'A' && ch <= 'Z');
        BOOL digit = (ch >= '0' && ch <= '9');
        BOOL ok = asciiLower || asciiUpper || digit || ch >= 0x80;
        if (!ok) {
            if (cur.length > 0) [toks addObject:cur.lowercaseString];
            [cur setString:@""];
            prev = ch;
            continue;
        }
        BOOL cu = asciiUpper;
        BOOL pl = (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9');
        BOOL pu = (prev >= 'A' && prev <= 'Z');
        BOOL nl = NO;
        if (i + 1 < n) {
            unichar nx = [text characterAtIndex:i + 1];
            nl = (nx >= 'a' && nx <= 'z');
        }
        if (cur.length > 0 && ((cu && pl) || (cu && pu && nl))) {
            [toks addObject:cur.lowercaseString];
            [cur setString:@""];
        }
        [cur appendFormat:@"%C", ch];
        prev = ch;
    }
    if (cur.length > 0) [toks addObject:cur.lowercaseString];
    return toks;
}

static BOOL FLEXingLFSStringContainsAny(NSString *haystack, NSArray<NSString *> *needles) {
    if (needles.count == 0) return NO;
    for (NSString *s in needles) {
        if ([s isKindOfClass:NSString.class] && s.length > 0 && [haystack containsString:s]) return YES;
    }
    return NO;
}

static BOOL FLEXingLFSPatternMatchOne(NSDictionary *pat, NSString *selLower, NSSet *tokens,
                                      char ret, NSUInteger userArgc) {
    NSString *role = pat[@"role"];
    (void)role;
    NSArray *retChars = pat[@"returnChars"];
    if ([retChars isKindOfClass:NSArray.class] && retChars.count > 0) {
        NSString *rc = [NSString stringWithFormat:@"%c", ret];
        if (![retChars containsObject:rc]) return NO;
    }
    NSInteger maxParams = [pat[@"maxParams"] respondsToSelector:@selector(integerValue)] ? [pat[@"maxParams"] integerValue] : 2;
    if ((NSInteger)userArgc > maxParams) return NO;

    NSArray *tokensAll = pat[@"tokensAll"] ?: @[];
    for (NSString *t in tokensAll) {
        if ([tokens containsObject:t]) continue;
        if ([t isEqualToString:@"ad"] && [tokens containsObject:@"ads"]) continue;
        if ([t isEqualToString:@"ads"] && [tokens containsObject:@"ad"]) continue;
        return NO;
    }
    for (NSString *t in pat[@"tokensNot"] ?: @[]) {
        if ([tokens containsObject:t]) return NO;
    }
    NSArray *tokensAny = pat[@"tokensAny"] ?: @[];
    if (tokensAny.count > 0) {
        BOOL hit = NO;
        for (NSString *t in tokensAny) {
            if ([tokens containsObject:t] ||
                ([t isEqualToString:@"ad"] && [tokens containsObject:@"ads"]) ||
                ([t isEqualToString:@"ads"] && [tokens containsObject:@"ad"])) {
                hit = YES;
                break;
            }
        }
        if (!hit) return NO;
    }
    NSArray *subAny = pat[@"substringsAny"] ?: @[];
    if (subAny.count > 0 && !FLEXingLFSStringContainsAny(selLower, subAny)) return NO;
    return YES;
}

static NSInteger FLEXingLFSMatchPatternScore(NSArray<NSDictionary *> *patterns, NSString *role,
                                             NSString *selName, char ret, NSUInteger userArgc) {
    NSString *selLower = selName.lowercaseString ?: @"";
    NSSet *tokens = nil;
    NSInteger best = 0;
    for (NSDictionary *pat in patterns) {
        if (![pat isKindOfClass:NSDictionary.class]) continue;
        if (![pat[@"role"] isEqualToString:role]) continue;
        if (tokens == nil) tokens = FLEXingLFSTokens(selName);
        if (FLEXingLFSPatternMatchOne(pat, selLower, tokens, ret, userArgc)) {
            NSInteger sc = [pat[@"score"] integerValue];
            if (sc > best) best = sc;
        }
    }
    return best;
}

#pragma mark - Block 安全调用（只调 void 返回、0 参或 1 个安全参数）

struct FLEXingLFSBlockDescriptor {
    unsigned long reserved;
    unsigned long size;
    const void *rest[1];
};
struct FLEXingLFSBlockLiteral {
    void *isa;
    int flags;
    int reserved;
    void (*invoke)(void *, ...);
    struct FLEXingLFSBlockDescriptor *descriptor;
};

static BOOL FLEXingLFSInvokeSafeBlock(id block) {
    if (!block) return NO;
    @try {
        struct FLEXingLFSBlockLiteral *lit = (__bridge struct FLEXingLFSBlockLiteral *)block;
        const int kHasCopyDispose = (1 << 25), kHasSignature = (1 << 30);
        if (!(lit->flags & kHasSignature) || !lit->descriptor) return NO;
        const void **slot = (const void **)&lit->descriptor->rest[0];
        if (lit->flags & kHasCopyDispose) slot += 2;
        const char *sig = (const char *)(*slot);
        if (!sig) return NO;
        NSMethodSignature *ms = [NSMethodSignature signatureWithObjCTypes:sig];
        if (!ms || ms.numberOfArguments < 1) return NO;
        const char *retT = [ms methodReturnType];
        if (FLEXingLFSFirstCharAfterQualifiers(retT) != 'v') return NO;
        NSUInteger argc = ms.numberOfArguments - 1;
        if (argc == 0) {
            ((void (^)(void))block)();
            return YES;
        }
        if (argc == 1) {
            const char *t = [ms getArgumentTypeAtIndex:1];
            char tc = FLEXingLFSFirstCharAfterQualifiers(t);
            if (FLEXingLFSIntegralType(tc)) {
                ((void (^)(long))block)(0);
                return YES;
            }
            if (tc == '@') {
                ((void (^)(id))block)(nil);
                return YES;
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 开屏类判定与首页可见性

static BOOL FLEXingLFSStrongLaunchClassName(NSString *cn, NSString *bundleID, NSSet *extraClasses) {
    if (cn.length == 0) return NO;
    if ([cn hasPrefix:@"FLEX"] || [cn hasPrefix:@"UI"] || [cn hasPrefix:@"_UI"] ||
        [cn hasPrefix:@"NS"] || [cn hasPrefix:@"_NS"]) return NO;
    if ([extraClasses containsObject:cn]) return YES;
    if (FLEXingPackIsLaunchClass(bundleID, cn)) return YES;
    NSString *low = cn.lowercaseString;
    static NSArray<NSString *> *strongTokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        strongTokens = @[@"splash", @"kaiping", @"launchad", @"startupad", @"startad",
                         @"openscreenad", @"openad", @"flashscreen", @"welcomead", @"spad"];
    });
    for (NSString *t in strongTokens) {
        if ([low containsString:t]) return YES;
    }
    return NO;
}

static BOOL FLEXingLFSStrongLaunchObjectClass(id obj, NSString *bundleID) {
    if (!obj) return NO;
    Class cls = object_getClass(obj);
    for (NSInteger i = 0; i < 6 && cls; i++) {
        NSString *cn = @(class_getName(cls) ?: "");
        if (FLEXingLFSStrongLaunchClassName(cn, bundleID, gLFSFlowClasses)) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

static UIViewController *FLEXingLFSTopPresented(UIViewController *vc) {
    UIViewController *cur = vc;
    for (NSInteger i = 0; i < 8 && cur.presentedViewController; i++) {
        cur = cur.presentedViewController;
    }
    return cur;
}

/// 仅主线程调用。只要有一个正常窗口 root 非空且顶层 modal 不是强开屏广告类，即认为已到首页。
static BOOL FLEXingLFSHomeAlreadyVisible(NSString *bundleID) {
    @try {
        NSArray<UIWindow *> *wins = UIApplication.sharedApplication.windows;
        BOOL anyRoot = NO;
        for (UIWindow *w in wins) {
            if (!w || w.hidden || w.alpha < 0.01) continue;
            NSString *wcn = NSStringFromClass(object_getClass(w)) ?: @"";
            if ([wcn hasPrefix:@"FLEX"]) continue;
            UIViewController *root = w.rootViewController;
            if (!root) continue;
            UIViewController *top = FLEXingLFSTopPresented(root);
            if (FLEXingLFSStrongLaunchObjectClass(top, bundleID) ||
                FLEXingLFSStrongLaunchObjectClass(root, bundleID)) {
                return NO;
            }
            // 修正误判：冷启动先把通用 root 放出来、再 present 一个类名不带 splash 的广告 modal
            // （如 XXAdvertVC / XXAdViewController）时，旧逻辑只看强开屏类名会误判为「已到首页」，
            // 进而压制后续 homeTransition 推进。顶层 modal 命中开屏/广告载体语义也不算到首页。
            if (top != root && FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(object_getClass(top)) ?: @"")) {
                return NO;
            }
            anyRoot = YES;
        }
        return anyRoot;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static id FLEXingLFSSafeDelegate(id obj) {
    if (!obj) return nil;
    Class cls = object_getClass(obj);
    for (NSString *key in @[@"delegate", @"adDelegate", @"splashDelegate"]) {
        SEL getter = NSSelectorFromString(key);
        Method m = FLEXingLFSFindMethod(cls, getter, NO, YES, NULL);
        if (!m || FLEXingLFSReturnChar(m) != '@' || method_getNumberOfArguments(m) != 2) continue;
        @try {
            id d = ((id (*)(id, SEL))objc_msgSend)(obj, getter);
            if (d && d != obj) return d;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

#pragma mark - 原实现调用（精确参数个数）

static void FLEXingLFSCallOriginalVoid(IMP imp, id self_, SEL sel, NSUInteger argc, const uintptr_t *s) {
    if (!imp) return;
    switch (argc) {
        case 0: ((void (*)(id, SEL))imp)(self_, sel); break;
        case 1: ((void (*)(id, SEL, uintptr_t))imp)(self_, sel, s[0]); break;
        case 2: ((void (*)(id, SEL, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1]); break;
        case 3: ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2]); break;
        case 4: ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3]); break;
        case 5: ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3], s[4]); break;
        default: ((void (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3], s[4], s[5]); break;
    }
}

static long FLEXingLFSCallOriginalLong(IMP imp, id self_, SEL sel, NSUInteger argc, const uintptr_t *s) {
    if (!imp) return 0;
    switch (argc) {
        case 0: return ((long (*)(id, SEL))imp)(self_, sel);
        case 1: return ((long (*)(id, SEL, uintptr_t))imp)(self_, sel, s[0]);
        case 2: return ((long (*)(id, SEL, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1]);
        case 3: return ((long (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2]);
        case 4: return ((long (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3]);
        case 5: return ((long (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3], s[4]);
        default: return ((long (*)(id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))imp)(self_, sel, s[0], s[1], s[2], s[3], s[4], s[5]);
    }
}

#pragma mark - 回调与首页推进历史去重（gLFSLock 内调用）

static BOOL FLEXingLFSTakeCallbackToken(id receiver, SEL sel, NSTimeInterval interval) {
    if (!receiver || !sel) return NO;
    NSTimeInterval now = FLEXingLFSUptime();
    NSMutableDictionary *m = [gLFSCallbackHistory objectForKey:receiver];
    if (![m isKindOfClass:NSMutableDictionary.class]) {
        m = [NSMutableDictionary dictionary];
        [gLFSCallbackHistory setObject:m forKey:receiver];
    }
    NSString *k = NSStringFromSelector(sel) ?: @"";
    NSTimeInterval last = [m[k] doubleValue];
    if (last > 0 && now - last < interval) return NO;
    if (m.count > 32) [m removeAllObjects];
    m[k] = @(now);
    return YES;
}

static BOOL FLEXingLFSTakeHomeToken(id receiver, SEL sel) {
    if (!receiver || !sel) return NO;
    NSTimeInterval now = FLEXingLFSUptime();
    NSMutableDictionary *m = [gLFSHomeHistory objectForKey:receiver];
    if (![m isKindOfClass:NSMutableDictionary.class]) {
        m = [NSMutableDictionary dictionary];
        [gLFSHomeHistory setObject:m forKey:receiver];
    }
    NSString *k = NSStringFromSelector(sel) ?: @"";
    NSTimeInterval last = [m[k] doubleValue];
    if (last > 0 && now - last < 10.0) return NO;
    if (m.count > 16) [m removeAllObjects];
    m[k] = @(now);
    return YES;
}

static BOOL FLEXingLFSClassMatchesName(Class cls, NSString *className) {
    if (!cls || className.length == 0) return NO;
    for (NSInteger i = 0; i < 8 && cls; i++) {
        const char *cn = class_getName(cls);
        if (cn && strcmp(cn, className.UTF8String) == 0) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

static SEL FLEXingLFSFindCompletionSelector(id receiver, NSUInteger *outUserArgc) {
    if (!receiver) return NULL;
    Class cls = object_getClass(receiver);
    SEL best = NULL;
    NSInteger bestScore = 0;
    NSUInteger bestArgc = 0;
    for (NSInteger depth = 0; depth < 5 && cls; depth++) {
        if (FLEXingLFSIsSystemClassName(class_getName(cls))) break;
        unsigned int count = 0;
        Method *list = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method m = list[i];
            SEL s = method_getName(m);
            NSString *name = NSStringFromSelector(s) ?: @"";
            if (name.length == 0 || [name hasPrefix:@"_"]) continue;
            NSString *low = name.lowercaseString;
            if ([low hasPrefix:@"set"] || [low hasPrefix:@"get"] || [low hasPrefix:@"should"]) continue;
            unsigned int argcAll = method_getNumberOfArguments(m);
            if (argcAll < 2 || argcAll > 4) continue;
            if (FLEXingLFSReturnChar(m) != 'v') continue;
            BOOL argsOK = YES;
            for (unsigned int a = 2; a < argcAll; a++) {
                char t = FLEXingLFSFirstCharAfterQualifiers([FLEXingLFSStrippedType(m, a, NO) UTF8String]);
                if (t != '@') { argsOK = NO; break; }
            }
            if (!argsOK) continue;
            NSInteger score = FLEXingLFSMatchPatternScore(gLFSCompPatterns, @"completion", name, 'v', argcAll - 2);
            BOOL hintComp = [gLFSHintCompletionNames containsObject:name];
            if (score == 0 && !hintComp) continue;
            if (hintComp) score += 60;
            if ([low containsString:@"didclose"] || [low containsString:@"finish"] || [low containsString:@"complete"]) score += 8;
            if ([low containsString:@"splash"] || [low containsString:@"launch"]) score += 5;
            if (score > bestScore) {
                bestScore = score;
                best = s;
                bestArgc = argcAll - 2;
            }
        }
        free(list);
        cls = class_getSuperclass(cls);
    }
    if (outUserArgc) *outUserArgc = bestArgc;
    return best;
}

static BOOL FLEXingLFSInvokeDelegateCompletion(id receiver, SEL sel, NSUInteger userArgc) {
    if (!receiver || !sel) return NO;
    NSString *low = NSStringFromSelector(sel).lowercaseString ?: @"";
    BOOL failish = [low containsString:@"fail"] || [low containsString:@"error"];
    NSError *err = [NSError errorWithDomain:@"com.flexpatch.launchflow" code:-1
                                  userInfo:@{NSLocalizedDescriptionKey: @"launch ad skipped"}];
    @try {
        if (userArgc == 0) {
            ((void (*)(id, SEL))objc_msgSend)(receiver, sel);
            return YES;
        }
        if (userArgc == 1) {
            if (failish) ((void (*)(id, SEL, id))objc_msgSend)(receiver, sel, err);
            else ((void (*)(id, SEL, id))objc_msgSend)(receiver, sel, nil);
            return YES;
        }
        if (userArgc == 2) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(receiver, sel, nil, failish ? err : nil);
            return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static SEL FLEXingLFSFindHomeSelector(id receiver) {
    if (!receiver) return NULL;
    // 1) 精确 bundleProfiles homes 优先
    for (NSDictionary *entry in gLFSExactHomes) {
        NSString *clsName = entry[@"className"];
        NSString *selName = entry[@"selector"];
        if (![clsName isKindOfClass:NSString.class] || ![selName isKindOfClass:NSString.class]) continue;
        Class cls = object_getClass(receiver);
        if (!FLEXingLFSClassMatchesName(cls, clsName)) continue;
        SEL s = NSSelectorFromString(selName);
        Class owner = NULL;
        Method m = FLEXingLFSFindMethod(cls, s, NO, YES, &owner);
        (void)owner;
        if (!m || FLEXingLFSReturnChar(m) != 'v' || method_getNumberOfArguments(m) != 2) continue;
        return s;
    }
    // 2) homeTransition 通用模式（严格 0 参 void）
    Class cls = object_getClass(receiver);
    SEL best = NULL;
    NSInteger bestScore = 0;
    for (NSInteger depth = 0; depth < 5 && cls; depth++) {
        if (FLEXingLFSIsSystemClassName(class_getName(cls))) break;
        unsigned int count = 0;
        Method *list = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method m = list[i];
            NSString *name = NSStringFromSelector(method_getName(m)) ?: @"";
            if (name.length == 0 || [name hasPrefix:@"_"] || [name hasPrefix:@"set"] ||
                [name hasPrefix:@"view"] || [name hasPrefix:@"layout"]) continue;
            if (FLEXingLFSReturnChar(m) != 'v' || method_getNumberOfArguments(m) != 2) continue;
            NSInteger score = FLEXingLFSMatchPatternScore(gLFSHomePatterns, @"homeTransition", name, 'v', 0);
            if (score > bestScore) { bestScore = score; best = method_getName(m); }
        }
        free(list);
        cls = class_getSuperclass(cls);
    }
    return best;
}

#pragma mark - 异步状态推进（全部在主线程执行）

static BOOL FLEXingLFSGenerationValid(NSUInteger gen, NSString *bundleID) {
    return gen == gLFSGeneration && gLFSFlowSnapshot.count > 0 &&
           FLEXingProcessElapsedSinceLaunch() <= (gLFSWindowSeconds + 1.5) &&
           bundleID.length > 0;
}

static void FLEXingLFSAddReceiverUnique(NSMutableArray *arr, NSHashTable *seen, id obj) {
    if (!obj || [seen containsObject:obj]) return;
    [seen addObject:obj];
    [arr addObject:obj];
}

static void FLEXingLFSPerformHomeStep(id weakSelf, NSArray *objects, NSUInteger gen, NSString *bundleID) {
    if (!FLEXingLFSGenerationValid(gen, bundleID)) return;
    NSNumber *ov = FLEXingGetAdSkipFallbackOverride(bundleID);
    if (ov && !ov.boolValue) return;

    if (FLEXingLFSHomeAlreadyVisible(bundleID)) {
        [gLFSLock lock];
        gLFSAlreadyHome++;
        [gLFSLock unlock];
        return;
    }

    NSMutableArray *receivers = [NSMutableArray array];
    NSHashTable *seen = [NSHashTable weakObjectsHashTable];
    FLEXingLFSAddReceiverUnique(receivers, seen, weakSelf);
    for (id obj in objects) {
        FLEXingLFSAddReceiverUnique(receivers, seen, FLEXingLFSSafeDelegate(obj));
    }
    @try {
        FLEXingLFSAddReceiverUnique(receivers, seen, UIApplication.sharedApplication.delegate);
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            NSString *wcn = NSStringFromClass(object_getClass(w)) ?: @"";
            if (!w.hidden && w.alpha >= 0.01 && ![wcn hasPrefix:@"FLEX"] && w.rootViewController) {
                FLEXingLFSAddReceiverUnique(receivers, seen, w.rootViewController);
                break;
            }
        }
    } @catch (__unused NSException *e) {}

    for (id receiver in receivers) {
        if (!receiver) continue;
        SEL homeSel = FLEXingLFSFindHomeSelector(receiver);
        if (!homeSel) continue;
        [gLFSLock lock];
        BOOL budgetOK = (gLFSHomeCalls < kLFSMaxHomeCalls);
        BOOL tokenOK = budgetOK && FLEXingLFSTakeHomeToken(receiver, homeSel);
        if (tokenOK) gLFSHomeCalls++;
        [gLFSLock unlock];
        if (!tokenOK) {
            if (!budgetOK) break;
            continue;
        }
        @try {
            ((void (*)(id, SEL))objc_msgSend)(receiver, homeSel);
            FLEXingLFSNote(@"launchflow.home.direct",
                [NSString stringWithFormat:@"%@ -%@", NSStringFromClass(object_getClass(receiver)), NSStringFromSelector(homeSel)]);
        } @catch (__unused NSException *e) {}
        return; // 每次推进最多调用一个 homeTransition，避免多套路由叠加
    }
}

static void FLEXingLFSPerformAdvancementStep1(id weakSelf, NSArray *objects, NSArray *blocks,
                                               NSUInteger gen, NSString *bundleID, NSString *label) {
    if (!FLEXingLFSGenerationValid(gen, bundleID)) return;
    FLEXingLFSNote(@"launchflow.stage.skip", label ?: @"");

    // 第一步：直接调用原入口上的 completion block（已 copy，最多 2 个）
    NSUInteger blockCount = MIN((NSUInteger)blocks.count, 2);
    for (NSUInteger i = 0; i < blockCount; i++) {
        if (FLEXingLFSInvokeSafeBlock(blocks[i])) {
            [gLFSLock lock];
            gLFSBlockCallbacks++;
            [gLFSLock unlock];
        }
    }

    // 第二步：仍未推进且宿主还没自行进首页时，在 delegate 对象上找一个最匹配的完成/关闭/失败回调调用一次。
    // 调用 completion block 后宿主常常已同步切到首页，此时必须再查一次，避免 delegate 回调二次推路由。
    BOOL homeAfterBlocks = FLEXingLFSHomeAlreadyVisible(bundleID);
    if (homeAfterBlocks) {
        [gLFSLock lock];
        gLFSAlreadyHome++;
        [gLFSLock unlock];
    } else {
        NSMutableArray *candidates = [NSMutableArray array];
        NSHashTable *seen = [NSHashTable weakObjectsHashTable];
        for (id obj in objects) {
            FLEXingLFSAddReceiverUnique(candidates, seen, FLEXingLFSSafeDelegate(obj));
        }
        FLEXingLFSAddReceiverUnique(candidates, seen, FLEXingLFSSafeDelegate(weakSelf));

        for (id delegate in candidates) {
            if (!delegate) continue;
            NSUInteger cbArgc = 0;
            SEL cbSel = FLEXingLFSFindCompletionSelector(delegate, &cbArgc);
            if (!cbSel) continue;
            [gLFSLock lock];
            BOOL ok = FLEXingLFSTakeCallbackToken(delegate, cbSel, 0.35) &&
                      (gLFSDelegateCallbacks < MAX(4, gLFSMaxStageSkips * 2));
            if (ok) gLFSDelegateCallbacks++;
            [gLFSLock unlock];
            if (!ok) {
                [gLFSLock lock];
                gLFSCallbackSuppressed++;
                [gLFSLock unlock];
                continue;
            }
            if (FLEXingLFSInvokeDelegateCompletion(delegate, cbSel, cbArgc)) {
                FLEXingLFSNote(@"launchflow.callback.delegate",
                    [NSString stringWithFormat:@"%@ -%@", NSStringFromClass(object_getClass(delegate)), NSStringFromSelector(cbSel)]);
            }
            break;
        }
    }

    // 第三步：给宿主一个事件循环周期自行跳首页；仍未到首页再主动调 homeTransition
    __weak id weakSelfCopy = weakSelf;
    NSArray *objectsCopy = [objects copy] ?: @[];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FLEXingLFSPerformHomeStep(weakSelfCopy, objectsCopy, gen, bundleID);
    });
}

#pragma mark - 钩子决策与 IMP 工厂（可在任意线程触发）

/// 继承方法钩在声明基类上会波及其他子类：仅当安装时标记了 selfGate，热路径才复核接收者
/// 自身确属强开屏类上下文，或方法名本身带明确开屏 token，避免误拦同基类的非开屏业务方法。
static BOOL FLEXingLFSReceiverPassesContextGate(NSDictionary *meta, id self_) {
    if (![meta[@"selfGate"] boolValue]) return YES;
    if (!self_) return NO;
    NSString *bundleID = gLFSBundleID ?: NSBundle.mainBundle.bundleIdentifier;
    if (FLEXingLFSStrongLaunchObjectClass(self_, bundleID)) return YES;
    NSString *sl = [meta[@"selector"] lowercaseString] ?: @"";
    return FLEXingLFSStringContainsAny(sl, @[@"splash", @"kaiping", @"launchad", @"openscreenad"]);
}

static BOOL FLEXingLFSGateShouldSkip(NSDictionary *meta, id self_) {
    if (!__atomic_load_n(&gLFSActiveFlag, __ATOMIC_ACQUIRE)) return NO;
    if (!FLEXingLFSReceiverPassesContextGate(meta, self_)) return NO;
    NSTimeInterval elapsed = FLEXingProcessElapsedSinceLaunch();
    NSString *key = meta[@"key"] ?: @"";
    [gLFSLock lock];
    if (!gLFSGateHitsByKey) gLFSGateHitsByKey = [NSMutableDictionary dictionary];
    BOOL allowed = gLFSWindowOpen && elapsed <= gLFSWindowSeconds;
    NSInteger hits = allowed ? ([gLFSGateHitsByKey[key] integerValue] + 1) : 0;
    if (allowed && hits <= kLFSMaxGateCallsPerMethod) {
        gLFSGateHitsByKey[key] = @(hits);
        gLFSGateBlocks++;
    } else {
        allowed = NO;
    }
    [gLFSLock unlock];
    return allowed;
}

static void FLEXingLFSScheduleStageAdvance(id weakSelf, NSArray *objects, NSArray *blocks,
                                           NSUInteger gen, NSString *bundleID, NSString *label) {
    __weak id weakCapture = weakSelf;
    NSArray *objs = [objects copy] ?: @[];
    NSArray *blks = [blocks copy] ?: @[];
    NSString *b = [bundleID copy] ?: @"";
    NSString *lbl = [label copy] ?: @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        FLEXingLFSPerformAdvancementStep1(weakCapture, objs, blks, gen, b, lbl);
    });
}

static BOOL FLEXingLFSStageShouldSkip(NSDictionary *meta, id self_, const uintptr_t *slots) {
    if (!__atomic_load_n(&gLFSActiveFlag, __ATOMIC_ACQUIRE)) return NO;
    if (!FLEXingLFSReceiverPassesContextGate(meta, self_)) return NO;
    NSTimeInterval elapsed = FLEXingProcessElapsedSinceLaunch();
    NSUInteger gen = 0;
    NSString *bundleID = nil;
    BOOL skip = NO;
    [gLFSLock lock];
    if (gLFSWindowOpen && elapsed <= gLFSWindowSeconds && gLFSStageSkips < gLFSMaxStageSkips) {
        gLFSStageSkips++;
        skip = YES;
        gen = gLFSGeneration;
        bundleID = [gLFSBundleID copy];
    }
    [gLFSLock unlock];
    if (!skip) return NO;

    NSArray<NSString *> *argTypes = meta[@"argTypes"] ?: @[];
    NSUInteger argc = [meta[@"userArgc"] unsignedIntegerValue];
    NSMutableArray *objs = [NSMutableArray array];
    NSMutableArray *blks = [NSMutableArray array];
    for (NSUInteger i = 0; i < MIN(argc, (NSUInteger)6); i++) {
        NSString *enc = argTypes[i];
        if (![enc hasPrefix:@"@"]) continue;
        @try {
            id obj = (__bridge id)(void *)slots[i];
            if (!obj) continue;
            if ([enc hasPrefix:@"@?"]) {
                id copied = [obj copy];
                if (copied && blks.count < 2) [blks addObject:copied];
            } else if (objs.count < 4) {
                [objs addObject:obj];
            }
        } @catch (__unused NSException *e) {}
    }
    __weak id weakSelf = self_;
    FLEXingLFSScheduleStageAdvance(weakSelf, objs, blks, gen, bundleID, meta[@"label"]);
    return YES;
}

static BOOL FLEXingLFSRouteShouldSkip(id self_, NSString *kind, id target, const uintptr_t *slots,
                                      NSUInteger argc, NSArray<NSString *> *argTypes) {
    if (!__atomic_load_n(&gLFSActiveFlag, __ATOMIC_ACQUIRE)) return NO;
    if (![NSThread isMainThread] || !target) return NO;
    NSString *bundleID = gLFSBundleID ?: NSBundle.mainBundle.bundleIdentifier;
    if (!FLEXingLFSStrongLaunchObjectClass(target, bundleID)) return NO;
    NSTimeInterval elapsed = FLEXingProcessElapsedSinceLaunch();

    if ([kind isEqualToString:@"routeRoot"]) {
        UIWindow *win = nil;
        @try { if ([self_ isKindOfClass:UIWindow.class]) win = (UIWindow *)self_; } @catch (__unused NSException *e) {}
        UIViewController *curRoot = win.rootViewController;
        // 窄门禁：仅当 window 已有非开屏、且非 Launch 占位页的 root（首页/主容器已就位）时阻止开屏覆盖 root。
        NSString *curName = curRoot ? (NSStringFromClass(object_getClass(curRoot)) ?: @"") : @"";
        if (!curRoot || curRoot == target || FLEXingLFSStrongLaunchObjectClass(curRoot, bundleID) ||
            [curName.lowercaseString containsString:@"launch"]) return NO;
    }

    NSMutableArray *blks = [NSMutableArray array];
    if ([kind isEqualToString:@"routePresent"] && argc >= 3 && slots[2] != 0 &&
        [argTypes[2] hasPrefix:@"@"]) {
        @try {
            id raw = (__bridge id)(void *)slots[2];
            id cp = raw ? [raw copy] : nil;
            if (cp) [blks addObject:cp];
        } @catch (__unused NSException *e) {}
    }

    NSUInteger gen = 0;
    [gLFSLock lock];
    if (!gLFSWindowOpen || elapsed > gLFSWindowSeconds || gLFSStageSkips >= gLFSMaxStageSkips) {
        [gLFSLock unlock];
        return NO;
    }
    gLFSStageSkips++;
    gLFSRouteIntercepts++;
    gen = gLFSGeneration;
    [gLFSLock unlock];

    __weak id weakSelf = self_;
    NSString *lbl = [NSString stringWithFormat:@"%@ %@", kind, NSStringFromClass(object_getClass(target)) ?: @""];
    FLEXingLFSScheduleStageAdvance(weakSelf, @[target], blks, gen, bundleID, lbl);
    return YES;
}

@interface FLEXingLFSIMPBox : NSObject
@property (nonatomic, assign) IMP imp;
@end
@implementation FLEXingLFSIMPBox
@end

static IMP FLEXingLFSMakeMethodIMP(Method m, NSDictionary *meta, FLEXingLFSIMPBox *box) {
    NSUInteger argc = [meta[@"userArgc"] unsignedIntegerValue];
    char rt = FLEXingLFSReturnChar(m);
    NSString *selName = meta[@"selector"] ?: @"";
    SEL sel = NSSelectorFromString(selName);
    NSString *role = meta[@"role"] ?: @"";
    if (rt == 'v') {
        return imp_implementationWithBlock(^void(__unsafe_unretained id self_,
                                                 uintptr_t a1, uintptr_t a2, uintptr_t a3,
                                                 uintptr_t a4, uintptr_t a5, uintptr_t a6) {
            uintptr_t s[6] = {a1, a2, a3, a4, a5, a6};
            IMP orig = box.imp;
            if ([role isEqualToString:@"routePresent"] || [role isEqualToString:@"routeRoot"]) {
                if (FLEXingLFSRouteShouldSkip(self_, role, (__bridge id)(void *)s[0], s, argc, meta[@"argTypes"])) return;
            } else if (FLEXingLFSStageShouldSkip(meta, self_, s)) {
                return;
            }
            FLEXingLFSCallOriginalVoid(orig, self_, sel, argc, s);
        });
    }
    return imp_implementationWithBlock(^long(__unsafe_unretained id self_,
                                             uintptr_t a1, uintptr_t a2, uintptr_t a3,
                                             uintptr_t a4, uintptr_t a5, uintptr_t a6) {
        uintptr_t s[6] = {a1, a2, a3, a4, a5, a6};
        IMP orig = box.imp;
        if ([role isEqualToString:@"adGate"]) {
            if (FLEXingLFSGateShouldSkip(meta, self_)) return 0;
            return FLEXingLFSCallOriginalLong(orig, self_, sel, argc, s);
        }
        if (FLEXingLFSStageShouldSkip(meta, self_, s)) return 0;
        return FLEXingLFSCallOriginalLong(orig, self_, sel, argc, s);
    });
}

/// delegate / SDK 回调（did*、will*、*success*、*fail*、*error* 等）是「结果被汇报」而不是「源头」，
/// 绝不能当 stageEntry 装钩跳过——例如跳过 splashAdLoadSuccess: 或把 fail 回调再调一次都会打乱宿主状态机。
static BOOL FLEXingLFSIsCallbackLikeSelector(NSString *sel) {
    if (sel.length == 0) return NO;
    NSString *low = sel.lowercaseString ?: @"";
    NSSet<NSString *> *tokens = FLEXingLFSTokens(sel);
    if ([tokens containsObject:@"did"] || [tokens containsObject:@"will"]) return YES;
    for (NSString *t in @[@"success", @"succeed", @"failed", @"failure", @"error", @"callback", @"handler"]) {
        if ([tokens containsObject:t] || [low containsString:t]) return YES;
    }
    return NO;
}

static BOOL FLEXingLFSIsBadStageSelector(NSString *sel) {
    NSString *low = sel.lowercaseString ?: @"";
    if ([low hasPrefix:@"_"] || [low hasPrefix:@"init"] || [low hasPrefix:@"dealloc"]) return YES;
    if (FLEXingLFSIsCallbackLikeSelector(sel)) return YES;
    static NSArray<NSString *> *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = @[@"close", @"dismiss", @"skip", @"timer", @"countdown", @"tick", @"click", @"tap",
                @"delegate", @"callback", @"analytics", @"track", @"layout", @"observer"];
    });
    for (NSString *t in bad) if ([low containsString:t]) return YES;
    return NO;
}

static BOOL FLEXingLFSIsBadSourceLoadSelector(NSString *sel) {
    NSString *low = sel.lowercaseString ?: @"";
    if (FLEXingLFSIsBadStageSelector(sel)) return YES;
    for (NSString *p in @[@"get", @"is", @"has", @"can", @"should"]) {
        if ([low hasPrefix:p]) return YES;
    }
    return NO;
}

static BOOL FLEXingLFSIsBadGateSelector(NSString *sel) {
    NSString *low = sel.lowercaseString ?: @"";
    if ([low hasPrefix:@"_"] || [low hasPrefix:@"init"] || [low hasPrefix:@"set"]) return YES;
    for (NSString *t in @[@"close", @"dismiss", @"timer", @"countdown", @"click", @"tap", @"delegate", @"layout"]) {
        if ([low containsString:t]) return YES;
    }
    return NO;
}

#pragma mark - 钩子安装

static BOOL FLEXingLFSInstallMethod(Method m, Class registryClass, SEL sel, BOOL isClassMethod,
                                    NSString *role, NSString *sourceTag, BOOL selfGate) {
    if (!m || !registryClass || !sel) return NO;
    const char *cn = class_getName(registryClass);
    if (!cn) return NO;
    NSString *key = [NSString stringWithFormat:@"%c|%s|%s", isClassMethod ? 'M' : 'C', cn, sel_getName(sel)];
    NSString *selName = NSStringFromSelector(sel) ?: @"";
    if ([role isEqualToString:@"stageEntry"] && FLEXingLFSIsBadStageSelector(selName)) return NO;
    if ([role isEqualToString:@"sourceLoad"] && FLEXingLFSIsBadSourceLoadSelector(selName)) return NO;
    if ([role isEqualToString:@"adGate"] && FLEXingLFSIsBadGateSelector(selName)) return NO;

    NSUInteger userArgc = 0;
    NSArray<NSString *> *argTypes = nil;
    char retChar = 0;
    if (!FLEXingLFSSafeABI(m, role, &userArgc, &argTypes, &retChar)) return NO;
    // 协同仲裁：若 LaunchAdTerminator S0 / 强力档已先接管该 Method（如热重载后顺序变化），
    // 不重复叠钩；同一切换窗口内一方接管即可。
    if (![role hasPrefix:@"route"] && FLEXingLaunchAdTerminatorHasInstalledMethod(m)) return NO;

    [gLFSLock lock];
    if ([gLFSHookKeys containsObject:key] || gLFSHooks.count >= kLFSMaxTotalHooks) {
        [gLFSLock unlock];
        return NO;
    }
    [gLFSHookKeys addObject:key];
    [gLFSLock unlock];

    NSDictionary *meta = @{
        @"key": key,
        @"role": role,
        @"selector": selName,
        @"userArgc": @(userArgc),
        @"argTypes": argTypes,
        @"selfGate": @(selfGate),
        @"label": [NSString stringWithFormat:@"%c%s %@ [%@]", isClassMethod ? '+' : '-', cn, selName, sourceTag ?: @""],
    };
    FLEXingLFSIMPBox *box = [FLEXingLFSIMPBox new];
    box.imp = method_getImplementation(m);
    IMP hookIMP = FLEXingLFSMakeMethodIMP(m, meta, box);
    NSString *owner = [@"lfs:" stringByAppendingString:key];
    IMP prev = FLEXingHookRegistryInstall(m, registryClass, sel, isClassMethod, owner, hookIMP);
    if (!prev) {
        [gLFSLock lock];
        [gLFSHookKeys removeObject:key];
        [gLFSLock unlock];
        return NO;
    }
    box.imp = prev;

    FLEXingLFSHookRecord *rec = [FLEXingLFSHookRecord new];
    rec.method = m;
    rec.registryClass = registryClass;
    rec.selector = sel;
    rec.isClassMethod = isClassMethod;
    rec.key = key;
    rec.owner = owner;
    rec.role = role;
    rec.label = meta[@"label"];
    [gLFSLock lock];
    [gLFSHooks addObject:rec];
    if ([sourceTag hasPrefix:@"bundleHint"]) gLFSHintHookCount++;
    [gLFSLock unlock];
    return YES;
}

static BOOL FLEXingLFSClassHasHintContext(NSString *clsName, NSString *selLower, NSString *bundleID, NSSet *flowClasses) {
    if (FLEXingLFSStrongLaunchClassName(clsName, bundleID, flowClasses)) return YES;
    for (NSString *t in @[@"splash", @"kaiping", @"launchad", @"startad", @"launch"]) {
        if ([selLower containsString:t]) return YES;
    }
    return NO;
}

static void FLEXingLFSPutPool(NSMutableDictionary<NSString *, NSDictionary *> *pool, NSString *clsName,
                              NSString *selName, BOOL isCM, NSString *role, NSInteger priority, NSString *source) {
    NSString *k = [NSString stringWithFormat:@"%d|%@|%@", isCM ? 1 : 0, clsName, selName];
    NSDictionary *old = pool[k];
    if (old && [old[@"priority"] integerValue] >= priority) return;
    pool[k] = @{
        @"className": clsName, @"selector": selName, @"isClassMethod": @(isCM),
        @"role": role, @"priority": @(priority), @"source": source ?: @"pattern"
    };
}

/// 精确源头上下文：强开屏类画像（含 PackManager 并入的精确 hintClassTypes==1 类），
/// 或 selector 自带明确开屏 token（不含裸 "launch"，避免匹配 launchController / didFinishLaunching）。
static BOOL FLEXingLFSStrongSourceContext(NSString *clsName, NSString *selLower, NSString *bundleID, NSSet *flowClasses) {
    if (FLEXingLFSStrongLaunchClassName(clsName, bundleID, flowClasses)) return YES;
    for (NSString *t in @[@"splash", @"kaiping", @"launchad", @"openscreenad", @"startad", @"flashscreen"]) {
        if ([selLower containsString:t]) return YES;
    }
    return NO;
}

static BOOL FLEXingLFSHintHasSourceVerb(NSString *sl) {
    return FLEXingLFSStringContainsAny(sl, @[@"load", @"show", @"present", @"display", @"start", @"open",
                                              @"fetch", @"request", @"preload"]);
}

/// 原生消化 bundleHints：不再只取 action==1，也不再用通用模式二次过滤掉精确线索。
/// 因果映射（全部要求运行时真实 ABI 复核 + 强开屏上下文）：
///   1) action=0 ReturnValue 且 vt=Boolean(NO) → adGate（返回 NO，让宿主走无开屏分支）；
///   2) action=0 ReturnValue 且 vt=Object/Null(nil)，真实返回 @ 且为加载/请求入口 → sourceLoad（返回 nil 并推进首页）；
///   3) action=1 Skip → void 入口走 stageEntry（跳过原实现 + 调 block/失败回调 + 推首页）；bool 返回且位于强开屏类走 adGate。
/// 回调形态 selector（did*/will*/*success*/*fail* 等）一律不装钩，仅把开屏类上的失败/关闭/结束回调名
/// 记入 gLFSHintCompletionNames 供 FindCompletionSelector 查找，绝不调用 *LoadSuccess* 之类的展示成功回调。
static void FLEXingLFSAddHintCandidatesToPool(NSDictionary *intel, NSString *bundleID, NSSet *flowClasses,
                                              NSDictionary *patterns,
                                              NSMutableDictionary<NSString *, NSDictionary *> *pool,
                                              NSMutableSet<NSString *> *outHintClasses) {
    NSDictionary *hintMap = [intel[@"hintMethodsByClass"] isKindOfClass:NSDictionary.class] ? intel[@"hintMethodsByClass"] : @{};
    NSUInteger classCount = 0, rowCount = 0;
    for (NSString *cls in hintMap) {
        if (classCount >= 200 || rowCount >= 600) break;
        if (![cls isKindOfClass:NSString.class]) continue;
        NSArray *rows = [hintMap[cls] isKindOfClass:NSArray.class] ? hintMap[cls] : @[];
        if (rows.count == 0) continue;
        classCount++;
        Class host = objc_getClass(cls.UTF8String);
        BOOL clsStrong = FLEXingLFSStrongLaunchClassName(cls, bundleID, flowClasses);
        if (!host) continue;
        if (clsStrong) [outHintClasses addObject:cls];

        NSUInteger perClass = 0;
        for (NSDictionary *hm in rows) {
            if (++rowCount > 600 || ++perClass > 60) break;
            if (![hm isKindOfClass:NSDictionary.class]) continue;
            NSString *sel = hm[@"selector"];
            if (![sel isKindOfClass:NSString.class] || sel.length < 2) continue;
            NSString *sl = sel.lowercaseString ?: @"";
            BOOL isCM = [hm[@"isClassMethod"] boolValue];
            SEL s = NSSelectorFromString(sel);
            Method m = FLEXingLFSFindMethod(isCM ? object_getClass(host) : host, s, isCM, YES, NULL);
            if (!m) continue;
            NSInteger action = [hm[@"action"] integerValue];
            NSInteger vt = [hm[@"valueType"] integerValue];
            NSInteger weight = [hm[@"weight"] integerValue];
            if (weight < 30 || weight > 100) weight = 85;
            id val = hm[@"value"];

            if (FLEXingLFSIsCallbackLikeSelector(sel)) {
                if (clsStrong) {
                    NSUInteger ua = 0;
                    char rt = 0;
                    if (FLEXingLFSSafeABI(m, @"stageEntry", &ua, NULL, &rt) && ua <= 2) {
                        for (NSString *endTok in @[@"fail", @"error", @"close", @"end", @"finish", @"cancel", @"timeup"]) {
                            if ([sl containsString:endTok]) {
                                [gLFSHintCompletionNames addObject:sel];
                                break;
                            }
                        }
                    }
                }
                continue;
            }

            BOOL strongCtx = clsStrong || FLEXingLFSStrongSourceContext(cls, sl, bundleID, flowClasses);
            if (!strongCtx) continue;

            if (action == FLEXingRuleActionReturnValue && vt == FLEXingRuleValueTypeBoolean &&
                [val isKindOfClass:NSString.class] && ([val isEqualToString:@"NO"] || [val isEqualToString:@"0"])) {
                NSUInteger ua = 0; NSArray *ats = nil; char rt = 0;
                if (!FLEXingLFSIsBadGateSelector(sel) && FLEXingLFSSafeABI(m, @"adGate", &ua, &ats, &rt)) {
                    FLEXingLFSPutPool(pool, cls, sel, isCM, @"adGate", 265 + weight / 3, @"bundleHint.gateBoolNO");
                }
                continue;
            }

            BOOL valNil = (!val || [val isKindOfClass:NSNull.class] ||
                           ([val isKindOfClass:NSString.class] && [val isEqualToString:@"nil"]));
            if (action == FLEXingRuleActionReturnValue &&
                (vt == FLEXingRuleValueTypeObject || vt == FLEXingRuleValueTypeNull) && valNil) {
                NSUInteger ua = 0; NSArray *ats = nil; char rt = 0;
                if (!FLEXingLFSIsBadSourceLoadSelector(sel) && FLEXingLFSSafeABI(m, @"sourceLoad", &ua, &ats, &rt)) {
                    FLEXingLFSPutPool(pool, cls, sel, isCM, @"sourceLoad", 255 + weight / 2, @"bundleHint.sourceNil");
                }
                continue;
            }

            if (action == FLEXingRuleActionSkip) {
                NSUInteger ua = 0; NSArray *ats = nil; char rt = 0;
                if (!FLEXingLFSIsBadStageSelector(sel) && FLEXingLFSSafeABI(m, @"stageEntry", &ua, &ats, &rt)) {
                    NSInteger sc = FLEXingLFSMatchPatternScore(patterns, @"stageEntry", sel, rt, ua);
                    if (sc > 0 || FLEXingLFSHintHasSourceVerb(sl)) {
                        NSInteger prio = 200 + MIN(sc, 60) + weight / 4;
                        FLEXingLFSPutPool(pool, cls, sel, isCM, @"stageEntry", prio, @"bundleHint.stage");
                    }
                } else if (clsStrong && !FLEXingLFSIsBadGateSelector(sel) &&
                           FLEXingLFSSafeABI(m, @"adGate", &ua, &ats, &rt)) {
                    FLEXingLFSPutPool(pool, cls, sel, isCM, @"adGate", 205 + weight / 4, @"bundleHint.gateSkip");
                }
            }
        }
    }
}

static void FLEXingLFSScanClassMethodsIntoPool(Class cls, NSString *clsName, BOOL isCM, NSString *bundleID,
                                               NSDictionary *flow, NSSet *flowClasses,
                                               NSMutableDictionary<NSString *, NSDictionary *> *pool,
                                               NSInteger depthLimit) {
    if (!cls) return;
    NSArray *patterns = flow[@"patterns"] ?: @[];
    Class cur = cls;
    Class rootMeta = object_getClass(NSObject.class);
    BOOL clsStrong = FLEXingLFSStrongLaunchClassName(clsName, bundleID, flowClasses);
    for (NSInteger depth = 0; depth < depthLimit && cur; depth++) {
        if (FLEXingLFSIsSystemClassName(class_getName(cur))) break;
        unsigned int count = 0;
        Method *list = class_copyMethodList(cur, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method m = list[i];
            SEL s = method_getName(m);
            NSString *selName = NSStringFromSelector(s) ?: @"";
            if (selName.length == 0 || [selName hasPrefix:@"_"]) continue;
            NSString *sl = selName.lowercaseString ?: @"";
            // 轻量预筛：先过子串粗筛再做类型编码解析与分词，避免主线程为大量普通 getter/layout 方法分配字符串。
            // 开屏类上的 loadAd / showAd / loadAdData 等方法名不一定再带 splash，按类上下文补充放行。
            BOOL stagePre = FLEXingLFSStringContainsAny(sl, @[@"splash", @"kaiping", @"launchad", @"openscreen",
                                                               @"startad", @"loadandshow", @"loadanddisplay", @"startrouterad"]) ||
                            (clsStrong && FLEXingLFSStringContainsAny(sl, @[@"loadad", @"showad", @"displayad",
                                                                           @"requestad", @"loaddata", @"loadvideo", @"showvideo"]));
            BOOL gatePre = FLEXingLFSStringContainsAny(sl, @[@"canshow", @"shouldshow", @"canlaunch", @"shouldlaunch",
                                                             @"allowshow", @"candisplay", @"shoulddisplay",
                                                             @"splash", @"kaiping", @"launchad"]) ||
                           (clsStrong && [sl hasPrefix:@"isadvalid"]);
            NSUInteger userArgc = 0;
            NSArray<NSString *> *argTypes = nil;
            char retChar = 0;
            if (stagePre && FLEXingLFSSafeABI(m, @"stageEntry", &userArgc, &argTypes, &retChar)) {
                NSInteger sc = FLEXingLFSMatchPatternScore(patterns, @"stageEntry", selName, retChar, userArgc);
                if (sc > 0 && !FLEXingLFSIsBadStageSelector(selName) &&
                    FLEXingLFSClassHasHintContext(clsName, sl, bundleID, flowClasses)) {
                    BOOL hasBlock = NO;
                    for (NSString *enc in argTypes) if ([enc hasPrefix:@"@?"]) { hasBlock = YES; break; }
                    NSInteger prio = sc + (hasBlock ? 6 : 0);
                    if ([sl containsString:@"splash"] || [sl containsString:@"kaiping"] || [sl containsString:@"launchad"]) prio += 4;
                    FLEXingLFSPutPool(pool, clsName, selName, isCM, @"stageEntry", prio, @"pattern.stage");
                }
            }
            if (gatePre && FLEXingLFSSafeABI(m, @"adGate", &userArgc, &argTypes, &retChar)) {
                NSInteger sc = FLEXingLFSMatchPatternScore(patterns, @"adGate", selName, retChar, userArgc);
                if (sc > 0 && !FLEXingLFSIsBadGateSelector(selName) &&
                    FLEXingLFSClassHasHintContext(clsName, sl, bundleID, flowClasses)) {
                    FLEXingLFSPutPool(pool, clsName, selName, isCM, @"adGate", sc, @"pattern.gate");
                }
            }
        }
        free(list);
        if (isCM && cur == rootMeta) break;
        cur = class_getSuperclass(cur);
    }
}

static NSInteger FLEXingLFSRunCandidateInstallPass(NSString *bundleID) {
    NSDictionary *flow = FLEXingPackLaunchFlowForBundle(bundleID);
    if (![flow[@"hasLaunchFlow"] boolValue]) return 0;
    NSDictionary *intel = FLEXingPackIntelligenceForBundle(bundleID);
    NSArray *patterns = [flow[@"patterns"] isKindOfClass:NSArray.class] ? flow[@"patterns"] : @[];
    NSSet *flowClasses = gLFSFlowClasses ?: [NSSet set];

    NSMutableDictionary<NSString *, NSDictionary *> *pool = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *classNames = [NSMutableSet setWithSet:flowClasses];
    // 1) 精确 profile 行最高优先级
    NSDictionary *explicitRoles = @{@"stages": @"stageEntry", @"gates": @"adGate"};
    for (NSString *srcKey in explicitRoles) {
        NSString *role = explicitRoles[srcKey];
        for (NSDictionary *row in flow[srcKey] ?: @[]) {
            NSString *cls = row[@"className"], *sel = row[@"selector"];
            BOOL isCM = [row[@"isClassMethod"] boolValue];
            if ([cls isKindOfClass:NSString.class] && [sel isKindOfClass:NSString.class]) {
                FLEXingLFSPutPool(pool, cls, sel, isCM, role, 300 + [row[@"weight"] integerValue], @"profile.exact");
            }
        }
    }

    // 2) 原生复用精确 bundleHints（多角色映射 + 回调剔除 + 完成回调词表提炼）
    [gLFSHintCompletionNames removeAllObjects];
    NSMutableSet<NSString *> *hintClasses = [NSMutableSet set];
    FLEXingLFSAddHintCandidatesToPool(intel, bundleID, flowClasses, patterns, pool, hintClasses);
    [classNames unionSet:hintClasses];

    // 3) 候选类集合：flowClasses + 开屏画像已注册类 + 运行时类名过滤（严格非系统类）
    for (NSString *c in FLEXingPackLaunchClassesForBundle(bundleID)) {
        if (classNames.count >= 400) break;
        if ([c isKindOfClass:NSString.class] && objc_getClass(c.UTF8String)) [classNames addObject:c];
    }
    unsigned int cap = objc_getClassList(NULL, 0);
    if (cap > 0) {
        Class *all = (Class *)malloc(sizeof(Class) * cap);
        if (all) {
            unsigned int n = objc_getClassList(all, cap);
            if (n > cap) n = cap;
            for (unsigned int i = 0; i < n; i++) {
                const char *cn = class_getName(all[i]);
                if (!cn || FLEXingLFSIsSystemClassName(cn) || strncmp(cn, "FLEX", 4) == 0 || cn[0] == '_') continue;
                if (strcasestr(cn, "splash") || strcasestr(cn, "kaiping") || strcasestr(cn, "launchad") ||
                    strcasestr(cn, "launch") || strcasestr(cn, "startad") || strcasestr(cn, "openad") ||
                    strcasestr(cn, "appdelegate") || strcasestr(cn, "scenedelegate") || strcasestr(cn, "startup")) {
                    [classNames addObject:@(cn)];
                }
            }
            free(all);
        }
    }
    NSArray<NSString *> *sortedClasses = [[classNames allObjects] sortedArrayUsingSelector:@selector(compare:)];
    NSUInteger scanned = 0;
    for (NSString *clsName in sortedClasses) {
        if (scanned >= kLFSMaxClassesScanned) break;
        Class cls = objc_getClass(clsName.UTF8String);
        if (!cls) continue;
        scanned++;
        FLEXingLFSScanClassMethodsIntoPool(cls, clsName, NO, bundleID, flow, flowClasses, pool, 2);
        FLEXingLFSScanClassMethodsIntoPool(object_getClass(cls), clsName, YES, bundleID, flow, flowClasses, pool, 2);
    }

    NSArray<NSDictionary *> *ordered = [pool.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger pa = [a[@"priority"] integerValue], pb = [b[@"priority"] integerValue];
        if (pa != pb) return pa > pb ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult c = [a[@"className"] compare:b[@"className"]];
        if (c != NSOrderedSame) return c;
        return [a[@"selector"] compare:b[@"selector"]];
    }];

    NSInteger installedNow = 0;
    for (NSDictionary *cand in ordered) {
        [gLFSLock lock];
        NSUInteger count = gLFSHooks.count;
        [gLFSLock unlock];
        if (count >= kLFSMaxTotalHooks) break;
        NSString *clsName = cand[@"className"];
        NSString *selName = cand[@"selector"];
        NSString *role = cand[@"role"];
        BOOL isCM = [cand[@"isClassMethod"] boolValue];
        Class host = objc_getClass(clsName.UTF8String);
        if (!host) continue;
        Class lookup = isCM ? object_getClass(host) : host;
        SEL sel = NSSelectorFromString(selName);
        Class ownerClass = NULL;
        Method m = FLEXingLFSFindMethod(lookup, sel, isCM, YES, &ownerClass);
        if (!m || !ownerClass) continue;
        // pool 去重键是输入 className，但继承方法 ownerClass 相同会在 InstallMethod 内去重
        if (FLEXingLFSInstallMethod(m, ownerClass, sel, isCM, role, cand[@"source"], (ownerClass != host))) installedNow++;
    }
    return installedNow;
}

static NSInteger FLEXingLFSInstallRouteGuards(void) {
    NSInteger added = 0;
    Class owner = NULL;
    SEL presentSel = NSSelectorFromString(@"presentViewController:animated:completion:");
    Method pm = FLEXingLFSFindMethod(UIViewController.class, presentSel, NO, NO, &owner);
    if (pm && owner && FLEXingLFSInstallMethod(pm, owner, presentSel, NO, @"routePresent", @"route.present", NO)) added++;

    owner = NULL;
    SEL rootSel = NSSelectorFromString(@"setRootViewController:");
    Method rm = FLEXingLFSFindMethod(UIWindow.class, rootSel, NO, NO, &owner);
    if (rm && owner && FLEXingLFSInstallMethod(rm, owner, rootSel, NO, @"routeRoot", @"route.root", NO)) added++;
    return added;
}

static void FLEXingLFSScheduleRetries(NSUInteger gen, NSInteger attempt) {
    const NSTimeInterval delays[4] = {0.4, 1.2, 2.5, 4.0};
    if (attempt >= 4) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[attempt] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen != gLFSGeneration || !gLFSWindowOpen) return;
        NSString *b = gLFSBundleID;
        if (b.length == 0 || !FLEXingLaunchFlowSkipperShouldEnableForBundle(b)) return;
        NSInteger added = FLEXingLFSRunCandidateInstallPass(b);
        FLEXingLFSNote(@"launchflow.retry.summary",
            [NSString stringWithFormat:@"attempt=%ld added=%ld total=%lu", (long)(attempt + 1),
             (long)added, (unsigned long)gLFSHooks.count]);
        FLEXingLFSScheduleRetries(gen, attempt + 1);
    });
}

#pragma mark - 崩溃冷却状态（仅本次启动退避一次，下轮启动自动恢复）

static NSString *FLEXingLFSStatePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"] stringByAppendingPathComponent:kLFSStateFileName];
}

static NSMutableDictionary *FLEXingLFSLoadState(void) {
    NSString *path = FLEXingLFSStatePath();
    NSDictionary *d = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    return [d isKindOfClass:NSDictionary.class] ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static void FLEXingLFSSaveState(NSDictionary *state) {
    NSString *path = FLEXingLFSStatePath();
    if (path.length > 0) [state writeToFile:path atomically:YES];
}

static void FLEXingLFSApplyDowngradeCheckOnce(void) {
    if (gLFSStateChecked) return;
    gLFSStateChecked = YES;
    NSMutableDictionary *st = FLEXingLFSLoadState();
    NSArray *pending = st[@"pending"];
    if ([pending isKindOfClass:NSArray.class] && [pending containsObject:@"flow"] && ![st[@"stable"] boolValue]) {
        gLFSCooldown = YES;
        gLFSDowngradeNote = @"上次流程跳过装钩未到稳定点，本次启动已自动冷却一次（下次启动恢复）";
        FLEXingLFSNote(@"launchflow.downgrade", gLFSDowngradeNote);
    }
    st[@"pending"] = @[];
    st[@"stable"] = @NO;
    st[@"cooldownLastLaunch"] = @(gLFSCooldown);
    FLEXingLFSSaveState(st);
}

static void FLEXingLFSMarkPendingOnce(NSUInteger gen) {
    if (gLFSPendingMarked) return;
    gLFSPendingMarked = YES;
    NSMutableDictionary *st = FLEXingLFSLoadState();
    st[@"pending"] = @[@"flow"];
    st[@"stable"] = @NO;
    st[@"armedAt"] = @([NSDate date].timeIntervalSince1970);
    FLEXingLFSSaveState(st);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLFSStableDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSMutableDictionary *s = FLEXingLFSLoadState();
        s[@"pending"] = @[];
        s[@"stable"] = @YES;
        s[@"lastStableGen"] = @(gen);
        FLEXingLFSSaveState(s);
    });
}

#pragma mark - 公开接口

static void FLEXingLFSPublishWindowOpen(BOOL open) {
    __atomic_store_n(&gLFSActiveFlag, open ? 1 : 0, __ATOMIC_RELEASE);
    [gLFSLock lock];
    gLFSWindowOpen = open;
    [gLFSLock unlock];
}

static void FLEXingLFSDarwinPacksChanged(CFNotificationCenterRef center, void *observer,
                                         CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *b = gLFSBundleID;
        if (b.length > 0 && FLEXingProcessElapsedSinceLaunch() <= gLFSWindowSeconds + 1.0) {
            FLEXingLaunchFlowSkipperInstallForBundle(b);
        }
    });
}

static void FLEXingLFSEnsureDarwinObserver(void) {
    if (gLFSDarwinRegistered) return;
    gLFSDarwinRegistered = YES;
    static const char kLFSDarwinObserverToken = 0;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    &kLFSDarwinObserverToken,
                                    FLEXingLFSDarwinPacksChanged,
                                    (__bridge CFStringRef)FLEXingPacksChangedNotification,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

BOOL FLEXingLaunchFlowSkipperShouldEnableForBundle(NSString *bundleID) {
    @try {
        NSString *b = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
        if (b.length == 0) return NO;
        // 用户显式关闭优先于一切默认与精确画像
        NSNumber *ov = FLEXingGetAdSkipFallbackOverride(b);
        if (ov && !ov.boolValue) return NO;
        // 安全模式期间绝不武装
        if ([[FLEXingLaunchGuard sharedGuard] shouldSkipAllRulesForBundle:b]) return NO;
        NSDictionary *flow = FLEXingPackLaunchFlowForBundle(b);
        if (![flow[@"hasLaunchFlow"] boolValue]) return NO;
        if ([flow[@"hasBundleProfile"] boolValue]) return YES;
        // 只有通用 launchFlow 模式：跟随单 App「启动广告处理」开关
        return FLEXingIsAdSkipFallbackEnabledForBundle(b);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static void FLEXingLFSTeardownOnMain(void) {
    __atomic_store_n(&gLFSActiveFlag, 0, __ATOMIC_RELEASE);
    [gLFSLock lock];
    gLFSWindowOpen = NO;
    gLFSGeneration++;
    NSMutableArray<FLEXingLFSHookRecord *> *snapshot = [gLFSHooks copy];
    [gLFSHooks removeAllObjects];
    [gLFSHookKeys removeAllObjects];
    gLFSCallbackHistory = [NSMapTable weakToStrongObjectsMapTable];
    gLFSHomeHistory = [NSMapTable weakToStrongObjectsMapTable];
    [gLFSLock unlock];

    for (FLEXingLFSHookRecord *rec in snapshot) {
        if (rec.registryClass && rec.selector && rec.owner.length > 0) {
            FLEXingHookRegistryRestore(rec.registryClass, rec.selector, rec.isClassMethod, rec.owner);
        }
    }
    gLFSConfigSignature = nil;
    gLFSFlowSnapshot = @{};
    gLFSCompPatterns = @[];
    gLFSHomePatterns = @[];
    gLFSExactHomes = @[];
    gLFSFlowClasses = [NSSet set];
    [gLFSHintCompletionNames removeAllObjects];
    gLFSHintHookCount = 0;
}

void FLEXingLaunchFlowSkipperTeardown(void) {
    FLEXingLFSEnsureGlobals();
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLFSTeardownOnMain(); });
        return;
    }
    FLEXingLFSTeardownOnMain();
}

BOOL FLEXingLaunchFlowSkipperHasHookForMethod(Method method) {
    if (!method || !__atomic_load_n(&gLFSActiveFlag, __ATOMIC_ACQUIRE)) return NO;
    FLEXingLFSEnsureGlobals();
    BOOL found = NO;
    [gLFSLock lock];
    for (FLEXingLFSHookRecord *rec in gLFSHooks) {
        if (rec.method == method) { found = YES; break; }
    }
    [gLFSLock unlock];
    return found;
}

void FLEXingLaunchFlowSkipperInstallForBundle(NSString *bundleID) {
    FLEXingLFSEnsureGlobals();
    if (![NSThread isMainThread]) {
        NSString *bc = [bundleID copy];
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLaunchFlowSkipperInstallForBundle(bc); });
        return;
    }
    NSString *b = bundleID.length > 0 ? bundleID : (NSBundle.mainBundle.bundleIdentifier ?: @"");
    if (b.length == 0) return;
    gLFSBundleID = b;
    // 确保 PackManager 先初始化并注册它自己的 Darwin 缓存清理监听，包变更时先清缓存再触发本模块调和。
    (void)[FLEXingPackManager sharedManager];
    FLEXingLFSEnsureDarwinObserver();
    FLEXingLFSApplyDowngradeCheckOnce();

    BOOL enable = !gLFSCooldown && FLEXingLaunchFlowSkipperShouldEnableForBundle(b);
    NSDictionary *flow = FLEXingPackLaunchFlowForBundle(b);
    NSTimeInterval window = [flow[@"windowSeconds"] respondsToSelector:@selector(doubleValue)]
        ? [flow[@"windowSeconds"] doubleValue] : 12.0;
    if (window < 4 || window > 30) window = 12.0;
    if (enable && FLEXingProcessElapsedSinceLaunch() > window) {
        enable = NO;
        FLEXingLFSNote(@"launchflow.late", [NSString stringWithFormat:@"%@ elapsed=%.2f", b, FLEXingProcessElapsedSinceLaunch()]);
    }
    if (!enable) {
        BOOL wasActive = gLFSConfigSignature.length > 0 || gLFSHooks.count > 0;
        if (wasActive) {
            FLEXingLFSTeardownOnMain();
            FLEXingLFSNote(@"launchflow.stop", b);
        }
        return;
    }

    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@|%lu", b, flow[@"windowSeconds"], flow[@"maxStageSkips"],
                     (unsigned long)[[flow description] hash]];
    if (gLFSWindowOpen && [sig isEqualToString:gLFSConfigSignature]) return;

    FLEXingLFSTeardownOnMain();
    [gLFSLock lock];
    gLFSBundleID = b;
    gLFSWindowSeconds = window;
    gLFSMaxStageSkips = [flow[@"maxStageSkips"] integerValue];
    if (gLFSMaxStageSkips < 1 || gLFSMaxStageSkips > 20) gLFSMaxStageSkips = 8;
    gLFSStageSkips = 0;
    gLFSGateHitsByKey = [NSMutableDictionary dictionary];
    gLFSFlowSnapshot = [flow copy];
    gLFSConfigSignature = sig;
    gLFSFlowClasses = [NSSet setWithArray:[flow[@"classes"] isKindOfClass:NSArray.class] ? flow[@"classes"] : @[]];
    NSMutableArray *compPats = [NSMutableArray array];
    NSMutableArray *homePats = [NSMutableArray array];
    for (NSDictionary *p in flow[@"patterns"] ?: @[]) {
        if ([p[@"role"] isEqualToString:@"completion"]) [compPats addObject:p];
        if ([p[@"role"] isEqualToString:@"homeTransition"]) [homePats addObject:p];
    }
    gLFSCompPatterns = compPats;
    gLFSHomePatterns = homePats;
    gLFSExactHomes = [flow[@"homes"] isKindOfClass:NSArray.class] ? flow[@"homes"] : @[];
    [gLFSLock unlock];

    NSInteger routes = FLEXingLFSInstallRouteGuards();
    NSInteger methods = FLEXingLFSRunCandidateInstallPass(b);
    FLEXingLFSPublishWindowOpen(YES);

    NSUInteger total = 0;
    [gLFSLock lock];
    total = gLFSHooks.count;
    NSUInteger gen = gLFSGeneration;
    [gLFSLock unlock];

    if (total > 0) {
        FLEXingLFSMarkPendingOnce(gen);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(window * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gen != gLFSGeneration) return;
            FLEXingLFSPublishWindowOpen(NO);
            FLEXingLFSNote(@"launchflow.window.end",
                [NSString stringWithFormat:@"stageSkips=%ld gates=%ld homeCalls=%ld", gLFSStageSkips, gLFSGateBlocks, gLFSHomeCalls]);
        });
        FLEXingLFSScheduleRetries(gen, 0);
    }
    FLEXingLFSNote(@"launchflow.ready",
        [NSString stringWithFormat:@"%@ hooks=%lu routes=%ld exactProfile=%d window=%.0f maxSkips=%ld",
         b, (unsigned long)total, (long)routes, [flow[@"hasBundleProfile"] boolValue], window, gLFSMaxStageSkips]);
    (void)methods;
}

NSDictionary<NSString *, id> *FLEXingLaunchFlowSkipperDiagnostics(void) {
    FLEXingLFSEnsureGlobals();
    __block NSDictionary *result = nil;
    void (^build)(void) = ^{
        [gLFSLock lock];
        NSMutableArray *labels = [NSMutableArray arrayWithCapacity:gLFSHooks.count];
        for (FLEXingLFSHookRecord *r in gLFSHooks) {
            if (labels.count >= 60) break;
            [labels addObject:r.label ?: r.key];
        }
        NSUInteger hookCount = gLFSHooks.count;
        NSInteger stageSkips = gLFSStageSkips, maxSkips = gLFSMaxStageSkips, gateBlocks = gLFSGateBlocks;
        NSInteger routes = gLFSRouteIntercepts, blocks = gLFSBlockCallbacks, delegates = gLFSDelegateCallbacks;
        NSInteger homes = gLFSHomeCalls, already = gLFSAlreadyHome, suppressed = gLFSCallbackSuppressed;
        NSInteger hintHooks = gLFSHintHookCount;
        NSUInteger hintComps = gLFSHintCompletionNames.count;
        NSTimeInterval win = gLFSWindowSeconds;
        [gLFSLock unlock];
        NSArray *logCopy;
        @synchronized ([NSNull null]) { logCopy = [gLFSLog copy] ?: @[]; }
        result = @{
            @"enabled": @(__atomic_load_n(&gLFSActiveFlag, __ATOMIC_ACQUIRE) != 0),
            @"bundleID": gLFSBundleID ?: @"",
            @"windowSeconds": @(win),
            @"hookCount": @(hookCount),
            @"hooks": labels,
            @"stageSkips": @(stageSkips),
            @"maxStageSkips": @(maxSkips),
            @"gateBlocks": @(gateBlocks),
            @"routeIntercepts": @(routes),
            @"blockCallbacks": @(blocks),
            @"delegateCallbacks": @(delegates),
            @"homeCalls": @(homes),
            @"alreadyHomeChecks": @(already),
            @"callbackSuppressed": @(suppressed),
            @"hintHooks": @(hintHooks),
            @"hintCompletionNames": @(hintComps),
            @"cooldown": @(gLFSCooldown),
            @"downgradeNote": gLFSDowngradeNote ?: @"",
            @"log": logCopy,
        };
    };
    if ([NSThread isMainThread]) build();
    else dispatch_sync(dispatch_get_main_queue(), build);
    return result ?: @{};
}

