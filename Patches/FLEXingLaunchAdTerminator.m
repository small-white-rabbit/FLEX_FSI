//
//  FLEXingLaunchAdTerminator.m
//  FlexPatch — 开屏广告「让它结束」，见头文件说明
//

#import "FLEXingLaunchAdTerminator.h"
#import "FLEXingLaunchFlowSkipper.h"
#import "FLEXingHookRegistry.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingExternalAdLexicon.h"
#import "Shared/FLEXingPackManager.h"
#import <objc/runtime.h>
#import <objc/message.h>

static NSString * const kFLEXingLATStateFile = @"com.github.devnoname120.flexing.launchterm.plist";
static const NSTimeInterval kFLEXingLATStableDelay = 8.0;

#pragma mark - 统计

static NSInteger gLATS0Installed = 0;
static NSInteger gLATS0DeferredToFlow = 0;
static NSMutableSet<NSString *> *gLATDeferredFlowKeys = nil;
static NSInteger gLATStrongInstalled = 0;
static NSInteger gLATS0Intercepts = 0;
static NSInteger gLATFailCallbacks = 0;
static NSInteger gLATDismissBlocks = 0;
static NSInteger gLATTimersCaptured = 0;
static NSInteger gLATTimerFires = 0;
static NSInteger gLATEndCalls = 0;
static NSInteger gLATTimerFinishCalls = 0;   // S2T：主动调用计时到点方法次数（GCD timer 兜底）
// S1/S2T 多轮换候选记录：owner（弱键）→ @{ selector: 上次调用 systemUptime }。
// 替代原来「一个 owner 终身只能调一次」的做法：画面被规则藏掉而窗口仍在时，下一轮可换其它结束方法。
static NSMapTable *gLATS1TriedMap = nil;
static BOOL gLATRuleHandledLaunch = NO;
static NSMutableArray<NSString *> *gLATLog;
static NSString *gLATDowngradeNote;
static BOOL gLATS0Disabled = NO;
static BOOL gLATStrongDisabled = NO;
// 2.3.78：固定表重试与运行时入口发现重试共用；发现调度的定义在原 503 行之前，
// 这个状态必须在文件头部定义，否则 CI 报 use of undeclared identifier（2.3.76 同类坑）。
static BOOL gLATRetryCancelled = NO;
static NSMapTable<NSTimer *, id> *gLATTimerTargets;   // weak timer → weak target
static NSMapTable<NSTimer *, NSString *> *gLATTimerActions;   // weak timer → action selector
static NSLock *gLATTimerLock;
static BOOL gLATTimerArmed = NO;

static void FLEXingLATNote(NSString *event, NSString *detail) {
    FLEXingTraceLaunch(event, detail ?: @"");
    @synchronized ([NSNull null]) {
        if (!gLATLog) gLATLog = [NSMutableArray array];
        if (gLATLog.count < 60) [gLATLog addObject:[NSString stringWithFormat:@"%@ %@", event, detail ?: @""]];
    }
}

#pragma mark - 类名判定

static BOOL FLEXingLATHasAdWord(const char *name) {
    if (!name) return NO;
    size_t n = strlen(name);
    for (size_t i = 0; i + 1 < n; i++) {
        if (name[i] != 'A' || (name[i + 1] != 'D' && name[i + 1] != 'd')) continue;
        char prev = i > 0 ? name[i - 1] : '\0';
        char next = (i + 2 < n) ? name[i + 2] : '\0';
        BOOL beforeOK = (prev == '\0' || prev == '.' || prev == '_' ||
                         (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9') ||
                         ((prev >= 'A' && prev <= 'Z') && name[i + 1] == 'd'));
        BOOL afterOK = (next == '\0' || next == '.' || next == '_' || next == 's' ||
                        (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9'));
        if (beforeOK && afterOK) return YES;
    }
    return NO;
}

BOOL FLEXingLaunchAdTerminatorClassLooksLaunch(NSString *className) {
    if (className.length == 0) return NO;
    if ([className hasPrefix:@"FLEX"] || [className hasPrefix:@"UI"] || [className hasPrefix:@"_UI"] ||
        [className hasPrefix:@"NS"]) return NO;
    NSString *lower = className.lowercaseString;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"splash", @"launchad", @"launchview", @"launchimage", @"launchscreenad",
                   @"openscreen", @"startupad", @"startad", @"startview", @"startpage",
                   @"coldstart", @"advert", @"kaiping", @"flashscreen", @"adstart",
                   @"launchadvert", @"welcomead", @"spad"];
    });
    for (NSString *t in tokens) if ([lower containsString:t]) return YES;
    if (FLEXingLATHasAdWord(className.UTF8String)) return YES;
    // 扩展包中明确标注为开屏广告的类（launchClasses，仅对该包已生效的 App 生效）。
    if (FLEXingPackIsLaunchClass(NSBundle.mainBundle.bundleIdentifier, className)) return YES;
    // SDK 类名只作为评分弱证据，不足以单独触发启动广告 Hook。
    return FLEXingExternalLexiconIsKnownAdClass(NSBundle.mainBundle.bundleIdentifier, className);
}

static BOOL FLEXingLATIsSystemClassName(const char *cn) {
    if (!cn) return YES;
    return strncmp(cn, "NS", 2) == 0 || strncmp(cn, "UI", 2) == 0 || strncmp(cn, "_UI", 3) == 0 ||
           strncmp(cn, "_NS", 3) == 0 || strncmp(cn, "CA", 2) == 0 || strncmp(cn, "WK", 2) == 0;
}

/// 沿继承链找方法（只用 class_copyMethodList，不触发消息转发）。遇到系统类停止。
/// outDeclaring 输出实际声明该 Method 的类（与 LaunchFlowSkipper 的 FLEXingLFSFindMethod outOwner 一致）。
static Method FLEXingLATFindMethod(Class cls, SEL sel, Class *outDeclaring) {
    NSInteger guard = 0;
    while (cls && guard++ < 8) {
        if (FLEXingLATIsSystemClassName(class_getName(cls))) return NULL;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        Method found = NULL;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) { found = methods[i]; break; }
        }
        free(methods);
        if (found) {
            if (outDeclaring) *outDeclaring = cls;
            return found;
        }
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

#pragma mark - 钩子登记（teardown 统一还原）

@interface FLEXingLATHook : NSObject
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP original;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, assign) BOOL timerHook;
@property (nonatomic, assign) Class host;
@property (nonatomic, assign) SEL selector;
@property (nonatomic, assign) BOOL isClassMethod;
@end
@implementation FLEXingLATHook
@end

static NSMutableArray<FLEXingLATHook *> *FLEXingLATHooks(void) {
    static NSMutableArray *hooks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ hooks = [NSMutableArray array]; });
    return hooks;
}

