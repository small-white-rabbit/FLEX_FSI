//
//  FLEXingImportPreviewViewController.h
//  FLEXingManager
//
//  导入预览：先逐条确认再写入，避免剪贴板/文件导入直接覆盖现有规则。
//

#import <UIKit/UIKit.h>
#import "../Patches/FLEXingRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingImportPreviewViewController : UITableViewController

- (instancetype)initWithRules:(NSArray<FLEXingRule *> *)rules
                   sourceName:(NSString *)sourceName
                 skippedCount:(NSUInteger)skippedCount;

/// 模态呈现（外部文件打开）时设置：左上角显示「取消」，导入/取消完成后由调用方用它收起模态窗口。
/// push 呈现时保持 nil，沿用 navigationController popViewControllerAnimated:。
@property (nonatomic, copy, nullable) void (^onDismiss)(void);

@end

NS_ASSUME_NONNULL_END
