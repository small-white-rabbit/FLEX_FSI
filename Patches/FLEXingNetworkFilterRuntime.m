//
//  FLEXingNetworkFilterRuntime.m
//  FlexPatch — 网络规则执行引擎（注入侧）
//

#import "FLEXingNetworkFilterRuntime.h"
#import "FLEXingNetworkAdBlocker.h"
#import "FLEXingNetworkProbe.h"
#import "FLEXingRuleStore.h"
#import "Shared/FLEXingNetworkRuleStore.h"
#import "Shared/FLEXingNetworkRuleModel.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingAppConfig.h"
#import "Shared/FLEXingProcessIdentity.h"
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <netdb.h>
#import <dlfcn.h>
#import <string.h>

static NSString * const kFLEXingNetworkFilterHandledKey = @"FLEXingNetworkFilterHandled";

static NSString *gBundleID = nil;
static FLEXingNetworkMatcher *gCurrentMatcher = nil;
static BOOL gStarted = NO;
static BOOL gProtocolRegistered = NO;
static BOOL gDarwinObserverInstalled = NO;
static BOOL gDNSHookInstalled = NO;
static BOOL gProtocolClassesHookInstalled = NO;
static BOOL gProtocolClassesHookActive = NO;
static IMP gOrigProtocolClassesIMP = NULL;

static NSLock *FLEXingRuntimeLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static FLEXingNetworkMatcher *FLEXingRuntimeMatcherSnapshot(NSString **outBundleID) {
    [FLEXingRuntimeLock() lock];
    FLEXingNetworkMatcher *matcher = gCurrentMatcher;
    NSString *bundle = gBundleID;
    [FLEXingRuntimeLock() unlock];
    if (outBundleID) *outBundleID = bundle;
    return matcher;
}

#pragma mark - URL Loading 层（NSURLProtocol）

@interface FLEXingNetworkFilterURLProtocol : NSURLProtocol
@end

@implementation FLEXingNetworkFilterURLProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSURL *url = request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"] &&
        ![scheme isEqualToString:@"ws"] && ![scheme isEqualToString:@"wss"]) return NO;
    if ([NSURLProtocol propertyForKey:kFLEXingNetworkFilterHandledKey inRequest:request]) return NO;
    if (url.host.length == 0) return NO;

    NSString *bundleID = nil;
    FLEXingNetworkMatcher *matcher = FLEXingRuntimeMatcherSnapshot(&bundleID);
    if (!matcher) return NO;

    // 探测：即使没有任何拦截规则也记录请求（返回 NO 不接管请求，只观测不改变行为），
    // 供 FLEX 面板「FlexPatch — 网络规则」展示并一键添加规则。
    [FLEXingNetworkProbe recordURL:url source:@"URL"];

    if (!matcher.hasBlockRules) return NO;

    FLEXingNetworkMatchResult *result =
        [matcher matchHost:url.host
                 URLString:url.absoluteString
                resolvedIP:nil
          includeURLRules:YES
                  bundleID:bundleID];
    return result.matched && result.action == FLEXingNetworkRuleActionBlock;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSURLRequest *request = self.request;
    // 拦截必须以「连接层失败」结束，绝不能合成 204 成功空响应：
    // 204 会让 URLSession 以 error=nil 把零字节 body 交给调用方（data 正是 _NSZeroData），
    // 广告 SDK 把空 NSData 当成已解析的配置对象继续访问属性（sdklogHttpUrl 等），
    // 直接 unrecognized selector 崩在宿主主队列（百度网盘 12-25 22:49 / 23:43 两次闪退）。
    // NSURLErrorCannotFindHost 与 DNS 钩子的 EAI_NONAME 语义一致，SDK 走常规失败分支。
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[NSLocalizedDescriptionKey] = @"host blocked by FLEXing network rule";
    if (request.URL) {
        info[NSURLErrorFailingURLErrorKey] = request.URL;
        info[NSURLErrorFailingURLStringErrorKey] = request.URL.absoluteString ?: @"";
    }
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorCannotFindHost
                                     userInfo:info];
    [self.client URLProtocol:self didFailWithError:error];
}

- (void)stopLoading {
}

@end

#pragma mark - NSURLSessionConfiguration.protocolClasses 注入