static NSMutableSet<NSString *> *FLEXingLATInstalledKeys(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static void FLEXingLATRegister(Method m, IMP original, NSString *label, BOOL timer,
                               Class host, SEL selector, BOOL isClassMethod) {
    FLEXingLATHook *h = [FLEXingLATHook new];
    h.method = m; h.original = original; h.label = label; h.timerHook = timer;
    h.host = host; h.selector = selector; h.isClassMethod = isClassMethod;
    [FLEXingLATHooks() addObject:h];
}

#pragma mark - 类型编码

static char FLEXingLATReturnType(Method m) {
    char rt[16] = {0};
    method_getReturnType(m, rt, sizeof(rt));
    // 跳过类型限定符（r n N o O R V）
    NSUInteger i = 0;
    while (rt[i] && strchr("rnNoORV", rt[i])) i++;
    return rt[i];
}

static char FLEXingLATArgType(Method m, unsigned int index) {
    char at[32] = {0};
    method_getArgumentType(m, index, at, sizeof(at));
    NSUInteger i = 0;
    while (at[i] && strchr("rnNoORV", at[i])) i++;
    return at[i];
}

static BOOL FLEXingLATArgIsBlock(Method m, unsigned int index) {
    char at[32] = {0};
    method_getArgumentType(m, index, at, sizeof(at));
    return strncmp(at, "@?", 2) == 0;
}

static BOOL FLEXingLATIntegralType(char t) {
    return t && strchr("cCsSiIlLqQB", t) != NULL;
}

#pragma mark - block 签名（dismiss / completion 只在签名可确认时调用）

struct FLEXingLATBlockDescriptor {
    unsigned long reserved;
    unsigned long size;
    const void *rest[1];
};
struct FLEXingLATBlockLiteral {
    void *isa;
    int flags;
    int reserved;
    void (*invoke)(void *, ...);
    struct FLEXingLATBlockDescriptor *descriptor;
};

/// 返回 block 的参数类型串（不含返回值与 block 自身），拿不到签名返回 nil。
static NSString *FLEXingLATBlockParamTypes(id block) {
    if (!block) return nil;
    struct FLEXingLATBlockLiteral *lit = (__bridge struct FLEXingLATBlockLiteral *)block;
    const int kHasCopyDispose = (1 << 25), kHasSignature = (1 << 30);
    if (!(lit->flags & kHasSignature) || !lit->descriptor) return nil;
    const void **slot = (const void **)&lit->descriptor->rest[0];
    if (lit->flags & kHasCopyDispose) slot += 2;
    const char *sig = (const char *)(*slot);
    if (!sig) return nil;
    NSMethodSignature *ms = nil;
    @try { ms = [NSMethodSignature signatureWithObjCTypes:sig]; } @catch (__unused NSException *e) { return nil; }
    if (!ms || ms.numberOfArguments < 1) return nil;
    NSMutableString *types = [NSMutableString string];
    for (NSUInteger i = 1; i < ms.numberOfArguments; i++) {
        const char *t = [ms getArgumentTypeAtIndex:i];
        [types appendFormat:@"%c", t ? t[0] : '?'];
    }
    return types;
}

/// 按签名安全调用：无参 / 单个整型或 BOOL（传 0） / 单个对象（传 nil）。其余不调用。
static BOOL FLEXingLATInvokeCompletionBlock(id block) {
    NSString *types = FLEXingLATBlockParamTypes(block);
    if (!types) return NO;
    @try {
        if (types.length == 0) { ((void (^)(void))block)(); return YES; }
        if (types.length == 1) {
            char t = [types characterAtIndex:0];
            if (FLEXingLATIntegralType(t)) { ((void (^)(long))block)(0); return YES; }
            if (t == '@') { ((void (^)(id))block)(nil); return YES; }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - S0：失败回调

static NSHashTable *FLEXingLATNotifiedObjects(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

static id FLEXingLATDelegateOf(id object) {
    if (!object) return nil;
    for (NSString *key in @[@"delegate", @"adDelegate", @"splashDelegate"]) {
        @try {
            SEL getter = NSSelectorFromString(key);
            Method m = FLEXingLATFindMethod(object_getClass(object), getter, NULL);
            if (!m || FLEXingLATReturnType(m) != '@' || method_getNumberOfArguments(m) != 2) continue;
            id d = ((id (*)(id, SEL))objc_msgSend)(object, getter);
            if (d) return d;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

/// 在 delegate 的具体类上找「(splash|ad) + (fail|error)」形态、参数全为对象（1~2 个）的方法。
static SEL FLEXingLATFailSelectorOnDelegate(id delegate, NSUInteger *outArgc) {
    Class cls = object_getClass(delegate);
    SEL best = NULL; NSInteger bestScore = 0; NSUInteger bestArgc = 0;
    NSInteger guard = 0;
    while (cls && guard++ < 4 && !FLEXingLATIsSystemClassName(class_getName(cls))) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            NSString *lower = name.lowercaseString;
            if ([lower hasPrefix:@"_"]) continue;
            BOOL subject = [lower containsString:@"splash"] || [lower containsString:@"launch"] ||
                           [lower containsString:@"ad"];
            BOOL failure = [lower containsString:@"fail"] || [lower containsString:@"error"];
            if (!subject || !failure) continue;
            if ([lower containsString:@"will"] || [lower containsString:@"should"] ||
                [lower containsString:@"render"] || [lower containsString:@"click"]) continue;
            unsigned int argc = method_getNumberOfArguments(methods[i]);
            if (argc < 3 || argc > 4) continue;
            BOOL allObjects = YES;
            for (unsigned int a = 2; a < argc; a++) if (FLEXingLATArgType(methods[i], a) != '@') allObjects = NO;
            if (!allObjects || FLEXingLATReturnType(methods[i]) != 'v') continue;
            NSInteger score = ([lower containsString:@"splash"] ? 4 : 0) + ([lower containsString:@"fail"] ? 2 : 0) +
                              ([lower containsString:@"load"] || [lower containsString:@"present"] ? 1 : 0);
            if (score > bestScore) { bestScore = score; best = method_getName(methods[i]); bestArgc = argc - 2; }
        }
        free(methods);
        cls = class_getSuperclass(cls);
    }
    if (outArgc) *outArgc = bestArgc;
    return best;
}

static void FLEXingLATNotifyLoadFailure(id adObject) {
    if (!adObject) return;
    NSHashTable *notified = FLEXingLATNotifiedObjects();
    if ([notified containsObject:adObject]) return;
    [notified addObject:adObject];
    id delegate = FLEXingLATDelegateOf(adObject);
    if (!delegate) {
        FLEXingLATNote(@"launchterm.s0.nodelegate", NSStringFromClass(object_getClass(adObject)));
        return;
    }
    NSUInteger argc = 0;
    SEL sel = FLEXingLATFailSelectorOnDelegate(delegate, &argc);
    if (!sel) {
        FLEXingLATNote(@"launchterm.s0.nofail", NSStringFromClass(object_getClass(delegate)));
        return;
    }
    NSError *error = [NSError errorWithDomain:@"com.flexpatch.launchad" code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"no ad"}];
    @try {
        if (argc == 1) ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel, adObject);
        else ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, sel, adObject, error);
        gLATFailCallbacks++;
        FLEXingLATNote(@"launchterm.s0.failcallback",
            [NSString stringWithFormat:@"%@ -%@", NSStringFromClass(object_getClass(delegate)), NSStringFromSelector(sel)]);
    } @catch (__unused NSException *e) {}
}

#pragma mark - S0：装钩

/// 全部 App 通用的 SDK 开屏入口（按名字精确探测，类不在场就跳过）。
static NSArray<NSDictionary *> *FLEXingLATBuiltinSplashEntries(void) {
    NSMutableArray *out = [NSMutableArray array];
    void (^add)(NSString *, NSString *, NSInteger) = ^(NSString *c, NSString *s, NSInteger k) {
        [out addObject:@{@"class": c, @"selector": s, @"kind": @(k)}];
    };
    for (NSString *s in @[@"loadAd", @"loadAdAndShowInWindow:", @"loadAdAndShowInWindow:withBottomView:",
                          @"loadAdAndShowInWindow:withBottomView:skipView:", @"loadFullScreenAd",
                          @"loadFullScreenAdAndShowInWindow:"]) add(@"GDTSplashAd", s, 3);
    add(@"GDTSplashAd", @"isAdValid", 1);
    for (NSString *c in @[@"BUSplashAd", @"BUSplashAdView", @"BUNativeExpressSplashView",
                          @"CSJSplashAd", @"ABUSplashAd", @"KSSplashAdView", @"WindSplashAd",
                          @"GMSplashAd"]) {
        add(c, @"loadAdData", 3);
        add(c, @"isAdValid", 1);
    }
    for (NSString *s in @[@"load", @"loadAndDisplayUsingContainerView:", @"loadAndDisplayUsingKeyWindow:"])
        add(@"BaiduMobAdSplash", s, 3);
    for (NSString *c in @[@"MSSplashAd", @"MSAdSplash", @"JADSplashView", @"SigmobSplashAd",
                          @"MTGSplashAD", @"MiAdSplashAd", @"PPSSplashAdLoader", @"BeiZiSplash"]) add(c, @"loadAd", 3);
    add(@"CSJSplashView", @"isAdValid", 1);
    // 七猫小说（com.yueyou.cyreader）自研 QMAd / QXMAdSDK 开屏加载入口（按名字精确探测，
    // 类或方法不存在时 FLEXingLATInstallEntry 直接跳过，零副作用）。此前 S0 只有第三方
    // SDK 条目，这类自研 SDK 的开屏只能等 watcher 点击链兜底。
    for (NSString *c in @[@"QMAdSDK.QMSplashAd", @"QMAd.YYQMSplashAd", @"QXMAdSDK.QMSplashAd",
                          @"QMAd.YYSplashAdLoader", @"QMAd.YYSplashVirtuallyAdLoader",
                          @"QXMAdSDK.QXMAdLoader", @"QMAppAd.YYAdLaunchBridge"]) {
        for (NSString *s in @[@"loadAd", @"loadAdData", @"loadSplashAd"]) add(c, s, 3);
    }
    // 优量汇（GDT）：七猫这类聚合 App 会预加载开屏（GDTSplashAdPreloadManager），
    // 冷启动只调展示入口。旧表只有 loadAd / loadAdAndShowInWindow: 等加载方法，
    // 展示方法不在表里 → 广告照常出现，只能退到备用跳过的点击链；而优量汇跳过视图
    // 是自绘 + 点击反作弊，逻辑点击经常无效，表现就是「只有优量汇的广告跳不过去」。
    // 这些条目按名字精确探测，类/方法不在场直接跳过，零副作用。
    for (NSString *c in @[@"GDTSplashAd", @"GDTSplashAdImp", @"GDTSplashMediator",
                          @"GDTSplashAdPreloadManager", @"GDTSplashViewController"]) {
        for (NSString *s in @[@"showAd", @"showAdInWindow:", @"showSplashAd",
                              @"showView", @"loadSplash", @"show", @"showInWindow:"]) add(c, s, 3);
    }
    return out;
}

static IMP FLEXingLATMakeIMP(Method m, NSInteger kind, NSString *label) {
    char rt = FLEXingLATReturnType(m);
    if (rt == '{' || rt == '(' || rt == '[') return NULL;   // 结构体返回不碰
    unsigned int argc = method_getNumberOfArguments(m);
    for (unsigned int a = 2; a < argc; a++) {
        char t = FLEXingLATArgType(m, a);
        if (t == '{' || t == '(' || t == '[') return NULL; // 结构体参数会打乱寄存器，放弃
    }
    BOOL truthy = (kind == 2);
    if (kind == 2 && !FLEXingLATIntegralType(rt)) return NULL;
    // 拦截类（3/4）统一走 x0 返回 0：浮点返回值在 d0，不适用，放弃。
    if ((kind == 3 || kind == 4) && (rt == 'f' || rt == 'd')) return NULL;

    // kind 4：找 dismiss / completion block 的整型寄存器序号（float 参数走 SIMD 寄存器，不占位）。
    NSInteger blockSlot = -1;
    if (kind == 4) {
        NSInteger intSlot = 0;
        for (unsigned int a = 2; a < argc; a++) {
            char t = FLEXingLATArgType(m, a);
            if (FLEXingLATArgIsBlock(m, a)) { blockSlot = intSlot; }
            if (t != 'f' && t != 'd') intSlot++;
        }
        if (blockSlot > 5) blockSlot = -1;
    }

    if (kind == 3 || kind == 4) {
        // void / 对象 / 整型返回都统一返回 0；拦截后异步通知失败 / 调 block。
        NSInteger slot = blockSlot;
        BOOL isLoad = (kind == 3);
        return imp_implementationWithBlock(^long(__unsafe_unretained id self_,
                                                 __unsafe_unretained id a1, __unsafe_unretained id a2,
                                                 __unsafe_unretained id a3, __unsafe_unretained id a4,
                                                 __unsafe_unretained id a5, __unsafe_unretained id a6) {
            gLATS0Intercepts++;
            if (isLoad) {
                __weak id weakSelf = self_;
                dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLATNotifyLoadFailure(weakSelf); });
            } else if (slot >= 0) {
                __unsafe_unretained id raw = slot == 0 ? a1 : slot == 1 ? a2 : slot == 2 ? a3 :
                                             slot == 3 ? a4 : slot == 4 ? a5 : a6;
                id copied = raw ? [raw copy] : nil;   // 栈 block 必须同步 copy 才能异步调用
                if (copied) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (FLEXingLATInvokeCompletionBlock(copied)) gLATDismissBlocks++;
                    });
                }
            }
            return 0;
        });
    }
    // kind 1 / 2：按返回类型返回常量，不调原实现。
    switch (rt) {
        case 'v': return imp_implementationWithBlock(^(__unsafe_unretained id self_) { gLATS0Intercepts++; });
        case 'f': return imp_implementationWithBlock(^float(__unsafe_unretained id self_) { gLATS0Intercepts++; return 0; });
        case 'd': return imp_implementationWithBlock(^double(__unsafe_unretained id self_) { gLATS0Intercepts++; return 0; });
        case 'B': return imp_implementationWithBlock(^BOOL(__unsafe_unretained id self_) { gLATS0Intercepts++; return truthy; });
        case '@': case '#': case ':': case '*': case '^':
            return imp_implementationWithBlock(^id(__unsafe_unretained id self_) { gLATS0Intercepts++; return nil; });
        default:
            if (FLEXingLATIntegralType(rt))
                return imp_implementationWithBlock(^long(__unsafe_unretained id self_) { gLATS0Intercepts++; return truthy ? 1 : 0; });
            return NULL;
    }
}

