#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingStartupProbe : NSObject
+ (instancetype)sharedProbe;
/// 在 Tweak %ctor 的进程身份判定之后、FLEX/规则准入之前调用。
/// 返回 YES 表示本进程已被授权采集并应安装轻量事件钩子。
- (BOOL)startIfConfigured;
- (BOOL)isActive;
- (BOOL)isDeepCaptureEnabled;
- (void)recordEvent:(NSString *)category type:(NSString *)type object:(nullable id)object payload:(nullable NSDictionary *)payload;
- (void)recordView:(UIView *)view;
- (void)recordViewController:(UIViewController *)viewController;
- (void)recordViewControllerDidDisappear:(UIViewController *)viewController;
- (void)recordLabel:(UILabel *)label text:(nullable NSString *)text;
- (void)stopWithReason:(NSString *)reason;
@end

FOUNDATION_EXPORT BOOL FLEXingStartupProbeStartIfConfigured(void);
FOUNDATION_EXPORT BOOL FLEXingStartupProbeIsActive(void);
FOUNDATION_EXPORT BOOL FLEXingStartupProbeDeepCaptureEnabled(void);
FOUNDATION_EXPORT void FLEXingStartupProbeRecordView(UIView *view);
FOUNDATION_EXPORT void FLEXingStartupProbeRecordViewController(UIViewController *viewController);
FOUNDATION_EXPORT void FLEXingStartupProbeRecordViewControllerDidDisappear(UIViewController *viewController);
FOUNDATION_EXPORT void FLEXingStartupProbeRecordLabel(UILabel *label, NSString * _Nullable text);

NS_ASSUME_NONNULL_END
