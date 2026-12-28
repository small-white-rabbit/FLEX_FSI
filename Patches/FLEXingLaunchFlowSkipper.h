//
//  FLEXingLaunchFlowSkipper.h
//  FlexPatch — 启动广告流程级跳过（冷启动 → 直达首页）
//
//  扩展包（intelligence.launchFlow）充当「关键方法定位情报」：
//    adGate / stageEntry / homeTransition / completion + 精确 bundleProfiles。
//  本模块在冷启动窗口内验证并安装方法钩子、执行阶段跳过与状态推进，不写入常驻 L1 规则。
//  用户显式关闭 AdSkipFallbackEnabled 时完全不武装；窗口外立即让位给原实现。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 纯只读判定：显式 AdSkipFallbackEnabled=NO 优先关闭；有当前 bundle 精确 launchFlow 画像默认开启，
/// 否则跟随 AdSkipFallbackEnabled。可在 %ctor 早期调用，不安装任何钩子。
BOOL FLEXingLaunchFlowSkipperShouldEnableForBundle(NSString * _Nullable bundleID);

/// 已确认应优先沿用宿主原生跳过控件的 App，不启用通用启动阶段推进。
BOOL FLEXingLaunchUsesNativeSkipOnly(NSString * _Nullable bundleID);

/// 安装或按最新包/开关配置调和（幂等；同一配置重复调用不重复装钩；不满足条件时自动卸载）。
/// 内部切到主线程执行。
void FLEXingLaunchFlowSkipperInstallForBundle(NSString * _Nullable bundleID);

/// 卸载本模块全部钩子、取消待推进任务（generation 失效），不影响 S0/S1/S2 与 watcher。
void FLEXingLaunchFlowSkipperTeardown(void);

NSDictionary<NSString *, id> *FLEXingLaunchFlowSkipperDiagnostics(void);

/// 指定 Method 是否已被本模块钩子接管且流程窗口处于激活状态（供 LaunchAdTerminator S0 协同让位，避免叠钩卡启动）。
BOOL FLEXingLaunchFlowSkipperHasHookForMethod(Method _Nullable method);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