BOOL FLEXingLaunchAdTerminatorHasInstalledMethod(Method method) {
    if (!method) return NO;
    for (FLEXingLATHook *h in FLEXingLATHooks()) {
        if (!h.timerHook && h.method == method) return YES;
    }
    return NO;
}

static BOOL FLEXingLATInstallEntry(NSDictionary *entry, NSString *tier) {
    NSString *className = entry[@"class"];
    NSString *selName = entry[@"selector"];
    NSInteger kind = [entry[@"kind"] integerValue];
    if (className.length == 0 || selName.length == 0 || kind <= 0) return NO;
    BOOL meta = [className hasPrefix:@"+"];
    NSString *bare = meta ? [className substringFromIndex:1] : className;
    Class host = objc_getClass(bare.UTF8String);
    if (!host) return NO;
    Class lookup = meta ? object_getClass(host) : host;
    SEL sel = NSSelectorFromString(selName);
    Class declCls = nil;
    Method m = FLEXingLATFindMethod(lookup, sel, &declCls);
    if (!m) return NO;
    // HookRegistry 的 key 由 (class, sel, isClassMethod) 组成，而 method_setImplementation 改的是
    // Method 所属声明类。继承方法若用子类 host 注册会产生两条不同 key 的链操作同一个 IMP，
    // 卸载时互相覆盖。统一用 FLEXingLATFindMethod 输出的声明类（class_copyMethodList 沿继承链取得，
    // 与 LaunchFlowSkipper 的 FLEXingLFSFindMethod outOwner 一致）保证装/卸同 key。
    declCls = declCls ?: host;
    const char *declCN = class_getName(declCls);
    NSString *declName = declCN ? @(declCN) : bare;
    NSString *key = [NSString stringWithFormat:@"%@%@ %@", meta ? @"+" : @"-", declName, selName];
    if ([FLEXingLATInstalledKeys() containsObject:key]) return NO;

    // S0 加载/展示拦截与 LaunchFlowSkipper 的阶段跳过职责重叠。LFS 已接管该入口时由 LFS
    // 负责「跳过 + 调 completion block / delegate 失败回调 + 推进首页」完整状态机；
    // 若 S0 再叠一层且不调用链顶前一个 IMP，LFS 推进会被架空，宿主找不到失败回调时反卡启动页。
    // 返回 YES 告知调用方无需进 pending 重试；LFS 窗口结束或拆除后由 LFS 让位回调自行透传。
    if ((kind == 3 || kind == 4) && FLEXingLaunchFlowSkipperHasHookForMethod(m)) {
        if (!gLATDeferredFlowKeys) gLATDeferredFlowKeys = [NSMutableSet set];
        if (![gLATDeferredFlowKeys containsObject:key]) {
            [gLATDeferredFlowKeys addObject:key];
            gLATS0DeferredToFlow++;
            FLEXingLATNote(@"launchterm.s0.deferFlow", [NSString stringWithFormat:@"%@ %@ (%@)", tier, key, declName]);
        }
        return YES;
    }

    IMP imp = FLEXingLATMakeIMP(m, kind, key);
    if (!imp) return NO;
    IMP orig = FLEXingHookRegistryInstall(m, declCls, sel, meta, key, imp);
    if (!orig) return NO;
    FLEXingLATRegister(m, orig, key, NO, declCls, sel, meta);
    [FLEXingLATInstalledKeys() addObject:key];
    FLEXingLATNote(@"launchterm.install", [NSString stringWithFormat:@"%@ %@ kind=%ld", tier, key, (long)kind]);
    return YES;
}

#pragma mark - 第三方 SDK 开屏入口运行时发现

static void FLEXingLATScheduleDiscoveryRetry(NSInteger attempt);

/// 固定方法名表对优量汇新版 SDK 连续两轮全部落空：类名确定（GDTSplashAd /
/// GDTSplashAdImp / GDTSplashMediator / GDTSplashAdPreloadManager /
/// GDTSplashViewController），但真实加载 / 展示方法名随 SDK 版本与聚合适配层变化，
/// 且 GDT 类不进分析包的 detailedClasses，无从静态列出。
/// 这里按「GDT 前缀 + splash / preload 语义」窄范围枚举类，只用 objc_getClassList +
/// class_copyMethodList（绝不 class_getInstanceMethod，避免消息转发 / +initialize
/// 抢跑），找加载 / 展示 / 请求语义的实例方法，交给现有 FLEXingLATInstallEntry
/// 装 kind=3（返回 0 + 异步通知失败 = 广告不展示或立即结束）。
/// 规模硬上限：40 个类 / 每类 3 个方法 / 总 24 个 hook；已装条目由 InstalledKeys 去重。
static NSInteger FLEXingLATInstallDiscoveredEntries(NSString *tier) {
    unsigned int capacity = objc_getClassList(NULL, 0);
    if (capacity == 0) return 0;
    Class *list = (Class *)malloc(sizeof(Class) * capacity);
    if (!list) return 0;
    unsigned int n = objc_getClassList(list, capacity);
    if (n > capacity) n = capacity;
    NSInteger scannedClasses = 0, installed = 0;
    for (unsigned int i = 0; i < n && scannedClasses < 40 && installed < 24; i++) {
        const char *cn = class_getName(list[i]);
        if (!cn || strncmp(cn, "GDT", 3) != 0) continue;
        NSString *name = @(cn);
        NSString *low = name.lowercaseString;
        if (![low containsString:@"splash"] && ![low containsString:@"preload"]) continue;
        scannedClasses++;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(list[i], &mc);
        NSInteger perClass = 0;
        for (unsigned int j = 0; j < mc && perClass < 3 && installed < 24; j++) {
            Method m = ms[j];
            NSString *sel = NSStringFromSelector(method_getName(m)) ?: @"";
            NSString *sl = sel.lowercaseString;
            if (sel.length == 0 || [sl hasPrefix:@"set"] || [sl hasPrefix:@"_"] ||
                [sl hasPrefix:@"init"] || [sl containsString:@"dealloc"]) continue;
            BOOL entryLike = [sl containsString:@"load"] || [sl containsString:@"show"] ||
                             [sl containsString:@"display"] || [sl containsString:@"present"] ||
                             [sl containsString:@"request"] || [sl containsString:@"preload"] ||
                             [sl containsString:@"start"];
            if (!entryLike) continue;
            BOOL bad = NO;
            for (NSString *t in @[@"delegate", @"layout", @"observer", @"did", @"will",
                                  @"should", @"animate", @"notif", @"description", @"hash"]) {
                if ([sl containsString:t]) { bad = YES; break; }
            }
            if (bad) continue;
            unsigned int argc = method_getNumberOfArguments(m);
            if (argc > 8) continue;   // kind=3 IMP 最多接 6 个 id 参数
            char rt[16] = {0};
            method_getReturnType(m, rt, sizeof(rt));
            if (rt[0] == '{' || rt[0] == '(' || rt[0] == '[' || rt[0] == 'f' || rt[0] == 'd') continue;
            for (unsigned int a = 2; a < argc; a++) {
                char at[16] = {0};
                method_getArgumentType(m, a, at, sizeof(at));
                if (at[0] == '{' || at[0] == '(' || at[0] == '[' || at[0] == 'f' || at[0] == 'd') {
                    bad = YES; break;
                }
            }
            if (bad) continue;
            perClass++;
            if (FLEXingLATInstallEntry(@{@"class": name, @"selector": sel, @"kind": @(3)}, tier)) {
                installed++;
                FLEXingLATNote(@"launchterm.discover",
                    [NSString stringWithFormat:@"%@ -%@ argc=%u", name, sel, argc]);
            }
        }
        free(ms);
    }
    free(list);
    FLEXingLATNote(@"launchterm.discover.summary",
        [NSString stringWithFormat:@"%@ classes=%ld installed=%ld", tier,
         (long)scannedClasses, (long)installed]);
    return installed;
}

/// 动态 framework 按需加载时，首装时刻 GDT 类可能还没注册：与固定表重试同节奏，
/// 每个时点重新枚举一次，覆盖晚加载的开屏入口。
static void FLEXingLATScheduleDiscoveryRetry(NSInteger attempt) {
    if (gLATRetryCancelled || gLATS0Disabled || attempt >= 4) return;
    const NSTimeInterval delays[4] = {0.4, 1.2, 2.5, 4.0};
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[attempt] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gLATRetryCancelled || gLATS0Disabled) return;
        FLEXingLATInstallDiscoveredEntries(@"S0.discover.retry");
        FLEXingLATScheduleDiscoveryRetry(attempt + 1);
    });
}

#pragma mark - 自动降级（崩溃即退档）

static NSString *FLEXingLATStatePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (library.length == 0) return nil;
    return [[library stringByAppendingPathComponent:@"Preferences"] stringByAppendingPathComponent:kFLEXingLATStateFile];
}

static NSMutableDictionary *FLEXingLATLoadState(void) {
    NSString *path = FLEXingLATStatePath();
    NSDictionary *d = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    return [d isKindOfClass:NSDictionary.class] ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static void FLEXingLATSaveState(NSDictionary *state) {
    NSString *path = FLEXingLATStatePath();
    if (path.length == 0) return;
    if (![state writeToFile:path atomically:YES]) {
        FLEXingLATNote(@"launchterm.state.writefail", path);
    }
}

/// 上次装了钩子却没活到稳定点 → 停用最高一档（强力档先退，其次 S0）。
static void FLEXingLATApplyDowngrade(void) {
    NSMutableDictionary *state = FLEXingLATLoadState();
    NSArray *pending = state[@"pending"];
    BOOL lastStable = [state[@"stable"] boolValue];
    NSMutableArray *disabled = [state[@"disabled"] isKindOfClass:NSArray.class] ? [state[@"disabled"] mutableCopy] : [NSMutableArray array];
    if ([pending isKindOfClass:NSArray.class] && pending.count > 0 && !lastStable) {
        NSString *drop = [pending containsObject:@"strong"] && ![disabled containsObject:@"strong"] ? @"strong"
                       : ([pending containsObject:@"s0"] && ![disabled containsObject:@"s0"] ? @"s0" : nil);
        if (drop) {
            [disabled addObject:drop];
            gLATDowngradeNote = [NSString stringWithFormat:@"上次启动未到稳定点，已自动停用 %@", drop];
            FLEXingLATNote(@"launchterm.downgrade", drop);
        }
    }
    state[@"disabled"] = disabled;
    FLEXingLATSaveState(state);
    gLATStrongDisabled = [disabled containsObject:@"strong"];
    gLATS0Disabled = [disabled containsObject:@"s0"];
}

static void FLEXingLATMarkPending(NSArray<NSString *> *tiers) {
    NSMutableDictionary *state = FLEXingLATLoadState();
    state[@"pending"] = tiers;
    state[@"stable"] = @NO;
    state[@"armedAt"] = @([NSDate date].timeIntervalSince1970);
    FLEXingLATSaveState(state);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFLEXingLATStableDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSMutableDictionary *s = FLEXingLATLoadState();
        s[@"stable"] = @YES;
        s[@"pending"] = @[];
        FLEXingLATSaveState(s);
    });
}

