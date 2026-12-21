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
#import "Shared/FLEXingProcessIdentity.h"
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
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
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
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
    // 返回 204 空响应而不是连接错误：避免 URLSession 层重试 / 弹网络错误。
    NSHTTPURLResponse *response =
        [[NSHTTPURLResponse alloc] initWithURL:request.URL
                                    statusCode:204
                                   HTTPVersion:@"HTTP/1.1"
                                  headerFields:@{@"Content-Length": @"0"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {
}

@end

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

static void FLEXingInstallDNSHookIfNeeded(void) {
    [FLEXingRuntimeLock() lock];
    BOOL already = gDNSHookInstalled;
    gDNSHookInstalled = YES;
    [FLEXingRuntimeLock() unlock];
    if (already) return;

    // 使用 dlsym 动态查找 MSHookFunction：即使某些越狱环境缺少该符号也不会导致 dylib 加载失败。
    typedef void (*FLEXingMSHookFunctionFn)(void *, void *, void **);
    void *symbol = dlsym(RTLD_DEFAULT, "getaddrinfo");
    void *msHook = dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!symbol || !msHook) {
        FLEXingTraceLaunch(@"netfilter.dns.hook", @"skipped (symbol missing)");
        return;
    }
    ((FLEXingMSHookFunctionFn)msHook)(symbol, (void *)FLEXingHookedGetAddrInfo, (void **)&gOrigGetAddrInfo);
    FLEXingTraceLaunch(@"netfilter.dns.hook", gOrigGetAddrInfo ? @"installed" : @"failed");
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
    [self reload];
}

+ (void)reload {
    NSString *bundleID = nil;
    [FLEXingRuntimeLock() lock];
    bundleID = gBundleID;
    BOOL started = gStarted;
    [FLEXingRuntimeLock() unlock];
    if (!started || bundleID.length == 0) return;

    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSArray<FLEXingNetworkRule *> *effective = [store effectiveRulesForBundle:bundleID] ?: @[];
    FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:effective];

    [FLEXingRuntimeLock() lock];
    gCurrentMatcher = matcher;
    [FLEXingRuntimeLock() unlock];

    // 即使没有拦截规则也保持注册：canInitWithRequest 只记录探测并返回 NO，
    // 不接管请求；有拦截规则时再返回 YES 合成 204。
    FLEXingUpdateProtocolRegistration(YES);

    NSString *json = FLEXingNetworkContentBlockerJSON(effective);
    [FLEXingNetworkAdBlocker setNetworkContentBlockerJSON:json];

    FLEXingTraceLaunch(@"netfilter.reload",
        [NSString stringWithFormat:@"bundle=%@ rules=%lu block=%@",
            bundleID, (unsigned long)effective.count,
            matcher.hasBlockRules ? @"YES" : @"NO"]);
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
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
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

@end
