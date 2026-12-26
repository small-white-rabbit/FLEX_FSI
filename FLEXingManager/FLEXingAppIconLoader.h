//
//  FLEXingAppIconLoader.h
//  FLEXingManager
//
//  统一的应用图标读取：首页与「测试台」的 App 滚轮共用一套实现，
//  避免两个页面各自维护一遍私有接口调用。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppIconLoader : NSObject

/// 返回 side×side 的圆角应用图标；确实取不到时返回 nil，由调用方使用占位图。
/// 依次尝试：.app 目录 PNG → Assets.car → LSApplicationProxy 图标数据
///          → UIKit 私有接口 → SpringBoardServices。
+ (nullable UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier
                                  bundlePath:(nullable NSString *)bundlePath
                                        side:(CGFloat)side;

/// 只读共享内存缓存，不访问磁盘或系统图标服务，适合 cellForRow 的即时显示。
+ (nullable UIImage *)cachedIconForBundleIdentifier:(NSString *)bundleIdentifier side:(CGFloat)side;

/// 主线程：把磁盘已持久化的 PNG 预载并渲染到共享内存缓存。
/// 用于页面首次渲染前一次性预热，已有缓存的 App 首帧即显示真实图标，不再先显示首字占位图。
+ (void)preloadDiskCachedIconsForBundleIdentifiers:(NSArray<NSString *> *)bundleIdentifiers
                                              side:(CGFloat)side;

/// 异步：共享内存 → 持久 PNG → 系统图标读取；同 App 合并请求，completion 总在主线程。
+ (void)requestIconForBundleIdentifier:(NSString *)bundleIdentifier
                          bundlePath:(nullable NSString *)bundlePath
                                side:(CGFloat)side
                          completion:(void (^ _Nullable)(UIImage * _Nullable icon))completion;

/// 开始监听规则变化，启动预热「有规则 ∪ 已选择加载」的应用。
+ (void)startManagingSelectedApplicationIcons;
/// 配置保存后 / 回前台重新对齐：仍有规则时即使关总开关也保留，完全取消才删除。
+ (void)synchronizeSelectedApplicationIcons;

/// 图标取不到时的中性灰底首字占位图（永远返回非 nil）。
+ (UIImage *)placeholderIconForDisplayName:(nullable NSString *)displayName
                                      side:(CGFloat)side;

@end

NS_ASSUME_NONNULL_END
