//
//  FLEXingMotionAdShield.h
//  FlexPatch — 摇一摇 / 传感器互动广告识别与可选屏蔽
//
//  场景：启动开屏 / 信息流广告自带「摇一摇 / 旋转 / 扭一扭」互动，靠加速度计、陀螺仪、
//  设备运动（CoreMotion）或系统摇动手势触发跳转外部 App / App Store。广告本身可能已被
//  隐藏或跳过，但传感器监听仍在后台跑，手机一晃就跳走。
//
//  两层能力：
//    1) 识别（只读）：按「广告语境 + 运动/传感器语义」挑出 App 内的摇一摇广告类
//       （CSJShakeTriggerManager / GDTShakeManager / BeiZiShakeManager / UBiXMotionMonitor …），
//       以及它们的传感器启动 / 触发入口，供 ADS 清单与 AI 分析包展示。
//    2) 可选屏蔽（按 App 开关，默认关闭）：开启后在本 App 进程内吞掉 CoreMotion 的
//       加速度计 / 陀螺仪 / 设备运动启动调用，并屏蔽系统摇动手势（motionEnded: MotionShake）。
//       不写常驻规则、不拦广告展示本身；因为会影响依赖传感器的正常功能，必须用户显式开启。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingMotionAdShield : NSObject

+ (instancetype)sharedShield;

/// 类名是否像「摇一摇 / 陀螺仪 / 加速度计 / 旋转互动」广告类（广告语境 + 运动语义词）。
+ (BOOL)classNameLooksLikeMotionAd:(nullable NSString *)className;

/// 当前 App 自身镜像里已加载的摇一摇 / 传感器广告类（类名升序）。
+ (NSArray<NSString *> *)detectedMotionAdClassNames;

/// 只读分析报告（供 AI 分析包 / 诊断导出）：
///   detected / classes[]（className / signals / triggers[]）/ shieldEnabled / recommendation。
+ (NSDictionary<NSString *, id> *)analysisReport;

/// 可选屏蔽（幂等）。内部检查「去广告总开关」与本 App 的「摇一摇屏蔽」开关；
/// 任一关闭都会停掉并还原钩子。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部钩子（关闭开关 / 撤销授权 / 热重载时调用）。
- (void)stop;

/// 诊断快照：enabled / bundle / hooks / detectedClassCount。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
