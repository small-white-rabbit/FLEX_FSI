//
//  FLEXingNetworkFilterRuntime.h
//  FlexPatch — 网络规则执行引擎（注入侧）
//
//  只服务已授权 + 非安全模式的 App 进程：
//    · DNS 层：hook getaddrinfo，命中拦截规则返回 EAI_NONAME（覆盖 App 所有 DNS 解析路径）
//    · URL Loading 层：NSURLProtocol，拦截 NSURLSession / NSURLConnection 的 HTTP(S) 请求
//    · WebView 层：向 WKWebView 注入 WKContentRuleList（子资源拦截）+ 主框架导航取消
//  规则来源为独立的网络规则存储（本地规则 + 已启用订阅）。
//

#import <Foundation/Foundation.h>

@class FLEXingNetworkMatcher;

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkFilterRuntime : NSObject

/// 由 installer 在准入 + 安全模式门禁之后调用；内部幂等，会立即加载规则并挂 Darwin 监听。
+ (void)startForBundle:(NSString *)bundleID;
/// 重新加载规则并刷新匹配器 / 协议注册 / WebView 规则列表。
+ (void)reload;
/// 撤销授权 / 安全模式 / 全部卸载时调用：停止拦截（DNS 钩子保留但空转）。
+ (void)stop;

/// WKWebView 主框架导航判定：命中拦截规则返回 YES。
+ (BOOL)shouldBlockURL:(nullable NSURL *)url;

/// 当前生效匹配器快照（调试/测试用，可为 nil）。
+ (nullable FLEXingNetworkMatcher *)currentMatcher;

/// 诊断摘要（供 FLEX 面板「网络监控 / 网络规则」页显示）：引擎是否运行、授权状态、
/// 生效规则数、DNS 钩子 / NSURLSession 拦截 / WebView 内容规则是否就绪。
+ (NSString *)diagnosticsSummary;

@end

NS_ASSUME_NONNULL_END
