//
//  FLEXingNetworkRuleListViewController.h
//  FLEXingManager
//
//  独立网络规则列表：本地规则 + 各订阅规则分组展示，支持启停、编辑、删除与匹配测试。
//  统一由「导入导出」页（网络规则管理）或订阅详情 push 进入；不再作为测试台浮层嵌入。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkRuleListViewController : UITableViewController

/// subscriptionID 非空时只展示该订阅的规则（只读查看 + 逐条启停）。
- (instancetype)initWithSubscriptionFilterID:(nullable NSString *)subscriptionID;

@property (nonatomic, copy, readonly, nullable) NSString *subscriptionFilterID;

- (void)reloadFromStore;
- (void)presentAddRule;
- (void)presentMatchTest;

@end

NS_ASSUME_NONNULL_END
