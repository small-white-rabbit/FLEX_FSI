#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingStartupExplorerController : UIViewController
/// 从测试台带入的当前选中 App；非空时优先作为默认探索目标。
@property (nonatomic, copy, nullable) NSString *initialBundleID;
@end

NS_ASSUME_NONNULL_END
