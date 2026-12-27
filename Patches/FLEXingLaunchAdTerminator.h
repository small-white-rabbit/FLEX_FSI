//
//  FLEXingLaunchAdTerminator.h
//  FlexPatch — 开屏广告「让它结束」（2026-12-09，方案 §3 S0/S1/S2 + §6 强力档）
//
//  为什么要有它：开屏流程里 App 进首页靠的是「结束信号」（SDK delegate 回调 / App 自己的
//  倒计时定时器 / dismiss block / 超时兜底），而不是广告视图是否可见。只隐藏视图时这些信号
//  一个都不会触发，于是表现为「广告没了，倒计时还在走」。本模块按四层逐层降级：
//
//    S0 预防层     广告还没拉 / 还没展示 → 让 SDK / App 走自己的「无广告」分支（0 等待）。
//                  拦截加载时立即回调 delegate 的失败方法，App 不必等自己的超时。
//    S1 结束信号层 已在展示 → 沿拥有者链（VC / delegate / AppDelegate）找结束方法并调用。
//    S2 时间层     冷启动窗口内记录开屏相关的重复定时器，识别到开屏后连续 fire，
//                  让 App 自己的倒计时立刻走完、由 App 自己收尾。
//    S3 交互兜底   由 FLEXingGlobalAdScoutController 的点击链负责（判成功标准已修）。
//
//  强力档：init / alloc / shared* 返回 nil，只对外部情报库里的精确类名生效。
//  自动降级：本模块装钩后 8 秒内若进程异常退出，下次冷启动先停用强力档，再停用 S0，
//  trace 记录 launchterm.downgrade。
//
//  门禁：S0 / 强力档只在 FLEXingIsBundleAdmittedForPatches + 开屏处理开关
//  之后由 FLEXingRuleInstaller 调用；S2 只在冷启动 10 秒 watcher 窗口内武装。
//  全部 runtime 操作在主线程、只对按名字精确拿到的具体类进行（MEMORY §8）。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// S0 + 强力档安装（幂等）。由 FLEXingRuleInstaller 在准入门禁之后调用。
void FLEXingLaunchAdTerminatorInstallForBundle(NSString *bundleID);

/// 还原 S0 / 强力档 / 定时器钩子（_teardownAllModules 与规则卸载路径调用）。
void FLEXingLaunchAdTerminatorTeardown(void);

/// S2：冷启动窗口内记录 NSTimer 创建（与 FLEXingScoutArm/DisarmLaunchSkipHooks 同步）。
void FLEXingLaunchAdTerminatorArmTimerCapture(void);
void FLEXingLaunchAdTerminatorDisarmTimerCapture(void);

/// 识别到开屏后调用：先 S2（fire 开屏 NSTimer）→ S2T（主动触发「计时到点」方法，覆盖 GCD
/// dispatch timer）→ S1（调跳过/关闭/resetWindow 等结束方法）。S2T 每轮都执行（带冷却），
/// 不再因 S1 发起了尝试（ended>0 只代表尝试过、不代表成功）而被跳过。
/// 外部 anchor 为 nil 或已脱离窗口时，内部会自动遍历窗口树寻找开屏会话锚点
/// （即使开屏广告子视图已被规则 hidden、外层普通 UIWindow + logo VC 仍盖在屏幕上）。
/// 返回 YES 表示发起过至少一次结束动作；是否真的进了首页由调用方下一轮复核。
/// outLayer 输出 @"S2T" / @"S1" / @"S2+S2T+S1" 等组合标签。主线程调用。
BOOL FLEXingLaunchAdTerminatorFinishSplash(UIView * _Nullable anchor, NSString * _Nullable * _Nullable outLayer);

/// 当前屏上是否仍存在「开屏遮挡窗口」：即使内部广告 View 已被规则隐藏（用户看不到广告、
/// 只看到开屏 logo），只要承载开屏的窗口/顶层容器仍可见且盖在首页前面，就返回 YES。
/// 供 Scout 的「规则已接管开屏」让路逻辑判断是否真的收尾完成。主线程调用。
BOOL FLEXingLaunchAdTerminatorHasVisibleLaunchObstruction(void);

