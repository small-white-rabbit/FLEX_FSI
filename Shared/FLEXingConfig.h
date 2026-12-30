//
//  FLEXingConfig.h
//  Shared rootless configuration helpers for FLEXing.
//

#import <Foundation/Foundation.h>

// ─── 路径解析宏 ───────────────────────────────────────────────────────────────
// 非 FLEXingManager 目标：展开为 rootless.h 的 ROOT_PATH_NS（编译期链接 jbroot）。
// FLEXingManager 目标：展开为运行时解析 FLEXingResolveRootPath。
//   原因：roothide 下 libroothide.dylib 的 install_name 是
//   @loader_path/.jbroot/usr/lib/libroothide.dylib，独立 App 的沙盒容器内没有该
//   文件，若在编译期 autolink 硬链它，dyld 启动阶段找不到库会直接 abort（闪退）。
//   改为运行时从 App bundle 位置推算 jbroot 并 dlopen 系统 libroothide，既不崩，
//   又与注入侧调用同一个 jbroot()，保证读写同一份规则/配置（P7 路径一致性）。
#ifdef FLEXING_MANAGER_APP
#define FLEXING_ROOT_PATH_NS(path) FLEXingResolveRootPath(path)
#else
#define FLEXING_ROOT_PATH_NS(path) ROOT_PATH_NS(path)
#endif

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

extern NSString * const FLEXingPreferencesChangedNotification;

#ifdef FLEXING_MANAGER_APP
// 运行时解析 jbroot 路径（仅独立 App 编译集需要，实现在 FLEXingConfig.m）。
NSString *FLEXingResolveRootPath(NSString *path);
// 由 App 安装位置（<jbroot>/Applications/FLEXingManager.app 上溯两级）推算的 jbroot。
// 注意：jbroot() 对“尚不存在”的文件会原样返回真实路径，因此写共享文件时还需要这个
// 不依赖文件是否存在的 jbroot 候选，否则 App 会去写真实 /var/mobile 并被沙盒拒绝。
NSString *FLEXingBundleJBRootPath(void);
// 所有可能的 jbroot 前缀（不含空串）：安装位置推算值 + 运行时发现的
// /var/containers/Bundle/Application/.jbroot-* 与 /var/jb。
// 注入侧只用 jbroot 路径写共享文件，独立 App 必须覆盖这些前缀才能读写同一份数据。
NSArray<NSString *> *FLEXingRootPrefixCandidates(void);
#endif

NSString *FLEXingPreferencesPath(void);

/// 与 -[NSFileManager fileExistsAtPath:] 语义一致，但直接走 stat(2)，不经过
/// NSFileManager。宿主 App 的越狱检测插件常 hook fileExistsAtPath:，把含
/// /var/jb、.jbroot 等子串的路径一律返回 NO；FLEXing 自身文件全在 jbroot 下，
/// 用被 hook 的方法查会找不到 libFLEX.dylib（FLEX 面板打不开），规则文件也读不到。
BOOL FLEXingPathExists(NSString *path);
/// 同 FLEXingPathExists，并通过 isDirectory 返回是否为目录（对应
/// -fileExistsAtPath:isDirectory: 的目录判定）。
BOOL FLEXingPathExistsAndIsDirectory(NSString *path, BOOL * _Nullable isDirectory);
NSDictionary *FLEXingLoadPreferences(void);
/// 共享偏好读-改-写事务锁（可重入）。同一进程内多个线程/队列写偏好时，必须用
/// `@synchronized(FLEXingPreferencesTransactionLock())` 包住整个「读全量 → 改键 →
/// 写全量」，否则并发写入会互相覆盖（如开关后台落盘与离开页面时保存并发）。
NSRecursiveLock *FLEXingPreferencesTransactionLock(void);

