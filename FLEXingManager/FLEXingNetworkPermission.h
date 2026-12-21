//
//  FLEXingNetworkPermission.h
//  FLEXingManager
//
//  独立 App 的蜂窝数据 / WLAN 网络权限（越狱 App 专用补全）。
//
//  背景：FLEXingManager.app 用 ldid 签名、由 dpkg 装进 /Applications，不走 App Store
//  的安装流程，系统可能不会为它建立 CommCenter 的 per-app 蜂窝数据策略记录。表现：
//    1. 系统「设置 → 蜂窝网络 / WLAN → 使用 WLAN 与蜂窝网络的 App」里找不到 FLEXing，
//       用户无处开启或关闭它的网络权限；
//    2. 蜂窝网络下订阅更新直接失败，报 “A data connection is not currently allowed.”
//       （NSURLErrorNotConnectedToInternet）。
//
//  本模块组合三条链路把权限补齐：
//    · 公共 API CTCellularData：监听系统授权状态（Unknown / Restricted / NotRestricted），
//      并在首次创建时触发系统的蜂窝数据授权流程；
//    · 私有 FTNetworkSupport -dataActiveAndReachable：在权限未确定时主动弹出
//      「允许 FLEXing 使用数据？」授权框；
//    · 私有 _CTServerConnectionSetCellularUsagePolicy（以 com.apple.Preferences 身份
//      创建连接）：让 CommCenter 为 FLEXing 建立 / 刷新「允许使用数据」的策略记录，
//      这样 App 才会出现在系统设置的两个列表里，并且蜂窝数据请求不再被拒绝。
//

#import <Foundation/Foundation.h>
#import <CoreTelephony/CTCellularData.h>

NS_ASSUME_NONNULL_BEGIN

/// 蜂窝数据权限状态发生变化（主线程广播，object = FLEXingNetworkPermission 单例）。
FOUNDATION_EXPORT NSString * const FLEXingNetworkPermissionDidChangeNotification;

@interface FLEXingNetworkPermission : NSObject

+ (instancetype)sharedPermission;

/// 开始监听系统蜂窝数据权限状态（启动时调用一次即可，重复调用安全）。
- (void)startMonitoring;

/// 当前蜂窝数据权限状态。
@property (nonatomic, readonly) CTCellularDataRestrictedState restrictedState;

/// 简短状态文案：已允许 / 受限（仅 WLAN 或已关闭）/ 尚未授权。
- (NSString *)statusText;

/// 详细说明，给设置页副标题用。
- (NSString *)detailText;

/// 是否被限制（蜂窝数据已关闭，或只允许 WLAN）。
- (BOOL)isRestricted;

/// 让 CommCenter 为 FLEXing 建立 / 刷新数据允许策略记录（幂等，可重复调用）。
+ (void)registerAppForCellularUsagePolicy;

/// 主动触发系统「允许 FLEXing 使用数据？」授权弹窗（权限已确定时不会弹）。
+ (void)requestSystemAuthorizationPrompt;

/// 组合操作：建立策略记录 + 触发授权询问 + 刷新 CTCellularData 状态。
+ (void)refreshNetworkPermission;

/// 跳到系统「蜂窝网络」/「WLAN」设置页（打不开时回退到本 App 的系统设置页）。
+ (void)openCellularSettings;
+ (void)openWiFiSettings;

/// 把网络错误翻译成结合当前权限状态的可操作中文提示。
+ (NSString *)actionableMessageForNetworkError:(nullable NSError *)error;

@end

NS_ASSUME_NONNULL_END
