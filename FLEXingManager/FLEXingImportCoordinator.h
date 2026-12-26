//
//  FLEXingImportCoordinator.h
//  FLEXingManager
//
//  外部导入的统一入口与单一消费者。
//  AppDelegate 只把文件 / URL 交给本类入队，不碰任何 UI；本类在 UI 就绪后逐个消费收件箱，
//  由 FLEXingImportPresenter 自动判定类型并完成导入（或进入预览）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingImportCoordinator : NSObject

+ (instancetype)sharedCoordinator;

/// 同步复制文件 URL 进共享收件箱（须在 openURL 返回前调用，避免 security scope 失效），
/// 然后主线程入队并尝试消费。位于 Documents/Inbox 的源文件复制成功后会删除。
- (void)enqueueFileURL:(NSURL *)url source:(NSString *)source;

/// 直接入队一份数据（剪贴板 / 远程下载 / 路由传入）。
- (void)enqueueData:(NSData *)data suggestedName:(NSString *)name source:(NSString *)source;

/// 处理 flexing://import?...；返回 YES 表示已识别为导入路由，其它 flexing:// 路由返回 NO。
- (BOOL)handleFlexingURL:(NSURL *)url;

/// 扫描 Documents/Inbox、Documents/Import 与共享收件箱残留，补充入队。
- (void)scanFallbackInboxes;

/// 启动时创建 Documents/Import 与共享收件箱目录。
- (void)prepareImportDirectories;

/// UI 已就绪（TabBar viewDidAppear / applicationDidBecomeActive / 首帧后任务）时调用。
- (void)noteUIReady;

@end

NS_ASSUME_NONNULL_END
