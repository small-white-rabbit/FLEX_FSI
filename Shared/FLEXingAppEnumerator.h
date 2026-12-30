//
//  FLEXingAppEnumerator.h
//  FlexPatch
//
//  独立 App（FLEXingManager）使用的应用枚举工具。
//  原位于设置页 bundle，App 内合并设置项后迁移到 Shared。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppInfo : NSObject
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, assign, getter=isSystemApplication) BOOL systemApplication;
/// 可执行文件名，用于匹配进程列表中的运行状态（LSApplicationWorkspace 来源可能为空）。
@property (nonatomic, copy, nullable) NSString *executableName;
/// .app 目录路径，用于读取应用图标（LSApplicationWorkspace 来源可能为空）。
@property (nonatomic, copy, nullable) NSString *bundlePath;
/// True for entries that only exist because they were hand-typed in "添加应用"
/// (or are already saved but no longer installed). These can be swipe-deleted.
@property (nonatomic, assign) BOOL userAdded;
@end

/// 列出设备上已安装的应用 bundle。
///
/// 主路径是扫描标准 bundle 目录（不需要额外权限），
/// LSApplicationWorkspace 作为补充，用于扫描不到的 bundle。
@interface FLEXingAppEnumerator : NSObject
+ (NSArray<FLEXingAppInfo *> *)installedApplications;
/// 单个 bundle 的 .app 路径快速查询：优先命中应用枚举缓存，其次 LSApplicationProxy。
/// 首页图标加载在应用枚举完成前用它拿到真实 bundlePath，避免走很慢的私有图标接口兜底。
+ (nullable NSString *)bundlePathForBundleIdentifier:(NSString *)bundleIdentifier;

#pragma mark - 系统应用注入过滤器（FLEXing.plist）

/// 注入过滤器在设备上的安装路径（已按 jbroot 解析）。
+ (nullable NSString *)injectionFilterPath;
/// 当前注入过滤器里是否已经列出某个 bundle id。
+ (BOOL)injectionFilterContainsBundleIdentifier:(NSString *)bundleIdentifier;
/// 把设备上实际枚举到的系统应用 bundle id 合并写进注入过滤器（FLEXing.plist）。
/// 仓库里的静态列表可能漏掉某些机型 / 系统版本的内置应用，写全后注入器下次启动
/// 系统应用时才能命中 Filter。保留文件里已有的条目，不删用户/构建期加过的 id。
/// 返回 YES 表示文件已是最新或写入成功。
+ (BOOL)syncSystemAppInjectionFilter;
@end

NS_ASSUME_NONNULL_END
