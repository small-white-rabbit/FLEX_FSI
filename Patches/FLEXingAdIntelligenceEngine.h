//
//  FLEXingAdIntelligenceEngine.h
//  FlexPatch — 扩展包驱动的广告关键元素 / 关键方法多证据推理引擎
//
//  定位（与“预置规则包”严格区分）：
//    扩展包里的 intelligence / knowledge 只是「先验情报」——告诉我们哪些类、哪些方法、
//    哪些参数类型特征可能是广告关键元素 / 关键方法。本引擎在目标 App 运行时结合真实类表、
//    方法签名编码（如 @"XXAdModel" 参数类名）、类画像上下文和本 App 已验证线索做交叉推理，
//    输出「带确定性置信度、可直接生成 L1 规则的候选建议」。
//
//  安全边界：
//    · 只读推理，不自动安装任何规则、不修改任何宿主对象状态、不向宿主自定义类发送消息；
//    · 只使用 class_copyMethodList / class_getSuperclass / class_getImageName 等不触发 +initialize 的 C API；
//    · 严格排除 VIP/会员/支付/账号/埋点与生命周期/布局方法；每条候选必须通过 validationError 与 ABI 预检。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingMethodAnalyzer.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAdIntelligenceEngine : NSObject

/// 当前 App 是否有生效的扩展包推理模型（intelligence）。
+ (BOOL)isActiveForBundle:(nullable NSString *)bundleID;

/// 模型摘要：@{ active, priorCount, patternCount, hintClassCount, hintMethodCount, sourceTitles }。
+ (NSDictionary<NSString *, id> *)modelSummaryForBundle:(nullable NSString *)bundleID;

/// ADS 全局关键方法推理：覆盖本 App 精确线索（运行时核验 selector 仍存在）+ 广告画像/SDK/高信号类名类
/// 上的方法模式推理。按确定性降序返回 FLEXingAdControlSuggestion 数组（已设 inferenceConfidence / packEvidence）。
+ (NSArray<FLEXingAdControlSuggestion *> *)inferGlobalControlPointsForBundle:(nullable NSString *)bundleID
                                                                      limit:(NSUInteger)limit;

/// 类级关键元素评估：结合精确类画像、广告类型线索与类内方法指纹交叉验证。
/// 返回 @{ score(0~100), adType(FLEXingAdType...), hasProfile, hasDirectProfile, confirmedMethods, evidence(NSArray<NSString *> *) }。
+ (NSDictionary<NSString *, id> *)assessKeyElementForClassName:(nullable NSString *)className
                                                      bundleID:(nullable NSString *)bundleID;

/// 智能识别中心：对选中元素的关联对象图（视图自身/祖先/宿主Cell/列表dataSource/页面VC/model/ivar）
/// 做「不受类名广告词限制」的关键方法推理，产出高确定性候选并与已有候选融合重排。
+ (NSArray<FLEXingMethodCandidate *> *)enhanceMethodCandidates:(nullable NSArray<FLEXingMethodCandidate *> *)existing
                                                       forView:(nullable UIView *)view
                                                      bundleID:(nullable NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
