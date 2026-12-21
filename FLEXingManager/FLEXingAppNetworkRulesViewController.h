//
//  FLEXingAppNetworkRulesViewController.h
//  FLEXingManager
//
//  测试台「网络规则」子页：展示当前选中 App 生效的网络规则（本地 + 已启用订阅，
//  含全局规则与该 App 专属规则），每条可独立开关。全局规则在这里关掉只影响当前 App。
//  作为子控制器嵌在测试台滚轮下方，不单独 push。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppNetworkRulesViewController : UITableViewController

/// 当前选中的 App；切换滚轮时由测试台更新后调用 reloadFromStore。
@property (nonatomic, copy, nullable) NSString *bundleID;
@property (nonatomic, copy, nullable) NSString *appName;
/// 规则数量 / 启用数量变化时回调（测试台刷新概况行）。
@property (nonatomic, copy, nullable) void (^onCountsChanged)(void);

- (void)reloadFromStore;

@end

NS_ASSUME_NONNULL_END