#pragma mark - 安装 / 卸载

// 第三方广告 SDK 可能是按需加载的动态 framework：S0 首次安装时类还没注册，
// 需要在启动早期几个时间点重试未装上的条目。只走 objc_getClass +
// class_copyMethodList（不触发消息转发 / +initialize 抢跑），且已装条目由
// FLEXingLATInstalledKeys 去重；teardown 后不再装钩。
// gLATRetryCancelled 已提前到文件头部统计变量区统一定义。
static void FLEXingLATScheduleEntryRetry(NSArray<NSDictionary *> *pending, NSInteger attempt) {
    if (gLATRetryCancelled || gLATS0Disabled || attempt >= 4 || pending.count == 0) return;
    const NSTimeInterval delays[4] = {0.4, 1.2, 2.5, 4.0};
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[attempt] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gLATRetryCancelled || gLATS0Disabled) return;
        NSMutableArray<NSDictionary *> *left = [NSMutableArray array];
        for (NSDictionary *e in pending) {
            if (!FLEXingLATInstallEntry(e, @"S0.retry")) [left addObject:e];
        }
        if (left.count) {
            FLEXingLATNote(@"launchterm.s0.retry",
                [NSString stringWithFormat:@"第 %ld 次重试，仍缺 %lu 条", (long)(attempt + 1),
                 (unsigned long)left.count]);
            FLEXingLATScheduleEntryRetry(left, attempt + 1);
        }
    });
}

void FLEXingLaunchAdTerminatorInstallForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLaunchAdTerminatorInstallForBundle(bundleID); });
        return;
    }
    static BOOL downgradeChecked = NO;
    if (!downgradeChecked) { downgradeChecked = YES; FLEXingLATApplyDowngrade(); }
    gLATRetryCancelled = NO;

    NSMutableArray<NSString *> *armed = [NSMutableArray array];
    if (!gLATS0Disabled) {
        NSMutableArray *entries = [NSMutableArray arrayWithArray:FLEXingLATBuiltinSplashEntries()];
        [entries addObjectsFromArray:FLEXingExternalLexiconSplashEntriesForBundle(bundleID)];
        NSInteger n = 0;
        NSMutableArray<NSDictionary *> *pending = [NSMutableArray array];
        for (NSDictionary *e in entries) {
            if (FLEXingLATInstallEntry(e, @"S0")) n++;
            else [pending addObject:e];
        }
        gLATS0Installed += n;
        if (gLATS0Installed > 0) [armed addObject:@"s0"];
        if (pending.count) FLEXingLATScheduleEntryRetry(pending, 0);
        // 2.3.78：固定表对优量汇新版 SDK 的展示 / 加载入口连续两轮全落空，
        // 改为运行时按类名前缀发现，并在每个重试时点重新枚举（动态 framework）。
        NSInteger dn = FLEXingLATInstallDiscoveredEntries(@"S0.discover");
        gLATS0Installed += dn;
        if (dn > 0 && ![armed containsObject:@"s0"]) [armed addObject:@"s0"];
        FLEXingLATScheduleDiscoveryRetry(0);
    }
    if (!gLATStrongDisabled) {
        NSInteger n = 0;
        for (NSDictionary *e in FLEXingExternalLexiconStrongEntriesForBundle(bundleID)) {
            if (FLEXingLATInstallEntry(e, @"strong")) n++;
        }
        gLATStrongInstalled += n;
        if (gLATStrongInstalled > 0) [armed addObject:@"strong"];
    }
    if (armed.count > 0) {
        static BOOL pendingMarked = NO;
        if (!pendingMarked) { pendingMarked = YES; FLEXingLATMarkPending(armed); }
    }
    FLEXingLATNote(@"launchterm.ready",
        [NSString stringWithFormat:@"%@ s0=%ld strong=%ld s0Disabled=%d strongDisabled=%d", bundleID,
         (long)gLATS0Installed, (long)gLATStrongInstalled, gLATS0Disabled, gLATStrongDisabled]);
}

static void FLEXingLATRestore(BOOL timersOnly) {
    NSMutableArray *keep = [NSMutableArray array];
    for (FLEXingLATHook *h in FLEXingLATHooks()) {
        if (timersOnly && !h.timerHook) { [keep addObject:h]; continue; }
        if (h.host && h.selector) {
            // 统一走仲裁层：不在链顶时只标记撤销，绝不覆盖别人的钩子。
            FLEXingHookRegistryRestore(h.host, h.selector, h.isClassMethod, h.label);
        } else if (h.method && h.original) {
            method_setImplementation(h.method, h.original);
        }
        if (!h.timerHook) {
            [FLEXingLATInstalledKeys() removeObject:h.label];
        }
    }
    [FLEXingLATHooks() setArray:keep];
}

void FLEXingLaunchAdTerminatorTeardown(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLaunchAdTerminatorTeardown(); });
        return;
    }
    FLEXingLATRestore(NO);
    gLATRetryCancelled = YES;
    gLATTimerArmed = NO;
    gLATS0Installed = 0;
    gLATS0DeferredToFlow = 0;
    [gLATDeferredFlowKeys removeAllObjects];
    gLATStrongInstalled = 0;
    gLATRuleHandledLaunch = NO;
    if (gLATS1TriedMap) [gLATS1TriedMap removeAllObjects];
}

#pragma mark - S2：定时器记录

/// 定时器 action 白名单：只点「倒计时 / 心跳推进」这类 selector，
/// 避免把 App 用于埋点、轮询、心跳的 1 秒重复定时器也连着 fire 15 次。
static BOOL FLEXingLATTimerActionLooksCountdown(NSString *action) {
    if (action.length == 0) return NO;
    NSString *lower = action.lowercaseString;
    // skip / count 覆盖七猫自研开屏的 tapSkip / skipTimerTick / countTimer 命名；
    // 这些 timer 的 target 还必须命中开屏类或专用跳过视图（见下方 target 判定）。
    for (NSString *t in @[@"countdown", @"count", @"tick", @"remain", @"left", @"time", @"timer",
                          @"second", @"sec", @"skip"]) {
        if ([lower containsString:t]) return YES;
    }
    return NO;
}

/// S2 的 target 白名单：开屏类本体，或明确属于开屏跳过 / 关闭控件的类
/// （QMAd.YYSkipTimerView、QMAd.YYAdCloseView、QMAd.CloseIconView、QXMAdSDK.QMSkipTimerView）。
/// 只认这些命名，普通业务定时器不会被 fire。
static BOOL FLEXingLATTimerTargetLikelySplash(id target) {
    if (!target) return NO;
    NSString *cn = NSStringFromClass(object_getClass(target)) ?: @"";
    if (FLEXingLaunchAdTerminatorClassLooksLaunch(cn)) return YES;
    NSString *lower = cn.lowercaseString;
    return [lower containsString:@"skiptimer"] || [lower containsString:@"skipbutton"] ||
           [lower containsString:@"adclose"] || [lower containsString:@"closeicon"] ||
           [lower containsString:@"splashbutton"];
}

/// 从一段文本里取倒计时数字（"5s" / "3 秒" / "00:05"），不像倒计时返回 -1。
static NSInteger FLEXingLATCountdownValueInText(NSString *text) {
    NSString *s = [text stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0 || s.length > 8) return -1;
    NSString *lower = s.lowercaseString;
    BOOL timeish = [s containsString:@"秒"] || [s containsString:@":"] ||
                   [lower containsString:@"s"] || [lower containsString:@"sec"];
    if (!timeish) return -1;
    NSCharacterSet *digits = NSCharacterSet.decimalDigitCharacterSet;
    NSInteger best = -1, cur = 0;
    BOOL inRun = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ([digits characterIsMember:c]) {
            cur = cur * 10 + (NSInteger)(c - '0');
            inRun = YES;
        } else {
            if (inRun && cur > best) best = cur;
            cur = 0; inRun = NO;
        }
    }
    if (inRun && cur > best) best = cur;
    return best;
}

/// 当前屏上可见的最大倒计时数字；看不到倒计时返回 -1（此时退回旧行为，不做递减判定）。
static NSInteger FLEXingLATVisibleCountdownValue(void) {
    NSInteger best = -1;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.hidden || w.alpha < 0.01) continue;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
        NSInteger budget = 600;
        while (stack.count > 0 && budget-- > 0) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v.hidden || v.alpha < 0.01) continue;
            if ([v isKindOfClass:UILabel.class] && ((UILabel *)v).text.length > 0) {
                NSInteger val = FLEXingLATCountdownValueInText(((UILabel *)v).text);
                if (val >= 0 && val > best) best = val;
            }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
    }
    return best;
}

static void FLEXingLATRecordTimer(NSTimer *timer, id target, SEL action,
                                  NSTimeInterval interval, BOOL repeats) {
    if (!timer || !gLATTimerArmed || !repeats || interval <= 0 || interval > 1.1 || !target) return;
    [gLATTimerLock lock];
    if (gLATTimerTargets.count < 64) {
        [gLATTimerTargets setObject:target forKey:timer];
        if (action) [gLATTimerActions setObject:NSStringFromSelector(action) forKey:timer];
        gLATTimersCaptured++;
    }
    [gLATTimerLock unlock];
}

static void FLEXingLATHookTimerFactory(SEL sel, BOOL scheduled) {
    Method m = class_getClassMethod(NSTimer.class, sel);   // 已确定的具体类，主线程，安全
    if (!m) return;
    NSString *owner = [@"timer:" stringByAppendingString:NSStringFromSelector(sel)];
    typedef NSTimer *(*Factory)(id, SEL, NSTimeInterval, id, SEL, id, BOOL);
    __block Factory orig = NULL;
    IMP imp = imp_implementationWithBlock(^NSTimer *(__unsafe_unretained id self_, NSTimeInterval ti,
                                                     __unsafe_unretained id target, SEL action,
                                                     __unsafe_unretained id userInfo, BOOL repeats) {
        NSTimer *timer = orig ? orig(self_, sel, ti, target, action, userInfo, repeats) : nil;
        FLEXingLATRecordTimer(timer, target, action, ti, repeats);
        return timer;
    });
    orig = (Factory)FLEXingHookRegistryInstall(m, NSTimer.class, sel, YES, owner, imp);
    if (!orig) return;
    (void)scheduled;
    FLEXingLATRegister(m, (IMP)orig, owner, YES, NSTimer.class, sel, YES);
}