/// 判定一个 selector 是否属于「Skip 掉就会焊死 SDK 关开屏状态机出口」的回调：
/// 倒计时/计时器结束动作（如 countdownFinish）、计时 fire 回调（如 fireSplashDurationTimer）、
/// 内部失败通知转发（如 notiFailToDisplayAdWithError:）、开屏类上的 didFail/failToDisplay 回调、
/// 加载完成回调（didFinishLoading / didCompleteLoading，如 adView:didFinishLoadingUsingCache: ——
/// Skip 它会导致 Manager 永远不进 splashAdViewDisplay，广告 View 高度为 0、logo 常驻干等计时），
/// 以及关闭/退出类动作（adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等，
/// Skip 它们会让广告关闭流程不执行、广告一直留在屏幕上）。不包含信息流有效的 delegate 数据分发回调
/// （如 didFinishLoadAd）与倒计时结束动作（skipCountdown / endCountdown）。
/// 纯字符串判定，无副作用，推理引擎与 L1 安装门禁共用同一口径。
BOOL FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(NSString * _Nullable className,
                                                              NSString * _Nullable selector);

/// 判定 selector 是否属于「开屏/启动广告展示入口及状态 setter」（showStartADView /
/// setShowingStartADView: / loadStartAdInfo / showLaunchAd / showSplashAd 等）。
/// 这只是「入口候选」标记，不等于一定危险：是否要排除，必须再结合
/// FLEXingLaunchAdTerminatorClassHasLaunchStateMachine 判断该类是否处于完整启动状态机链路。
/// 纯字符串判定，与 tools/inference_mirror.py 的 is_launch_show_entry 严格对齐。
BOOL FLEXingLaunchAdTerminatorSelectorIsLaunchShowEntry(NSString * _Nullable selector);

/// 判定 selector 是否为「开屏请求/加载入口」（loadStartAdInfo / requestSplashAd /
/// preloadStartAd / fetchStartAd 等：启动广告词 + load/request/preload/fetch/download，
/// 且不含 show/present/display 展示动词）。
/// 与展示入口不同，跳过请求入口时广告从未进入「展示 → 计时 → 撤启动图」状态机，
/// 属于用户要优先尝试的「请求层拦截」，在耦合链路上也应保留为 Skip 建议。
BOOL FLEXingLaunchAdTerminatorSelectorIsLaunchRequestEntry(NSString * _Nullable selector);

/// 判定目标类（含最多 4 层非系统父类链）是否具备完整的启动广告状态机链路特征：
/// 同类方法里既有开屏展示/请求入口（showStartADView: / loadStartAdInfo 等），又有
/// 「广告语境 token + 计时/跳过/收尾伴随信号」的方法（adTimerOperate: /
/// removeAdContainerView: / splashAdClosed: 等），才算完整链路（如淘股吧 GBAdManager）。
/// 只沿非系统父类链上溯（不进入 UIKit 等系统类），且伴随信号必须带广告语境 token：
/// 早期用 timer/finish/request 三类宽信号 >=2 类，会让 UIViewController / UIView /
/// AFURLSessionManager / FMDatabase 等普通类凭 completion/request/close 被误判耦合，
/// 导致 ADS 大量有效建议被排除（用户实测识别骤减）。
/// 只有这类耦合链路上，无条件 Skip 展示入口或把展示开关写 NO 才会打断
/// 「结束回调 → 移除启动图 → 进主页」而卡在开屏 logo；简单开关型 App（类上只有
/// isShowingStartAD / setShowingStartAD:、没有收尾链路）用 ReturnValue NO / SetArgument NO
/// 就能干净关掉启动广告，不应被一刀切排除。
/// 只读 class_copyMethodList，不触发 +initialize，无副作用；结果按类名缓存（有上限）。
BOOL FLEXingLaunchAdTerminatorClassHasLaunchStateMachine(NSString * _Nullable className);

/// 判定 selector 是否为「启动/开屏运行时编排动词」（show/present/display/load/start/
/// request/prepare/open/run/begin/launch/attemp 等），排除关闭/结束/跳过、倒计时/计时
/// 以及 setup/build/create 这类构建期安全 Skip 点。
/// 与 FLEXingLaunchAdTerminatorClassHasLaunchStateMachine 组合使用：处于完整启动状态机
/// 链路上的类，其任意编排动词做无条件 Skip 都可能打断「结束回调 → 撤启动图 → 进主页」，
/// 不必再逐个维护方法名词表（覆盖 openSplash: / presentADController 等未收录命名）。
/// 与 tools/inference_mirror.py 的 is_launch_orchestration 严格对齐。
BOOL FLEXingLaunchAdTerminatorSelectorIsLaunchOrchestration(NSString * _Nullable selector);