// ─── 启动链路追踪（注入诊断）──────────────────────────────────────────────
// tweak 若被注入器静默拒载，宿主进程不崩溃、不报错、不产生任何日志。因此 %ctor
// 每个阶段都往一个 append-only 文本日志追加一行；独立管理 App 直接读它，
// 不依赖 FLEX 面板、不读写共享 plist，也不怕多进程并发覆盖。
NSString *FLEXingLaunchTracePath(void);
void FLEXingTraceLaunch(NSString *event, NSString *detail);
/// 注入进程内安装未捕获异常与致命信号处理器，把崩溃原因与调用栈追加到同一份启动 trace。
/// 真机系统崩溃日志（.ips）无法取出时的诊断兜底；可重复调用。
void FLEXingInstallCrashStackRecorder(void);
/// 3.10.59：当前是否处于崩溃信号处理器上下文。其它模块的钩子（如 jbshield 的
/// `_exit` / `abort` / `raise` 钩子）在信号处理器里被调用时不得再做 ObjC / 加锁日志，
/// 否则可能在信号上下文里死锁或二次崩溃。
int FLEXingCrashHandlerIsActive(void);
/// 本次进程启动的唯一标识（`pid-随机串`）。写入 `ctor.reached` 与 `launch.result`，
/// 读侧用它把同一次冷启动的 trace 行归组：日志被裁剪丢掉 `ctor.reached` 时，
/// 仍能凭 `launch.result` 里的标识恢复这条启动记录，而不是错挂到上一次启动。
NSString *FLEXingCurrentLaunchID(void);
/// 结构化启动结论（`launch.result` 行）：在旧 `launch.summary` 之外追加一行机器可读结果，
/// 旧 `launch.summary` 原样保留以兼容旧日志/旧解析。
/// status：ok / adskip / unauthorized / not_enabled / non_ui / manager（旧版本日志另含 safemode，仅读侧兼容）。
void FLEXingTraceLaunchResult(NSString *status, NSInteger rules, NSInteger l1Ok,
                              NSInteger l1Fail, NSInteger l2l3, NSInteger adskip);