void FLEXingLaunchAdTerminatorArmTimerCapture(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLaunchAdTerminatorArmTimerCapture(); });
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLATTimerLock = [NSLock new];
        gLATTimerTargets = [NSMapTable weakToWeakObjectsMapTable];
        gLATTimerActions = [NSMapTable weakToStrongObjectsMapTable];
    });
    if (gLATTimerArmed) return;
    gLATTimerArmed = YES;
    FLEXingLATHookTimerFactory(@selector(scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:), YES);
    FLEXingLATHookTimerFactory(@selector(timerWithTimeInterval:target:selector:userInfo:repeats:), NO);
    FLEXingLATNote(@"launchterm.timer.arm", @"");
}

void FLEXingLaunchAdTerminatorDisarmTimerCapture(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ FLEXingLaunchAdTerminatorDisarmTimerCapture(); });
        return;
    }
    if (!gLATTimerArmed) return;
    gLATTimerArmed = NO;
    FLEXingLATRestore(YES);
    FLEXingLATNote(@"launchterm.timer.disarm",
        [NSString stringWithFormat:@"captured=%ld", (long)gLATTimersCaptured]);
}

/// 对开屏相关定时器连续 fire，直到它自己 invalidate（App 的倒计时走到 0 会自己收尾）。
/// 2026-12-09：fire 前校验 action selector 语义；能看到倒计时时，只有数字真的变小才继续。
static NSInteger FLEXingLATFireSplashTimers(NSOrderedSet *owners) {
    if (!gLATTimerTargets) return 0;
    NSMutableArray<NSTimer *> *timers = [NSMutableArray array];
    [gLATTimerLock lock];
    for (NSTimer *t in gLATTimerTargets.keyEnumerator) {
        id target = [gLATTimerTargets objectForKey:t];
        if (!t.isValid || !target) continue;
        NSString *action = [gLATTimerActions objectForKey:t];
        BOOL looksLaunch = FLEXingLATTimerTargetLikelySplash(target);
        BOOL related = [owners containsObject:target] || looksLaunch;
        if (!related) continue;
        // 有 action 的必须过倒计时白名单；拿不到 action 的只接受开屏类 target。
        if (action.length > 0) {
            if (!FLEXingLATTimerActionLooksCountdown(action)) continue;
        } else if (!looksLaunch) {
            continue;
        }
        [timers addObject:t];
    }
    [gLATTimerLock unlock];
    NSInteger fired = 0;
    for (NSTimer *t in timers) {
        NSInteger before = FLEXingLATVisibleCountdownValue();
        // 屏上没有可核对的倒计时时不再连点 15 次：降到 5 次，降低误伤业务定时器的代价。
        NSInteger cap = (before < 0) ? 5 : 15;
        for (NSInteger k = 0; k < cap && t.isValid; k++) {
            @try { [t fire]; fired++; } @catch (__unused NSException *e) { break; }
            if (before < 0) continue;              // 屏上没有倒计时可核对：保留旧上限
            NSInteger after = FLEXingLATVisibleCountdownValue();
            if (after < 0) break;                  // 倒计时消失 = 大概率已收尾
            if (after >= before) {                 // 没变小 = 不是倒计时定时器，这次 fire 不算成功
                fired--;
                break;
            }
            before = after;
        }
    }
    if (fired > 0) {
        gLATTimerFires += fired;
        FLEXingLATNote(@"launchterm.s2.fire", [NSString stringWithFormat:@"timers=%lu fires=%ld",
                                               (unsigned long)timers.count, (long)fired]);
    }
    return fired;
}

#pragma mark - S1：拥有者链 + 结束方法

static BOOL FLEXingLATNameLooksLaunch(NSString *name);

static NSMapTable *FLEXingLATS1TriedMapRef(void) {
    @synchronized ([NSNull null]) {
        if (!gLATS1TriedMap) {
            gLATS1TriedMap = [NSMapTable weakToStrongObjectsMapTable];
        }
        return gLATS1TriedMap;
    }
}

/// 排除 FLEX 自身悬浮窗与键盘 / 输入特效 / 状态栏系统浮层窗口（不依赖外部类名硬编码）。
static BOOL FLEXingLATWindowIsOverlayOrFLEX(UIWindow *w) {
    if (!w) return YES;
    NSString *cn = NSStringFromClass(w.class) ?: @"";
    if ([cn hasPrefix:@"FLEX"]) return YES;
    NSString *lower = cn.lowercaseString;
    return [lower containsString:@"keyboard"] || [lower containsString:@"texteffects"] ||
           [lower containsString:@"statusbar"] || [lower containsString:@"candidatetoolbar"];
}

/// 视图自身与祖先（到 w 为止）在屏幕上都可见。
static BOOL FLEXingLATViewChainVisibleInWindow(UIView *v, UIWindow *w) {
    if (!v) return NO;
    UIView *cur = v;
    NSInteger guard = 0;
    while (cur && guard++ < 16) {
        if (cur.hidden || cur.alpha < 0.01) return NO;
        if (cur == w) return YES;
        cur = cur.superview;
    }
    return NO;
}

static BOOL FLEXingLATViewClassIsLaunchShell(NSString *clsName) {
    if (clsName.length == 0) return NO;
    if (FLEXingLaunchAdTerminatorClassLooksLaunch(clsName) || FLEXingLATNameLooksLaunch(clsName)) return YES;
    NSString *lower = clsName.lowercaseString;
    return [lower containsString:@"splash"] || [lower containsString:@"kaiping"];
}

/// 收集当前 App 中「承载开屏会话的窗口」及窗口树里的开屏视图（含被规则 hidden 的开屏广告视图）。
/// 为什么必须看 hidden 子视图：规则把 MTBSplashAdView 之类藏掉后，外层仍是普通 UIWindow +
/// logo 容器 VC（类名不带 splash），只看可见性会以为开屏已经没了，实际窗口还在后台等计时。
static void FLEXingLATCollectLaunchSessionWindows(NSMutableArray<UIWindow *> *outWindows,
                                                  NSMutableArray<UIView *> *outLaunchViews) {
    if (!NSThread.isMainThread || !outWindows || !outLaunchViews) return;
    CGRect screenB = [UIScreen mainScreen].bounds;
    if (screenB.size.width <= 0 || screenB.size.height <= 0) return;
    NSArray<UIWindow *> *all = UIApplication.sharedApplication.windows;
    NSInteger scannedWin = 0;
    for (UIWindow *w in all) {
        if (![w isKindOfClass:UIWindow.class] || FLEXingLATWindowIsOverlayOrFLEX(w)) continue;
        if (w.bounds.size.width < screenB.size.width * 0.7 || w.bounds.size.height < screenB.size.height * 0.7) continue;
        if (++scannedWin > 16) break;

        NSString *wcls = NSStringFromClass(w.class) ?: @"";
        NSString *ident = (w.accessibilityIdentifier ?: @"").lowercaseString;
        UIViewController *topVC = w.rootViewController;
        NSInteger vguard = 0;
        while (topVC && topVC.presentedViewController && !topVC.presentedViewController.isBeingDismissed && vguard++ < 8) {
            topVC = topVC.presentedViewController;
        }
        NSString *topVCCls = topVC ? (NSStringFromClass(topVC.class) ?: @"") : @"";
        BOOL shellHit = [ident containsString:@"splash"] || [ident containsString:@"kaiping"] ||
                        [ident containsString:@"launchwindow"] ||
                        FLEXingLATNameLooksLaunch(wcls) ||
                        (w.rootViewController && (FLEXingLATNameLooksLaunch(NSStringFromClass(w.rootViewController.class)) ||
                                                 FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(w.rootViewController.class)))) ||
                        (topVC && (FLEXingLATNameLooksLaunch(topVCCls) || FLEXingLaunchAdTerminatorClassLooksLaunch(topVCCls)));

        NSMutableArray<UIView *> *winLaunchViews = [NSMutableArray array];
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
        NSInteger budget = 320;
        while (stack.count > 0 && budget-- > 0) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            NSString *vcls = NSStringFromClass(v.class) ?: @"";
            if (v != w && [v isKindOfClass:UIView.class] && !(v isKindOfClass:UIWindow.class) &&
                FLEXingLATViewClassIsLaunchShell(vcls)) {
                if (![winLaunchViews containsObject:v]) [winLaunchViews addObject:v];
                if (winLaunchViews.count >= 12) continue;
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }

        if (shellHit || winLaunchViews.count > 0) {
            if (![outWindows containsObject:w]) [outWindows addObject:w];
            for (UIView *lv in winLaunchViews) {
                if (![outLaunchViews containsObject:lv]) [outLaunchViews addObject:lv];
            }
        }
    }
}

/// 从开屏视图 / VC / delegate 的安全 getter（0 参、@ 返回）发现会话管理器实例。
/// 典型场景：Manager 不挂在 responder chain 上（只持有 window），但它会被 VC / view 的
/// splashManager / adManager 引用，或 view 的 delegate 本身就是 Manager。
static void FLEXingLATDiscoverSessionManagers(NSArray *seeds, NSMutableArray *outManagers) {
    if (!outManagers) return;
    for (id seed in seeds) {
        if (!seed) continue;
        NSString *seedCls = NSStringFromClass(object_getClass(seed)) ?: @"";
        BOOL seedLooksLaunch = [seedCls.lowercaseString containsString:@"splash"] ||
                               [seedCls.lowercaseString containsString:@"launch"] ||
                               FLEXingLaunchAdTerminatorClassLooksLaunch(seedCls);
        NSArray<NSString *> *keys = seedLooksLaunch
            ? @[@"splashManager", @"splashAdManager", @"adManager", @"manager"] : @[];
        for (NSString *key in keys) {
            SEL getter = NSSelectorFromString(key);
            Method m = FLEXingLATFindMethod(object_getClass(seed), getter, NULL);
            if (!m || FLEXingLATReturnType(m) != '@' || method_getNumberOfArguments(m) != 2) continue;
            @try {
                id val = ((id (*)(id, SEL))objc_msgSend)(seed, getter);
                if (!val || [val isKindOfClass:UIView.class]) continue;
                NSString *mc = NSStringFromClass(object_getClass(val)) ?: @"";
                NSString *ml = mc.lowercaseString;
                if (([ml containsString:@"splash"] || [ml containsString:@"launch"] ||
                     FLEXingLaunchAdTerminatorClassLooksLaunch(mc)) &&
                    ![outManagers containsObject:val]) {
                    [outManagers addObject:val];
                }
            } @catch (__unused NSException *e) {}
        }
        // 非 UIView 的 delegate 且类名像开屏管理器：也纳入候选
        id d = FLEXingLATDelegateOf(seed);
        if (d && ![d isKindOfClass:UIView.class]) {
            NSString *dc = NSStringFromClass(object_getClass(d)) ?: @"";
            if ((dc.lowercaseString.length > 0 && ([dc.lowercaseString containsString:@"splash"] ||
                 FLEXingLaunchAdTerminatorClassLooksLaunch(dc))) &&
                ![outManagers containsObject:d]) {
                [outManagers addObject:d];
            }
        }
    }
}