/// 判定 selector 是否为「关闭/退出类动作」（adClose / closeAd / dismissAd / adDismiss / closeSplashAd /
/// splashAdClosed: / onSplashAdClose / adViewDidDismissScreen: / handleSkipVideo / skipAd /
/// removeAdView / destroySplashView / forceQuit 等）：跳过或改写返回值会阻止广告关闭流程执行，
/// 广告一直留在屏幕上（用户实测 adClose 反馈）。倒计时结束动作（skipCountdown / endCountdown /
/// countdownTimeUp）与「关于关闭状态的 getter/配置」（isClosed / showCloseBtn / getCloseRightMargin /
/// setOnAdClosed:）不算。与 tools/inference_mirror.py 的 is_close_or_exit_action 严格一致。
BOOL FLEXingSelectorIsCloseOrExitAction(NSString * _Nullable selector);

/// 判定 selector 是否为 setter 命名（set 前缀 + 第 4 个字符为大写字母，如 setIsShowPopviewAd:）。
/// setter 只能用 SetArgument 改参数，绝不能用 Skip 跳过（Skip setter 会直接破坏状态机标志位）。
BOOL FLEXingLaunchAdTerminatorSelectorIsSetterName(NSString * _Nullable selector);

/// 规则级开屏收尾监视器唤醒入口：当 L1 规则安装在开屏/广告类上（如 Skip 了开屏 Manager 回调，
/// 或第三方 show 被拦但外层聚合开屏窗口仍在跑计时），或 L2/L3 规则隐藏了开屏视图时调用。
/// 内部自启主线程有界监视器（不依赖「启动广告处理 / AdSkipFallbackEnabled」开关）：
/// 以 HasVisibleLaunchObstruction 为准循环调 FinishSplash；多轮原生收尾仍推不掉时，
/// 直接隐藏外层开屏遮挡窗口并补发原生 destroy/onAdClose/handleLaunchSplashDidFinish 收尾信号。
/// Teardown / 规则卸载时由 Teardown 一并停止。线程安全（内部切主线程）。
void FLEXingLaunchAdTerminatorNotifyLaunchRuleTouched(NSString * _Nullable className);

/// ads 自己的隐藏类规则在视图上打的标记：S3 复核时「被规则藏掉」不算广告结束。
void FLEXingLaunchAdTerminatorMarkViewHiddenByRule(UIView *view);
BOOL FLEXingLaunchAdTerminatorViewHiddenByRule(UIView * _Nullable view);

/// 本轮冷启动里规则是否已经对开屏广告做出处置（规则隐藏 / 透明 / 移除命中的是
/// 开屏本体、顶层开屏 VC 或开屏窗口）：备用跳过看到后优先让结束信号层收尾，
/// 且只有确认开屏遮挡真正消失后才标记完成，不再只补一次信号就谎报收工。
BOOL FLEXingLaunchAdTerminatorRuleHasHandledLaunchAd(void);

/// 结束调用登记：规则动作 InvokeAdFinish 与 S1 结束层共用，同一对象只允许调一次
/// 结束方法，避免双 dismiss / 双回调。
BOOL FLEXingLaunchAdTerminatorHasEndedObject(id _Nullable object);
void FLEXingLaunchAdTerminatorNoteEndedObject(id _Nullable object);

/// 类名是否像开屏 / 广告载体（launch 词表 + AD 整词 + SDK 前缀 + 外部情报）。
BOOL FLEXingLaunchAdTerminatorClassLooksLaunch(NSString * _Nullable className);

/// 指定 Method 是否已被本模块 S0 / 强力档钩子接管（供 LaunchFlowSkipper 协同避让）。
BOOL FLEXingLaunchAdTerminatorHasInstalledMethod(Method _Nullable method);

/// 诊断：装了哪些钩子、拦截 / 回调 / fire 次数、降级状态。
NSDictionary<NSString *, id> *FLEXingLaunchAdTerminatorDiagnostics(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
