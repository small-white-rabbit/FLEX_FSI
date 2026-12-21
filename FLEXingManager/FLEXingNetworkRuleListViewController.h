//
//  FLEXingNetworkRuleListViewController.h
//  FLEXingManager
//
//  独立网络规则列表：本地规则 + 各订阅规则分组展示，支持启停、编辑、删除与匹配测试。
//  可作为测试台「网络规则」模式的嵌入子页，也可从订阅详情单独 push。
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