static NSOrderedSet *FLEXingLATOwnersForAnchor(UIView *anchor, NSMapTable *delegateOf) {
    NSMutableOrderedSet *priority = [NSMutableOrderedSet orderedSet];  // 开屏视图 / Manager 优先调
    NSMutableOrderedSet *owners = [NSMutableOrderedSet orderedSet];    // responder chain 常规拥有者
    NSMutableArray *adObjects = [NSMutableArray array];
    NSMutableArray *seeds = [NSMutableArray array];
    UIResponder *r = anchor;
    NSInteger depth = 0;
    while (r && depth++ < 30) {
        NSString *cn = NSStringFromClass(object_getClass(r));
        if ([r isKindOfClass:UIViewController.class]) {
            [owners addObject:r];
            UIViewController *vc = (UIViewController *)r;
            if (vc.presentingViewController) [owners addObject:vc.presentingViewController];
            if (vc.parentViewController) [owners addObject:vc.parentViewController];
            if (FLEXingLaunchAdTerminatorClassLooksLaunch(cn)) { [adObjects addObject:r]; [seeds addObject:r]; }
        } else if (FLEXingLaunchAdTerminatorClassLooksLaunch(cn)) {
            [owners addObject:r];
            [adObjects addObject:r];
            [seeds addObject:r];
        }
        r = r.nextResponder;
    }
    UIWindow *window = anchor.window;
    if (window) {
        if (FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(window.class))) {
            [owners addObject:window]; [adObjects addObject:window];
        }
        if (window.rootViewController) [owners addObject:window.rootViewController];
    }

    // 全窗口补齐开屏会话（即使外部 anchor 为 nil 或外层窗口名/VC 名不含 splash，如 splashWindow + PortraitVC）
    NSMutableArray<UIWindow *> *sessionWindows = [NSMutableArray array];
    NSMutableArray<UIView *> *launchViews = [NSMutableArray array];
    FLEXingLATCollectLaunchSessionWindows(sessionWindows, launchViews);
    for (UIWindow *w in sessionWindows) {
        if (w.rootViewController) {
            [owners addObject:w.rootViewController];
            [seeds addObject:w.rootViewController];
        }
    }
    for (UIView *lv in launchViews) {
        [priority addObject:lv];
        [seeds addObject:lv];
        [adObjects addObject:lv];
        if (delegateOf && ![delegateOf objectForKey:lv]) [delegateOf setObject:lv forKey:lv];
    }

    // 广告对象 / 广告 VC / 开屏视图的 delegate：SDK 结束回调的接收方（Manager 常在这里）
    for (id obj in [adObjects copy]) {
        id d = FLEXingLATDelegateOf(obj);
        if (d && ![d isKindOfClass:UIView.class]) {
            if ([priority containsObject:obj]) [priority addObject:d];  // 放在对应开屏视图后优先尝试
            else [owners addObject:d];
            [seeds addObject:d];
            if (delegateOf && ![delegateOf objectForKey:d]) [delegateOf setObject:obj forKey:d];
        }
    }

    NSMutableArray *managers = [NSMutableArray array];
    FLEXingLATDiscoverSessionManagers(seeds, managers);
    for (id m in managers) {
        [priority addObject:m];
        if (delegateOf && ![delegateOf objectForKey:m]) {
            id adRef = launchViews.firstObject ?: (id)anchor;
            if (adRef) [delegateOf setObject:adRef forKey:m];
        }
    }

    NSMutableOrderedSet *merged = [[NSMutableOrderedSet alloc] initWithOrderedSet:priority];
    for (id o in owners) [merged addObject:o];
    id appDelegate = UIApplication.sharedApplication.delegate;
    if (appDelegate) [merged addObject:appDelegate];
    return merged;
}

/// 外部 anchor 为空 / 已脱窗时，自动找一个开屏会话锚点（优先被规则藏掉的开屏视图或开屏窗口 rootView）。
static UIView *FLEXingLATFindSessionAnchorView(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    NSMutableArray<UIView *> *launchViews = [NSMutableArray array];
    FLEXingLATCollectLaunchSessionWindows(windows, launchViews);
    if (launchViews.count > 0) return launchViews.firstObject;
    for (UIWindow *w in windows) {
        if (w.rootViewController.viewIfLoaded) return w.rootViewController.viewIfLoaded;
        return w;
    }
    return nil;
}

/// 开屏遮挡窗口是否仍可见并盖在首页前（即使里面的广告 View 已被规则隐藏）。
BOOL FLEXingLaunchAdTerminatorHasVisibleLaunchObstruction(void) {
    if (!NSThread.isMainThread) return NO;
    CGRect screenB = [UIScreen mainScreen].bounds;
    if (screenB.size.width <= 0 || screenB.size.height <= 0) return NO;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (![w isKindOfClass:UIWindow.class] || FLEXingLATWindowIsOverlayOrFLEX(w)) continue;
        if (w.hidden || w.alpha < 0.01) continue;
        if (w.bounds.size.width < screenB.size.width * 0.7 || w.bounds.size.height < screenB.size.height * 0.7) continue;
        if (!w.rootViewController) continue;  // rootVC 已清空，窗口本体不再承载开屏

        NSString *wcls = NSStringFromClass(w.class) ?: @"";
        NSString *ident = (w.accessibilityIdentifier ?: @"").lowercaseString;
        UIViewController *topVC = w.rootViewController;
        NSInteger vguard = 0;
        while (topVC && topVC.presentedViewController && !topVC.presentedViewController.isBeingDismissed && vguard++ < 8) {
            topVC = topVC.presentedViewController;
        }
        NSString *topVCCls = topVC ? (NSStringFromClass(topVC.class) ?: @"") : @"";
        BOOL shellHit = [ident containsString:@"splash"] || [ident containsString:@"kaiping"] ||
                        [ident containsString:@"launchwindow"] ||
                        FLEXingLATNameLooksLaunch(wcls) ||
                        (topVC && (FLEXingLATNameLooksLaunch(topVCCls) || FLEXingLaunchAdTerminatorClassLooksLaunch(topVCCls)));

        BOOL visibleLaunchViewHit = NO;
        if (!shellHit) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:w];
            NSInteger budget = 260;
            while (stack.count > 0 && budget-- > 0) {
                UIView *v = stack.lastObject;
                [stack removeLastObject];
                if (v != w && v.hidden == NO) {
                    NSString *vcls = NSStringFromClass(v.class) ?: @"";
                    if (FLEXingLATViewClassIsLaunchShell(vcls) && FLEXingLATViewChainVisibleInWindow(v, w)) {
                        CGRect r = [v convertRect:v.bounds toView:w];
                        if (r.size.width >= w.bounds.size.width * 0.7 && r.size.height >= w.bounds.size.height * 0.7) {
                            visibleLaunchViewHit = YES;
                            break;
                        }
                    }
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
        }
        if (!shellHit && !visibleLaunchViewHit) continue;

        // 必须确实盖在其它窗口上面（层级提升 / 是 keyWindow / 同容器 sibling 顺序在其它可见窗口之上），
        // 避免 SDK 把 splashWindow 层级降到主窗口之后仍常驻时误判遮挡。
        if (w.windowLevel > UIWindowLevelNormal + 0.5 || w.isKeyWindow) return YES;
        UIView *container = w.superview;
        if (container && w.windowLevel >= UIWindowLevelNormal - 0.5) {
            NSArray<UIView *> *sibs = container.subviews;
            NSUInteger idx = [sibs indexOfObject:w];
            if (idx != NSNotFound && idx > 0) {
                for (NSUInteger k = 0; k < idx; k++) {
                    UIView *below = sibs[k];
                    if ([below isKindOfClass:UIWindow.class] && !below.hidden && below.alpha >= 0.01) return YES;
                }
            }
        }
    }
    return NO;
}

static NSInteger FLEXingLATScoreEndSelector(NSString *name, BOOL isDelegate, BOOL isAppDelegate,
                                            BOOL ownerLooksLaunch) {
    NSString *lower = name.lowercaseString;
    if ([lower hasPrefix:@"_"] || [lower hasPrefix:@"."] || [lower hasPrefix:@"add"] ||
        [lower hasPrefix:@"set"]) return 0;   // setter 不会关广告，绝不作为结束候选
    for (NSString *bad in @[@"will", @"should", @"can", @"layout", @"dealloc", @"load", @"request",
                            @"present", @"appear", @"observer", @"animat", @"gesture", @"scroll",
                            @"setup", @"init", @"fail", @"error", @"show", @"track", @"report",
                            @"log", @"stat", @"cancelprevious", @"fromsuperview", @"didfinishlaunching",
                            @"hasbeen", @"debug"]) {
        if ([lower containsString:bad]) return 0;
    }
    // 「跳过/关闭按钮动作」往往叫 skipSplashButtonClicked: / closeBtnClick:：旧口径见 click 就拒，
    // 把 SDK 现成的「模拟点跳过」原生入口全毙了。只保留不含结束词的普通点击手势回调拒绝。
    if ([lower containsString:@"click"] || [lower containsString:@"tap"] || [lower containsString:@"touch"]) {
        BOOL actionish = [lower containsString:@"skip"] || [lower containsString:@"close"] ||
                         [lower containsString:@"dismiss"];
        if (!actionish) return 0;
    }
    BOOL subject = ownerLooksLaunch ||
                   [lower containsString:@"splash"] || [lower containsString:@"launch"] ||
                   [lower containsString:@"advert"] || [lower containsString:@"startad"] ||
                   [lower containsString:@"spad"] || FLEXingLATHasAdWord(name.UTF8String) ||
                   [lower hasPrefix:@"ad"];
    BOOL closeSkip = [lower containsString:@"close"] || [lower containsString:@"dismiss"] ||
                     [lower containsString:@"skip"];
    BOOL finishLike = [lower containsString:@"finish"] || [lower containsString:@"didend"] ||
                      [lower hasSuffix:@"end"] || [lower containsString:@"timeover"] ||
                      [lower containsString:@"timeout"];
    BOOL destroyOrReset = ownerLooksLaunch &&
                          ([lower containsString:@"destroy"] || [lower containsString:@"resetwindow"]);
    BOOL endWord = closeSkip || finishLike || destroyOrReset ||
                   [lower containsString:@"remove"] || [lower containsString:@"hide"];
    BOOL enterMain = ([lower hasPrefix:@"enter"] || [lower hasPrefix:@"goto"] || [lower hasPrefix:@"jump"] ||
                      [lower hasPrefix:@"go"]) &&
                     ([lower containsString:@"main"] || [lower containsString:@"home"] ||
                      [lower containsString:@"rootvc"] || [lower containsString:@"tabbar"]);
    // 优先级：自身/View/Manager 的原生 skip & close > finish > 关窗/resetWindow > AppDelegate 收尾 > 进主页方法。
    if (closeSkip && subject) {
        NSInteger s = isAppDelegate ? 20 : (isDelegate ? 26 : 24);
        // 以 close / skip / dismiss 开头的动作名才是真关闭入口（高于带长后缀的噪音方法）。
        if ([lower hasPrefix:@"close"] || [lower hasPrefix:@"skip"] || [lower hasPrefix:@"dismiss"]) s += 4;
        return s;
    }
    if (finishLike && subject) return isAppDelegate ? 16 : 20;
    if (destroyOrReset) return 13;
    if (enterMain && (isAppDelegate || isDelegate)) return 12;
    if (endWord && subject) return 9;
    return 0;
}

