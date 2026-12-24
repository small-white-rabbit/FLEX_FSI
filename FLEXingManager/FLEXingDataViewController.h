//
//  FLEXingDataViewController.h
//  FLEXingManager
//
//  底部「导入导出」Tab 的根页面：集中负责规则导入、合并与导出。
//  顶部独立「订阅管理」入口，下方用「方法规则 / 网络规则」分页展示对应操作。
//

#import <UIKit/UIKit.h>

@interface FLEXingDataViewController : UITableViewController

/// flexing:// 路由：network / subscriptions / packs / test，在本页导航栈内推入对应功能页。
/// 功能入口统一收口在「导入导出」页，复用既有页面，不另造新页面。
- (void)handleRoute:(nullable NSString *)route;

@end
