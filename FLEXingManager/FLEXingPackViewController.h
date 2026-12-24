//
//  FLEXingPackViewController.h
//  FLEXingManager — 智能扩展包管理页（导入导出页顶部入口，路由 flexing://packs）
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingPackViewController : UITableViewController

- (instancetype)init;

/// 导入预览（解析 → 展示规则/画像统计 → 取消 / 仅安装 / 安装并启用）。
/// 供扩展包页内部导入与「导入导出」普通规则页选到 .fxpack 时共同复用。
+ (void)presentImportPreviewForData:(NSData *)data
                         sourceName:(NSString *)sourceName
                               host:(nullable UIViewController *)host
                         onInstalled:(nullable void (^)(NSString *packID))onInstalled;

@end

NS_ASSUME_NONNULL_END