static NSHashTable *FLEXingLATEndFiredObjects(void) {
    static NSHashTable *t;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [NSHashTable weakObjectsHashTable]; });
    return t;
}

BOOL FLEXingLaunchAdTerminatorHasEndedObject(id object) {
    if (!object) return NO;
    @synchronized ([NSNull null]) {
        return [FLEXingLATEndFiredObjects() containsObject:object];
    }
}

void FLEXingLaunchAdTerminatorNoteEndedObject(id object) {
    if (!object) return;
    @synchronized ([NSNull null]) {
        [FLEXingLATEndFiredObjects() addObject:object];
    }
}

/// 精确 ABI 调用 0~2 个用户参数的 void 方法。kinds 元素：0 = id（对象），1 = BOOL（传 NO）。
/// 绝不把 nil/对象强塞给 block（候选扫描处已用 FLEXingLATArgIsBlock 排除 @? 参数）。
static void FLEXingLATInvokeTypedVoid(id owner, SEL sel, NSArray<NSNumber *> *kinds,
                                      id adObject, BOOL passNilObj) {
    NSUInteger n = kinds.count;
    BOOL k0 = (n >= 1 && [kinds[0] intValue] == 1);   // 1 表示 BOOL
    BOOL k1 = (n >= 2 && [kinds[1] intValue] == 1);
    id o0 = passNilObj ? nil : adObject;
    if (n == 0) {
        ((void (*)(id, SEL))objc_msgSend)(owner, sel);
    } else if (n == 1) {
        if (!k0) ((void (*)(id, SEL, id))objc_msgSend)(owner, sel, o0);
        else ((void (*)(id, SEL, BOOL))objc_msgSend)(owner, sel, NO);
    } else if (n == 2) {
        if (!k0 && !k1) ((void (*)(id, SEL, id, id))objc_msgSend)(owner, sel, o0, o0);
        else if (!k0 && k1) ((void (*)(id, SEL, id, BOOL))objc_msgSend)(owner, sel, o0, NO);
        else if (k0 && !k1) ((void (*)(id, SEL, BOOL, id))objc_msgSend)(owner, sel, NO, o0);
        else ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(owner, sel, NO, NO);
    }
}

static NSInteger FLEXingLATInvokeEndMethods(NSOrderedSet *owners, NSMapTable *delegateOf) {
    id appDelegate = UIApplication.sharedApplication.delegate;
    NSMapTable *triedMap = FLEXingLATS1TriedMapRef();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSInteger invoked = 0;
    for (id owner in owners) {
        if (invoked >= 3) break;
        if (!owner || owner == (id)[NSNull null]) continue;
        NSMutableDictionary *tried = [triedMap objectForKey:owner];
        // 尊重外部 InvokeAdFinish 已调过一次的登记，但只在 S1 首次接管该对象时让路一次；
        // 若窗口没关掉，后续轮次仍可换其它方法重试（旧版终身一次失败后永远不再尝试）。
        if (tried.count == 0 && FLEXingLaunchAdTerminatorHasEndedObject(owner)) continue;

        BOOL isDelegate = [delegateOf objectForKey:owner] != nil;
        BOOL isAppDelegate = (owner == appDelegate);
        id adObject = [delegateOf objectForKey:owner];
        Class cls = object_getClass(owner);
        BOOL ownerLooksLaunch = FLEXingLaunchAdTerminatorClassLooksLaunch(
            NSStringFromClass(cls) ?: @"");
        SEL best = NULL; NSInteger bestScore = 0;
        NSArray<NSNumber *> *bestKinds = nil;
        BOOL bestPassNil = YES;
        NSInteger guard = 0;
        while (cls && guard++ < 4 && !FLEXingLATIsSystemClassName(class_getName(cls))) {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count; i++) {
                Method m = methods[i];
                unsigned int rawArgc = method_getNumberOfArguments(m);
                if (rawArgc < 2 || rawArgc > 4) continue;   // 用户参数 0~2 个
                if (FLEXingLATReturnType(m) != 'v') continue;
                NSMutableArray<NSNumber *> *kinds = [NSMutableArray array];
                BOOL ok = YES;
                for (unsigned int a = 2; a < rawArgc; a++) {
                    if (FLEXingLATArgIsBlock(m, a)) { ok = NO; break; }  // block 参数绝不乱塞
                    char at = FLEXingLATArgType(m, a);
                    if (at == '@') [kinds addObject:@0];
                    else if (at == 'B' || at == 'c') [kinds addObject:@1];  // resetWindow:animated: 传 NO,NO
                    else { ok = NO; break; }
                }
                if (!ok) continue;
                SEL sel = method_getName(m);
                NSString *selKey = NSStringFromSelector(sel);
                NSNumber *lastT = tried ? [tried objectForKey:selKey] : nil;
                if (lastT && (now - lastT.doubleValue) < 2.0) continue;  // 同方法 2s 内不重发
                NSString *name = selKey;
                // AppDelegate 只认带开屏/广告主语或进主页语义的方法。
                if (isAppDelegate && !(FLEXingLATHasAdWord(name.UTF8String) ||
                    [name.lowercaseString containsString:@"splash"] || [name.lowercaseString containsString:@"launch"] ||
                    [name.lowercaseString containsString:@"home"] || [name.lowercaseString containsString:@"main"])) continue;
                NSInteger score = FLEXingLATScoreEndSelector(name, isDelegate, isAppDelegate, ownerLooksLaunch);
                if (score > bestScore) {
                    bestScore = score;
                    best = sel;
                    bestKinds = kinds;
                    NSString *low = name.lowercaseString;
                    // 按钮 sender / 自身方法传 nil 最稳；delegate / AppDelegate 回调传 adObject（可为 nil）。
                    bestPassNil = !isDelegate && !isAppDelegate &&
                                  ([low containsString:@"click"] || [low containsString:@"button"] ||
                                   [low containsString:@"skip"] || [low containsString:@"close"] ||
                                   bestKinds.count > 0);
                }
            }
            free(methods);
            cls = class_getSuperclass(cls);
        }
        if (!best) continue;
        if (!tried) {
            tried = [NSMutableDictionary dictionary];
            [triedMap setObject:tried forKey:owner];
        }
        [tried setObject:@(now) forKey:NSStringFromSelector(best)];
        @try {
            FLEXingLATInvokeTypedVoid(owner, best, bestKinds ?: @[], adObject, bestPassNil);
            invoked++;
            gLATEndCalls++;
            FLEXingLATNote(@"launchterm.s1.end", [NSString stringWithFormat:@"%@ -%@",
                           NSStringFromClass(object_getClass(owner)), NSStringFromSelector(best)]);
        } @catch (__unused NSException *e) {}
    }
    return invoked;
}

