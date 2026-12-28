//
//  FLEXingNetworkProbe.h
//  FlexPatch — FLEX 侧网络规则探测与添加
//
//  注入到目标 App 后，网络规则引擎（FLEXingNetworkFilterRuntime）在 DNS 层与 URL 加载层
//  把本进程真实发生的域名解析 / HTTP(S) 请求记录到内存环形表里（不写盘、不上传）。
//  本文件提供：
//    · FLEXingNetworkProbe        线程安全的探测记录器（供 runtime 钩子调用）
//    · FLEXingNetworkProbeViewController  FLEX 全局菜单「FlexPatch — 网络规则」页面：
//        展示探测到的域名 / URL 与当前命中状态，一键添加拦截 / 允许规则（写入共享网络规则
//        存储并立即生效），同时通过 Darwin 通知 / flexing:// 路由与管理端 FLEXing 打通。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkProbeEntry : NSObject
/// 规范化后的主机名（小写、无端口 / 路径）。
@property (nonatomic, copy) NSString *host;
/// 观测次数（DNS 解析 + URL 请求各计一次）。
@property (nonatomic, assign) NSUInteger count;
@property (nonatomic, assign) NSUInteger realtimeCount;
@property (nonatomic, assign) NSTimeInterval firstSeenAt;
@property (nonatomic, assign) NSTimeInterval lastSeenAt;
/// 是否出现过 DNS 解析 / URL 请求。
@property (nonatomic, assign) BOOL sawDNS;
@property (nonatomic, assign) BOOL sawURL;
@property (nonatomic, assign) BOOL sawStartup;
@property (nonatomic, assign) NSUInteger startupCount;
@property (nonatomic, assign) NSTimeInterval startupFirstSeenAt;
@property (nonatomic, assign) NSTimeInterval startupLastSeenAt;
@property (nonatomic, copy) NSString *startupLastSource;
/// 最近观测到的 URL 样本（最多 3 条，最新在前）。
@property (nonatomic, copy) NSArray<NSString *> *sampleURLs;
/// 最近一次观测来源（"DNS" / "URL"）。
@property (nonatomic, copy) NSString *lastSource;
@end

@interface FLEXingNetworkProbe : NSObject

/// 实时探测只在网络监控 / 网络规则页可见时记录；另有一次短时、内存限定的授权启动摘要窗口。
+ (void)beginObserving;
+ (void)endObserving;
+ (BOOL)isObserving;
/// 记录发生变化的版本号（每次新增记录 / 计数变化 / 清空都会自增），供 UI 定时刷新判断是否需要拷贝快照。
+ (uint64_t)activityVersion;

/// 记录一次 DNS 解析（由 getaddrinfo 钩子调用，任意线程安全；未观测时直接返回）。
+ (void)recordHost:(nullable NSString *)host source:(nullable NSString *)source;
/// 记录一次 HTTP(S) 请求（由 NSURLProtocol 钩子调用，任意线程安全；未观测时直接返回）。
+ (void)recordURL:(nullable NSURL *)url source:(nullable NSString *)source;
/// 授权注入后的短时启动快照：只记主机、次数、时间、来源，不保存 URL/payload，不写盘。
+ (void)beginStartupCapture;
+ (BOOL)startupCaptureActive;
/// 当前记录快照，按最近观测时间倒序。
+ (NSArray<FLEXingNetworkProbeEntry *> *)entries;
+ (NSUInteger)entryCount;
+ (void)clear;

@end

/// FLEX 全局菜单入口页（注入侧）。规则写入共享存储；写不进共享目录时退写本 App 容器镜像，
/// 由管理端 FLEXing 导入合并（与管理端双向同步）。
@interface FLEXingNetworkProbeViewController : UITableViewController
- (instancetype)initForCurrentBundle;
@end

NS_ASSUME_NONNULL_END
