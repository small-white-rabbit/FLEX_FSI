//
//  FLEXingAppNetworkRulesViewController.h
//  FLEXingManager
//
//  测试台「网络规则」子页：展示当前选中 App 生效的网络规则（本地 + 已启用订阅，
//  含全局规则与该 App 专属规则），支持搜索（App / 域名 / IP / 类型 / 来源等）、
//  逐条开关、点行编辑、左滑删除，以及多选批量启用 / 停用 / 删除。
//  作为子控制器嵌在测试台滚轮下方，不单独 push。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppNetworkRulesViewController : UITableViewController

/// 当前选中的 App；切换滚轮时由测试台更新后调用 reloadFromStore。
@property (nonatomic, copy, nullable) NSString *bundleID;
@property (nonatomic, copy, nullable) NSString *appName;
/// 搜索关键词（由测试台搜索框转发）：多个词空格分隔，需全部命中。
@property (nonatomic, copy) NSString *searchQuery;
/// 搜索命中的应用（测试台计算后传入）：
/// @{ @"bundleID": NSString, @"name": NSString, @"ruleCount": NSNumber, @"enabledCount": NSNumber }
@property (nonatomic, copy) NSArray<NSDictionary *> *appSearchHits;
/// 规则数量 / 启用数量变化时回调（测试台刷新概况行）。
@property (nonatomic, copy, nullable) void (^onCountsChanged)(void);
/// 点选「匹配的应用」行时回调（测试台切换到该 App，保留搜索词）。
@property (nonatomic, copy, nullable) void (^onSelectApp)(NSString *bundleID);
/// 子页自己结束多选编辑（如批量操作完成）时回调，测试台恢复右上角按钮。
@property (nonatomic, copy, nullable) void (^onSelectionEnded)(void);
/// 子页通过两指拖动自动进入多选时回调，测试台把右上角按钮切到「完成」。
@property (nonatomic, copy, nullable) void (^onSelectionStarted)(void);

- (void)reloadFromStore;
/// 一次设置搜索词与匹配的应用，只触发一次表格刷新与计数回调（测试台每次按键调用）。
- (void)applySearchQuery:(NSString *)searchQuery appSearchHits:(NSArray<NSDictionary *> *)appSearchHits;
/// 进入 / 退出多选编辑（批量启用 / 停用 / 删除）。进入时无规则返回 NO。
- (BOOL)enterSelectionMode;
- (void)exitSelectionMode;
@property (nonatomic, readonly, getter=isSelectionEditing) BOOL selectionEditing;
/// 当前搜索过滤后的规则数 / 当前 App 全部网络规则数（测试台概况用）。
@property (nonatomic, readonly) NSUInteger matchedRuleCount;
@property (nonatomic, readonly) NSUInteger totalRuleCount;

@end

NS_ASSUME_NONNULL_END