/// S2T（GCD timer 时代的时间层）：直接触发开屏 Manager 上的「计时到点 / 时长结束」void 方法。
/// 像美图的 timerSource 是 dispatch_source_t，不是 NSTimer，S2 的 [t fire] 永远够不到它；
/// 但计时器到点执行的就是 fireSplashDurationTimer 这一类方法，直接调它即等价于计时结束，
/// 让 SDK 自己走 resetWindow / destroySplashWindow / delegate 回调完整收尾，而不是杀计时器冻死状态机。
static NSInteger FLEXingLATInvokeTimerFinishMethods(NSOrderedSet *owners) {
    NSMapTable *triedMap = FLEXingLATS1TriedMapRef();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSInteger fired = 0;
    for (id owner in owners) {
        if (fired >= 1) break;
        if (!owner || owner == (id)[NSNull null] || owner == UIApplication.sharedApplication.delegate) continue;
        NSString *clsName = NSStringFromClass(object_getClass(owner)) ?: @"";
        NSString *clsLow = clsName.lowercaseString;
        BOOL strongTimerOwner = [clsLow containsString:@"splash"] || [clsLow containsString:@"kaiping"] ||
                                [clsLow containsString:@"launchad"] || FLEXingLaunchAdTerminatorClassLooksLaunch(clsName);
        if (!strongTimerOwner) continue;

        NSMutableDictionary *tried = [triedMap objectForKey:owner];
        SEL best = NULL;
        BOOL bestNeedsBool = NO;
        NSInteger guard = 0;
        Class cls = object_getClass(owner);
        while (cls && guard++ < 4 && !FLEXingLATIsSystemClassName(class_getName(cls))) {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count; i++) {
                Method m = methods[i];
                unsigned int rawArgc = method_getNumberOfArguments(m);
                if (rawArgc < 2 || rawArgc > 3) continue;
                if (FLEXingLATReturnType(m) != 'v') continue;
                BOOL needsBool = NO;
                if (rawArgc == 3) {
                    if (FLEXingLATArgIsBlock(m, 2)) continue;
                    char at = FLEXingLATArgType(m, 2);
                    if (at != 'B' && at != 'c') continue;
                    needsBool = YES;
                }
                NSString *name = NSStringFromSelector(method_getName(m)).lowercaseString;
                // 白名单只收明确的「计时到点」语义；排除启动/停止/重置计时器，绝不调用 startTimer。
                BOOL isFinishTick = ([name containsString:@"firesplash"] ||
                                     [name containsString:@"countdownfinish"] ||
                                     [name containsString:@"countdowntimeup"] ||
                                     [name containsString:@"timerfinish"] ||
                                     [name containsString:@"timertimeup"] ||
                                     [name containsString:@"durationtimeup"] ||
                                     [name containsString:@"timerdidend"] ||
                                     [name containsString:@"ontimeup"]);
                if (!isFinishTick) continue;
                for (NSString *bad in @[@"start", @"init", @"stop", @"invalidate", @"cancel", @"pause", @"reset", @"schedule"]) {
                    if ([name containsString:bad]) { isFinishTick = NO; break; }
                }
                if (!isFinishTick) continue;
                NSString *tKey = [@"__timer__" stringByAppendingString:name];
                NSNumber *lastT = tried ? [tried objectForKey:tKey] : nil;
                if (lastT && (now - lastT.doubleValue) < 4.0) continue;
                best = method_getName(m);
                bestNeedsBool = needsBool;
                break;
            }
            free(methods);
            if (best) break;
            cls = class_getSuperclass(cls);
        }
        if (best) {
            if (!tried) {
                tried = [NSMutableDictionary dictionary];
                [triedMap setObject:tried forKey:owner];
            }
            NSString *tKey = [@"__timer__" stringByAppendingString:NSStringFromSelector(best).lowercaseString];
            [tried setObject:@(now) forKey:tKey];
            @try {
                if (!bestNeedsBool) ((void (*)(id, SEL))objc_msgSend)(owner, best);
                else ((void (*)(id, SEL, BOOL))objc_msgSend)(owner, best, NO);
                fired++;
                gLATTimerFinishCalls++;
                FLEXingLATNote(@"launchterm.s2t.fire", [NSString stringWithFormat:@"%@ -%@",
                               clsName, NSStringFromSelector(best)]);
            } @catch (__unused NSException *e) {}
        }
    }
    return fired;
}

BOOL FLEXingLaunchAdTerminatorFinishSplash(UIView *anchor, NSString **outLayer) {
    if (!NSThread.isMainThread) return NO;
    UIView *effectiveAnchor = anchor;
    if (!effectiveAnchor || !effectiveAnchor.window) {
        UIView *found = FLEXingLATFindSessionAnchorView();
        if (found) effectiveAnchor = found;
    }
    NSMapTable *delegateOf = [NSMapTable weakToWeakObjectsMapTable];
    NSOrderedSet *owners = FLEXingLATOwnersForAnchor(effectiveAnchor, delegateOf);
    NSInteger fired = FLEXingLATFireSplashTimers(owners);
    NSInteger ended = FLEXingLATInvokeEndMethods(owners, delegateOf);
    NSInteger timerFinish = (ended == 0) ? FLEXingLATInvokeTimerFinishMethods(owners) : 0;
    if (outLayer) {
        NSString *layer = nil;
        if (fired > 0 && ended > 0) layer = @"S2+S1";
        else if (fired > 0) layer = @"S2";
        else if (ended > 0) layer = @"S1";
        else if (timerFinish > 0) layer = @"S2T";
        *outLayer = layer;
    }
    return fired > 0 || ended > 0 || timerFinish > 0;
}

/// 供推理引擎泛化 Skip 与 L1 规则安装门禁共用的「自毁式 Skip」判定（详见头文件注释）。
BOOL FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(NSString *className, NSString *selector) {
    if (selector.length == 0) return NO;
    NSString *lower = selector.lowercaseString;
    NSString *clsLower = className.lowercaseString ?: @"";

    BOOL timerLike = [lower containsString:@"countdown"] || [lower containsString:@"timer"] ||
                     [lower containsString:@"duration"];
    BOOL finishLike = [lower containsString:@"finish"] || [lower containsString:@"complete"] ||
                      [lower containsString:@"timeup"] || [lower hasSuffix:@"end"] ||
                      [lower hasSuffix:@"end:"];
    // 1) 倒计时结束动作本身（用户主动点的 skip 动作不含在内）。
    if (timerLike && finishLike && ![lower containsString:@"skip"]) return YES;
    // 计时器 fire 回调：Skip 它等于计时器每次触发都空转。
    if ([lower containsString:@"fire"] && [lower containsString:@"timer"]) return YES;
    // 2) 内部失败通知转发（notiFail...）。
    if ([lower hasPrefix:@"noti"] && ([lower containsString:@"fail"] || [lower containsString:@"error"])) return YES;
    // 3) 开屏类上的 didFail / failToDisplay / failLoading / failToPresent 失败收尾回调。
    BOOL failExit = [lower containsString:@"didfail"] || [lower containsString:@"failtodisplay"] ||
                    [lower containsString:@"failloading"] || [lower containsString:@"failtopresent"];
    BOOL launchCls = [clsLower containsString:@"splash"] || [clsLower containsString:@"launchad"] ||
                     [clsLower containsString:@"kaiping"] || [clsLower containsString:@"openscreen"];
    return failExit && launchCls;
}

#pragma mark - 规则隐藏标记

static const void *kFLEXingLATHiddenByRuleKey = &kFLEXingLATHiddenByRuleKey;

/// 只认开屏语义类名（比 ClassLooksLaunch 严格：后者为了装 S0 钩子也接受普通 AD 整词）。
/// 信息流里的 AdCell / NativeAdView 被规则藏掉时不能被当成「规则处置了开屏」。
static BOOL FLEXingLATNameLooksLaunch(NSString *name) {
    if (name.length == 0) return NO;
    if ([name hasPrefix:@"FLEX"] || [name hasPrefix:@"UI"] || [name hasPrefix:@"_UI"]) return NO;
    NSString *lower = name.lowercaseString;
    for (NSString *t in @[@"splash", @"launch", @"openscreen", @"startup", @"startad",
                          @"startpage", @"startview", @"coldstart", @"welcome", @"kaiping",
                          @"flash", @"spad"]) {
        if ([lower containsString:t]) return YES;
    }
    return NO;
}

/// 视图这次被规则处理，是否算「对开屏的处置」：类名像开屏 / 祖先或窗口 / 顶层 VC 是开屏，
/// 或该视图覆盖 ≥70% 窗口（开屏整屏容器）。只藏页面里某张信息流广告卡片不算，避免
/// 备用跳过因为一条普通信息流规则就整轮让路。
static BOOL FLEXingLATViewLooksLikeLaunchHandling(UIView *view) {
    if (!view || ![view isKindOfClass:UIView.class]) return NO;
    if (FLEXingLATNameLooksLaunch(NSStringFromClass(view.class))) return YES;
    UIView *cursor = view.superview;
    NSInteger depth = 0;
    while (cursor && depth++ < 6) {
        if (FLEXingLATNameLooksLaunch(NSStringFromClass(cursor.class))) return YES;
        cursor = cursor.superview;
    }
    UIWindow *window = view.window;
    if (!window) return NO;
    if (FLEXingLATNameLooksLaunch(NSStringFromClass(window.class))) return YES;
    UIViewController *top = window.rootViewController;
    NSInteger guard = 0;
    while (top && guard++ < 12) {
        if (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
            top = top.presentedViewController;
        } else {
            break;
        }
    }
    if (top && (FLEXingLATNameLooksLaunch(NSStringFromClass(top.class)) ||
                FLEXingLaunchAdTerminatorClassLooksLaunch(NSStringFromClass(top.class))) &&
        top.isViewLoaded && top.view) {
        // 只有藏在开屏 VC 视图树里的视图才算「处置开屏」：开屏盖在顶层时，后面首页
        // 信息流里的 AdCell 被规则藏掉不属于开屏处置。
        UIView *topView = top.view;
        if (view == topView || [view isDescendantOfView:topView]) return YES;
    }
    if (window.bounds.size.width > 0 && window.bounds.size.height > 0) {
        CGRect r = [view convertRect:view.bounds toView:window];
        if (r.size.width >= window.bounds.size.width * 0.70 &&
            r.size.height >= window.bounds.size.height * 0.70) return YES;
    }
    return NO;
}

void FLEXingLaunchAdTerminatorMarkViewHiddenByRule(UIView *view) {
    if (!view) return;
    // 同一个视图只判定一次：持久隐藏的 layoutSubviews 钩子每轮布局都会走到这里，
    // 不能把类名 / 窗口遍历放进布局热路径反复执行。
    if (objc_getAssociatedObject(view, kFLEXingLATHiddenByRuleKey)) return;
    objc_setAssociatedObject(view, kFLEXingLATHiddenByRuleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!gLATRuleHandledLaunch && FLEXingLATViewLooksLikeLaunchHandling(view)) {
        gLATRuleHandledLaunch = YES;
    }
}

BOOL FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd(void) {
    return gLATRuleHandledLaunch;
}

BOOL FLEXingLaunchAdTerminatorViewHiddenByRule(UIView *view) {
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth++ < 10) {
        if ([objc_getAssociatedObject(cursor, kFLEXingLATHiddenByRuleKey) boolValue]) return YES;
        cursor = cursor.superview;
    }
    return NO;
}

#pragma mark - 诊断

NSDictionary<NSString *, id> *FLEXingLaunchAdTerminatorDiagnostics(void) {
    NSArray *log;
    @synchronized ([NSNull null]) { log = [gLATLog copy] ?: @[]; }
    NSMutableArray *hooks = [NSMutableArray array];
    for (FLEXingLATHook *h in FLEXingLATHooks()) if (hooks.count < 80) [hooks addObject:h.label ?: @""];
    return @{
        @"s0Installed": @(gLATS0Installed),
        @"s0DeferredToFlow": @(gLATS0DeferredToFlow),
        @"strongInstalled": @(gLATStrongInstalled),
        @"s0Disabled": @(gLATS0Disabled),
        @"strongDisabled": @(gLATStrongDisabled),
        @"downgrade": gLATDowngradeNote ?: @"",
        @"s0Intercepts": @(gLATS0Intercepts),
        @"failCallbacks": @(gLATFailCallbacks),
        @"dismissBlocks": @(gLATDismissBlocks),
        @"timersCaptured": @(gLATTimersCaptured),
        @"timerFires": @(gLATTimerFires),
        @"endCalls": @(gLATEndCalls),
        @"timerFinishCalls": @(gLATTimerFinishCalls),
        @"hooks": hooks,
        @"log": log,
    };
}
