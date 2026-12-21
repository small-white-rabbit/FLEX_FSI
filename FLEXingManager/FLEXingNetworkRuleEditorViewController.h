//
//  FLEXingNetworkRuleEditorViewController.h
//  FLEXingManager
//
//  本地网络规则编辑 / 订阅规则只读查看。
//

#import <UIKit/UIKit.h>
#import "../Shared/FLEXingNetworkRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingNetworkRuleEditorViewController : UITableViewController

/// rule 为 nil 时新建本地规则。
- (instancetype)initWithRule:(nullable FLEXingNetworkRule *)rule;
/// readOnly=YES 时仅查看（订阅规则），不显示保存 / 删除。
- (instancetype)initWithRule:(FLEXingNetworkRule *)rule readOnly:(BOOL)readOnly;

@property (nonatomic, copy, nullable) void (^onSaved)(void);
@property (nonatomic, copy, nullable) void (^onDeleted)(void);

@end

NS_ASSUME_NONNULL_END