// 只靠 +[NSURLProtocol registerClass:] 对 NSURLSession 并不可靠：会话的 protocolClasses
// 在 NSURLSessionConfiguration 创建时就已经定型，App 早期创建的会话、或自己显式设置过
// protocolClasses 的配置都不会带上本协议 —— 表现就是规则已命中、请求却完全没被拦截。
// 这里直接把本协议插进所有配置的 protocolClasses 最前面（canInitWithRequest: 不命中时
// 返回 NO，继续走系统协议），保证 NSURLSession 与 NSURLConnection 两条路都覆盖。
static NSArray *FLEXingHookedProtocolClasses(id self, SEL _cmd) {
    NSArray *original = gOrigProtocolClassesIMP
        ? ((NSArray *(*)(id, SEL))gOrigProtocolClassesIMP)(self, _cmd)
        : nil;
    Class filterClass = [FLEXingNetworkFilterURLProtocol class];
    if (!original) return @[filterClass];
    if ([original containsObject:filterClass]) return original;
    NSMutableArray *list = [original mutableCopy];
    [list insertObject:filterClass atIndex:0];
    return [list copy];
}

static void FLEXingInstallProtocolClassesHookIfNeeded(void) {
    [FLEXingRuntimeLock() lock];
    BOOL already = gProtocolClassesHookInstalled;
    gProtocolClassesHookInstalled = YES;
    [FLEXingRuntimeLock() unlock];
    if (already) return;

    SEL sel = @selector(protocolClasses);
    Method method = NULL;
    @try {
        NSURLSessionConfiguration *probe = [NSURLSessionConfiguration defaultSessionConfiguration];
        Class concrete = probe ? object_getClass(probe) : Nil;
        if (concrete) method = class_getInstanceMethod(concrete, sel);
    } @catch (NSException *exception) {
        method = NULL;
    }
    if (!method) method = class_getInstanceMethod([NSURLSessionConfiguration class], sel);
    if (!method) {
        [FLEXingRuntimeLock() lock];
        gProtocolClassesHookInstalled = NO; // 允许后续 reload 重试
        [FLEXingRuntimeLock() unlock];
        FLEXingTraceLaunch(@"netfilter.urlprotocol.hook", @"skipped (method missing)");
        return;
    }
    IMP current = method_getImplementation(method);
    if (current == (IMP)FLEXingHookedProtocolClasses) {
        gProtocolClassesHookActive = YES;
        return;
    }
    gOrigProtocolClassesIMP = current;
    method_setImplementation(method, (IMP)FLEXingHookedProtocolClasses);
    gProtocolClassesHookActive = YES;
    FLEXingTraceLaunch(@"netfilter.urlprotocol.hook", @"installed");
}

static void FLEXingUpdateProtocolRegistration(BOOL shouldRegister) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [FLEXingRuntimeLock() lock];
        BOOL registered = gProtocolRegistered;
        if (shouldRegister && !registered) {
            gProtocolRegistered = YES;
        } else if (!shouldRegister && registered) {
            gProtocolRegistered = NO;
        } else {
            [FLEXingRuntimeLock() unlock];
            return;
        }
        [FLEXingRuntimeLock() unlock];
        if (shouldRegister) {
            [NSURLProtocol registerClass:[FLEXingNetworkFilterURLProtocol class]];
        } else {
            [NSURLProtocol unregisterClass:[FLEXingNetworkFilterURLProtocol class]];
        }
    });
}

#pragma mark - DNS 层（getaddrinfo）

typedef int (*FLEXingGetAddrInfoFn)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
static FLEXingGetAddrInfoFn gOrigGetAddrInfo = NULL;

static BOOL FLEXingRuntimeHostShouldBlock(const char *cHost) {
    if (!cHost || cHost[0] == '\0') return NO;
    @autoreleasepool {
        NSString *host = [NSString stringWithUTF8String:cHost];
        if (host.length == 0) return NO;
        // 探测：记录本进程真实发生的 DNS 解析（不改变解析行为）。
        [FLEXingNetworkProbe recordHost:host source:@"DNS"];

        NSString *bundleID = nil;
        FLEXingNetworkMatcher *matcher = FLEXingRuntimeMatcherSnapshot(&bundleID);
        if (!matcher || !matcher.hasBlockRules) return NO;
        // DNS 层只做 DNS 可覆盖的规则（域名 / 后缀 / 关键词 / IP / hosts），不做 URL 正则
        FLEXingNetworkMatchResult *result =
            [matcher matchHost:host
                     URLString:nil
                    resolvedIP:nil
              includeURLRules:NO
                      bundleID:bundleID];
        return result.matched && result.action == FLEXingNetworkRuleActionBlock;
    }
}

static int FLEXingHookedGetAddrInfo(const char *nodename, const char *servname,
                                    const struct addrinfo *hints, struct addrinfo **res) {
    if (nodename && nodename[0] != '\0' && FLEXingRuntimeHostShouldBlock(nodename)) {
        if (res) *res = NULL;
        return EAI_NONAME;
    }
    if (!gOrigGetAddrInfo) return EAI_FAIL;
    return gOrigGetAddrInfo(nodename, servname, hints, res);
}