NSString *FLEXingLaunchTraceContents(void);
/// 读侧：逐个候选文件取尾部（单文件最多 64KB、按行边界对齐），返回按文件分开的文本段
/// （含 `--- path ---` 头）。旧 `FLEXingLaunchTraceContents` 把所有容器拼成一份再整体
/// 截断，跨 App 时只留下路径顺序末尾的 App；诊断页改用本接口后各 App 记录都能保留。
NSArray<NSString *> *FLEXingLaunchTraceFileSnippets(void);
BOOL FLEXingClearLaunchTrace(void);
/// 2.3.62：注入诊断 trace 恒开。1.7.32 的「注入诊断 trace」总开关在 2.3.0 重构
/// 设置页时随 UI 一起删除，但注入侧还在读共享偏好里的旧值——曾被关过的设备从此
/// 所有 App 都静默不写 trace（诊断页永远「暂无启动记录」）。现在不再读取/写入
/// 该偏好，函数仅为兼容旧调用点保留，恒返回 YES。
BOOL FLEXingDiagnosticsEnabled(void);
/// 3.10.52 / 3.10.53：启动期类枚举安全门。%ctor / dyld 初始化器阶段（主线程还阻塞在库加载里）
/// 做全量类枚举（objc_getClassList / objc_copyClassList）会迫使 Swift 类元数据过早
/// 实例化，在 _swift_updateClassMetadataImpl 崩溃；后台队列并发枚举还会与主线程
/// Foundation / 规则解析竞争，把主线程一并带崩（途虎 7.85 多次 .ips 根因）。
/// 3.10.53 起不再「runloop 启动 + 0.35s」固定放行：改为等 UIApplicationDidFinishLaunching
/// 或 UIApplicationDidBecomeActive 通知之后再静默 1.5s，非 UIKit 进程 / 通知已错过时
/// 在 runloop 启动 4.0s 后兜底放行；放行时写一条 runtime.ready trace。之前一律返回 NO。
/// 注意：放行后的 block 都在主队列执行，但消费者不得再把全量类枚举 dispatch 到后台
/// 队列（农行 3.10.52 崩溃栈证明后台 objc_getClassList 会与主线程 Swift 元数据实例化
/// 并发并在 libobjc 内部崩溃）；所有 objc_getClassList/objc_copyClassList 必须在主线程做。
BOOL FLEXingRuntimeIsReadyForClassScan(void);
/// 在类枚举安全门放行后于主队列执行 block；已放行时异步到主队列执行。
void FLEXingRunWhenRuntimeReady(dispatch_block_t block);
/// 3.10.54：不依赖 dlsym 的符号定位兜底。先 dlsym(RTLD_DEFAULT)，失败后扫描已加载
/// 的非共享缓存 Mach-O 镜像（nlist_64 符号表）查找导出符号（自动兼容前导下划线）。
/// 途虎等加固进程里 dlsym 可能被拦截或注入库尚未注册到全局作用域，导致原本的 C 层
/// 路径隐藏（stat/access/open/getenv 等）整体退化成「ObjC hooks only」。
void * _Nullable FLEXingFindSymbolInLoadedImages(const char *symbolName);
/// 解析 MSHookFunction：dlsym → 已加载镜像符号表 → 从 jbroot / rootless 路径 dlopen
/// 注入库（libsubstrate / libsubstitute / libellekit / libhooker）后再 dlsym。
/// 成功结果会被缓存；失败不缓存，后续 reload 仍可重试。
void * _Nullable FLEXingResolveMSHookFunction(void);
/// 解析任意 C 符号（stat / access / open / getenv 等）：dlsym → 已加载镜像符号表 →
/// libSystem 句柄 dlsym。加固进程里全局 dlsym 可能被宿主拦截，逐级兜底。
void * _Nullable FLEXingResolveSymbol(const char *symbolName);
/// 诊断页专用：逐条列出 trace 候选路径的「存在 / 可写 / errno」。
/// 让「一条 trace 都没写成功」与「tweak 根本没注入」两种情况能被区分开。
NSString *FLEXingLaunchTraceWriteTestReport(void);
/// 本进程启动至今的秒数（基于 mach_absolute_time 单调时钟，dylib 加载时取基准）。
/// 注意：绝不能用 NSProcessInfo.systemUptime 代替——那是「设备开机时长」，
/// 设备开机超过 10 秒后恒大于任何启动窗口阈值，会让冷启动窗口判定永远失败。
NSTimeInterval FLEXingProcessElapsedSinceLaunch(void);
NSMutableDictionary *FLEXingLoadMutablePreferences(void);
NSDictionary *FLEXingSettingsForBundle(NSString *bundleIdentifier);
BOOL FLEXingIsBundleEnabled(NSString *bundleIdentifier);
/// 应用加载页已勾选启用（Applications[bundleID].Enabled == YES）的 bundleID 列表（按 bundleID 排序）。
/// 即使没有方法规则 / 专属网络规则，这些 App 也会受全局网络规则影响，测试台需要保留入口。
NSArray<NSString *> *FLEXingEnabledBundleIdentifiers(void);
BOOL FLEXingShouldAutoShowBundle(NSString *bundleIdentifier);
BOOL FLEX4BetaGlobalAutoShowEnabled(void);
NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier);
BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments);

/// 独立 App 发起的“在目标 App 中选取元素”请求：写入共享偏好，目标 App 启动时
/// 由 tweak 读取并自动打开 FLEX 选取器（有效期 5 分钟）。
BOOL FLEXingRequestElementPick(NSString *bundleIdentifier);
/// tweak 侧读取并消费该请求（是否为本 bundle、是否未过期）。
BOOL FLEXingConsumeElementPickRequestForBundle(NSString *bundleIdentifier);

// ─── FlexPatch 新增（FLEXingAppConfig 的桥接声明，实现在 FLEXingAppConfig.m） ──
// 独立 App / tweak 共用入口；完整定义见 Shared/FLEXingAppConfig.h。
// 设置项已合并进 FLEXingManager.app，不再有单独编译的设置页 bundle。

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
