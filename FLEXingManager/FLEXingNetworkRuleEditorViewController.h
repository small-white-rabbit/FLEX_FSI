//
//  FLEXingNetworkRuleEditorViewController.h
//  FLEXingManager
//
//  本地网络规则编辑 / 订阅规则只读查看（可删除）。
//

#import <UIKit/UIKit.h>
#import "../Shared/FLEXingNetworkRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkRuleEditorViewController : UITableViewController

/// rule 为 nil 时新建本地规则。
- (instancetype)initWithRule:(nullable FLEXingNetworkRule *)rule;
/// 新建本地规则，并预填 App 作用域（测试台网络规则页右上角 + 使用）。
- (instancetype)initWithDefaultAppScope:(nullable NSString *)appScope;
/// readOnly=YES 时仅查看不可编辑（订阅规则），仍可删除。
- (instancetype)initWithRule:(FLEXingNetworkRule *)rule readOnly:(BOOL)readOnly;

@property (nonatomic, copy, nullable) void (^onSaved)(void);
@property (nonatomic, copy, nullable) void (^onDeleted)(void);

@end

NS_ASSUME_NONNULL_END