/// 兼容老式/第三方库直接调用 gethostbyname 的解析路径。
typedef struct hostent *(*FLEXingGetHostByNameFn)(const char *);
static FLEXingGetHostByNameFn gOrigGetHostByName = NULL;

static struct hostent *FLEXingHookedGetHostByName(const char *name) {
    if (name && name[0] != '\0' && FLEXingRuntimeHostShouldBlock(name)) return NULL;
    if (!gOrigGetHostByName) return NULL;
    return gOrigGetHostByName(name);
}

static void FLEXingInstallDNSHookIfNeeded(void) {
    [FLEXingRuntimeLock() lock];
    BOOL already = gDNSHookInstalled;
    [FLEXingRuntimeLock() unlock];
    if (already) return;

    // 使用 dlsym 动态查找 MSHookFunction：即使某些越狱环境缺少该符号也不会导致 dylib 加载失败。
    typedef void (*FLEXingMSHookFunctionFn)(void *, void *, void **);
    void *msHook = dlsym(RTLD_DEFAULT, "MSHookFunction");
    void *symbol = dlsym(RTLD_DEFAULT, "getaddrinfo");
    if (!symbol || !msHook) {
        // 不标记已安装：符号暂时不可用时后续 reload 还会重试，不能一次失败就永久放弃 DNS 层。
        FLEXingTraceLaunch(@"netfilter.dns.hook", @"skipped (symbol missing)");
        return;
    }
    [FLEXingRuntimeLock() lock];
    gDNSHookInstalled = YES;
    [FLEXingRuntimeLock() unlock];
    ((FLEXingMSHookFunctionFn)msHook)(symbol, (void *)FLEXingHookedGetAddrInfo, (void **)&gOrigGetAddrInfo);
    void *gethostbynameSymbol = dlsym(RTLD_DEFAULT, "gethostbyname");
    if (gethostbynameSymbol) {
        ((FLEXingMSHookFunctionFn)msHook)(gethostbynameSymbol, (void *)FLEXingHookedGetHostByName,
                                          (void **)&gOrigGetHostByName);
    }
    FLEXingTraceLaunch(@"netfilter.dns.hook",
        [NSString stringWithFormat:@"%@ gethostbyname=%@",
            gOrigGetAddrInfo ? @"installed" : @"failed",
            gethostbynameSymbol ? (gOrigGetHostByName ? @"installed" : @"failed") : @"missing"]);
}

#pragma mark - Darwin 通知

static void FLEXingNetworkFilterDarwinCallback(CFNotificationCenterRef center,
                                               void *observer,
                                               CFStringRef name,
                                               const void *object,
                                               CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [FLEXingNetworkFilterRuntime reload];
    });
}

static void FLEXingInstallDarwinObserverIfNeeded(void) {
    [FLEXingRuntimeLock() lock];
    BOOL already = gDarwinObserverInstalled;
    gDarwinObserverInstalled = YES;
    [FLEXingRuntimeLock() unlock];
    if (already) return;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)([FLEXingNetworkFilterRuntime class]),
                                    FLEXingNetworkFilterDarwinCallback,
                                    (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}

#pragma mark - Runtime

@implementation FLEXingNetworkFilterRuntime

+ (void)startForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    if (FLEXingProcessIsServiceOrExtension()) return;
    BOOL shouldReload = NO;
    [FLEXingRuntimeLock() lock];
    if (!gStarted || ![gBundleID isEqualToString:bundleID] || gCurrentMatcher == nil) {
        gStarted = YES;
        gBundleID = [bundleID copy];
        shouldReload = YES;
    }
    [FLEXingRuntimeLock() unlock];
    if (!shouldReload) return;

    FLEXingInstallDarwinObserverIfNeeded();
    FLEXingInstallDNSHookIfNeeded();
    FLEXingInstallProtocolClassesHookIfNeeded();
    [FLEXingNetworkProbe beginStartupCapture];
    [self reload];
}

+ (void)reload {
    NSString *bundleID = nil;
    [FLEXingRuntimeLock() lock];
    bundleID = gBundleID;
    BOOL started = gStarted;
    [FLEXingRuntimeLock() unlock];
    if (!started || bundleID.length == 0) return;

    // 幂等补装：首次启动时符号可能尚未就绪（如 MSHookFunction 晚于本进程加载），
    // 每次 reload 都补一次，避免 DNS 层 / NSURLSession 拦截永久缺席。
    FLEXingInstallDNSHookIfNeeded();
    FLEXingInstallProtocolClassesHookIfNeeded();

    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSArray<FLEXingNetworkRule *> *effective = [store effectiveRulesForBundle:bundleID] ?: @[];
    FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:effective];

    [FLEXingRuntimeLock() lock];
    gCurrentMatcher = matcher;
    [FLEXingRuntimeLock() unlock];

    // 即使没有拦截规则也保持注册：canInitWithRequest 只记录探测并返回 NO，
    // 不接管请求；有拦截规则时再返回 YES，startLoading 以连接失败结束（绝不合成 204）。
    FLEXingUpdateProtocolRegistration(YES);

    NSString *json = FLEXingNetworkContentBlockerJSON(effective);
    [FLEXingNetworkAdBlocker setNetworkContentBlockerJSON:json];

    FLEXingTraceLaunch(@"netfilter.reload",
        [NSString stringWithFormat:@"bundle=%@ rules=%lu block=%@",
            bundleID, (unsigned long)effective.count,
            matcher.hasBlockRules ? @"YES" : @"NO"]);
    // 网络规则存储状态摘要：记录本地规则（如用户自加的 taobao.com）的 enabled / 作用域 / 当前 App 覆盖、
    // 共享与容器镜像快照时间、镜像导入水位，便于排查「重启后某条规则变回关闭」时定位是哪份快照 / 覆盖导致的。
    FLEXingTraceLaunch(@"netrules.store", [store diagnosticsTraceSummaryForBundle:bundleID]);
}

+ (void)stop {
    [FLEXingRuntimeLock() lock];
    gCurrentMatcher = nil;
    gStarted = NO;
    [FLEXingRuntimeLock() unlock];
    FLEXingUpdateProtocolRegistration(NO);
    [FLEXingNetworkAdBlocker setNetworkContentBlockerJSON:nil];
    FLEXingTraceLaunch(@"netfilter.stop", @"ok");
}

+ (BOOL)shouldBlockURL:(NSURL *)url {
    if (![url isKindOfClass:NSURL.class]) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"] &&
        ![scheme isEqualToString:@"ws"] && ![scheme isEqualToString:@"wss"]) return NO;
    if (url.host.length == 0) return NO;
    NSString *bundleID = nil;
    FLEXingNetworkMatcher *matcher = FLEXingRuntimeMatcherSnapshot(&bundleID);
    if (!matcher) return NO;
    // WKWebView 主框架导航也纳入探测（子资源在 WebContent 进程里，本进程看不到）。
    [FLEXingNetworkProbe recordURL:url source:@"WebView"];
    if (!matcher.hasBlockRules) return NO;
    FLEXingNetworkMatchResult *result =
        [matcher matchHost:url.host
                 URLString:url.absoluteString
                resolvedIP:nil
          includeURLRules:YES
                  bundleID:bundleID];
    return result.matched && result.action == FLEXingNetworkRuleActionBlock;
}

+ (FLEXingNetworkMatcher *)currentMatcher {
    return FLEXingRuntimeMatcherSnapshot(NULL);
}

+ (NSString *)diagnosticsSummary {
    NSString *bundleID = nil;
    FLEXingNetworkMatcher *matcher = FLEXingRuntimeMatcherSnapshot(&bundleID);
    [FLEXingRuntimeLock() lock];
    BOOL started = gStarted;
    BOOL dnsHook = gDNSHookInstalled && gOrigGetAddrInfo != NULL;
    BOOL ghbnHook = gDNSHookInstalled && gOrigGetHostByName != NULL;
    BOOL protocolRegistered = gProtocolRegistered;
    BOOL protocolClassesHooked = gProtocolClassesHookActive;
    [FLEXingRuntimeLock() unlock];

    if (!started || matcher == nil) {
        return @"拦截引擎：未启动（当前 App 未在「应用加载」授权规则，或规则尚未加载）";
    }
    NSString *authorized = FLEXingIsBundleAdmittedForPatches(bundleID) ? @"已授权" : @"未授权";
    BOOL webViewReady = [FLEXingNetworkAdBlocker isNetworkRuleListReady];
    NSString *dnsText = dnsHook ? (ghbnHook ? @"已安装" : @"已安装（gethostbyname 未挂钩）") : @"未安装";
    NSString *sessionText = protocolClassesHooked ? @"已注入所有会话" : (protocolRegistered ? @"已注册" : @"未注册");
    return [NSString stringWithFormat:
        @"拦截引擎：运行中（%@）· 生效规则 %lu 条%@\n"
        @"DNS 钩子：%@ · NSURLSession：%@ · WebView 规则：%@",
        authorized, (unsigned long)matcher.ruleCount,
        matcher.hasBlockRules ? @"（含拦截规则）" : @"（无拦截规则）",
        dnsText, sessionText, webViewReady ? @"已编译" : @"未编译"];
}

@end
