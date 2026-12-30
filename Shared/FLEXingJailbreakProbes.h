//
//  FLEXingJailbreakProbes.h
//  FlexPatch — 越狱检测探针目录与命中遥测（Shared，管理 App 与注入侧共用）
//
//  目标：越狱检测屏蔽不绑定任何具体 App，而是按「检测面分类」维护一份声明式探针目录。
//  以后新增检测手法只改这份数据表，不改钩子代码：
//    · 文件 / 路径探针（越狱根、包管理器、越狱工具、ssh/apt/dpkg 痕迹、注入框架…）
//    · 越狱 URL Scheme 探针
//    · 环境变量探针（DYLD_* / JB_* 前缀与 JBROOT / _MSSafeMode 等精确名）
//    · dyld / ObjC 镜像名探针
//    · 风险提示弹窗关键词（UIAlertController / UIAlertView）
//
//  命中遥测：所有屏蔽钩子（ObjC 与 C）命中时只做「原子计数 + 首次样本拷贝」，
//  不做任何内存分配、不调用 ObjC、不取锁 —— 保证可以在 stat / open / getenv 这类
//  高频 C 钩子里安全调用。快照由 ObjC 侧在启动诊断里读取。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingJBProbeKind) {
    FLEXingJBProbeKindPath = 0,   // 文件 / 路径探测被隐藏（ObjC 文件 API 与 C 路径过滤）
    FLEXingJBProbeKindScheme,     // 越狱 URL Scheme 被判为不可打开
    FLEXingJBProbeKindEnv,        // 环境变量被隐藏（getenv / NSProcessInfo.environment）
    FLEXingJBProbeKindImage,      // dyld 镜像名 / objc 镜像列表被隐藏
    FLEXingJBProbeKindProxy,      // 系统代理配置被伪装为空
    FLEXingJBProbeKindAlert,      // 风险提示弹窗被吞
    FLEXingJBProbeKindRuntime,    // 运行态伪装（sysctl / fork / statfs / system / popen）
    FLEXingJBProbeKindCount,
};

// ─── 声明式探针目录（静态数据，进程内只读）──────────────────────────────────

/// 内置隐藏路径 / 词（不区分大小写子串匹配；绝对路径与库 / 应用 / 目录名片段混排）。
/// 只放「正常 App 不会访问、越狱检测必查」的高信号条目；像裸 Dopamine / Serotonin
/// 这类会误伤正常资源名的词只保留带 .app 的形态。
NSArray<NSString *> *FLEXingJBProbePresetPaths(void);

/// 内置越狱工具 URL Scheme 前缀（小写，含 "://"）。
NSArray<NSString *> *FLEXingJBProbePresetSchemes(void);

/// 内置镜像路径隐藏词（dyld 镜像枚举、objc 镜像列表过滤共用）。
NSArray<NSString *> *FLEXingJBProbePresetImageTokens(void);

/// 内置风险提示弹窗关键词（UIAlertController / UIAlertView 标题或正文命中即吞）。
NSArray<NSString *> *FLEXingJBProbePresetAlertKeywords(void);

/// 环境变量探针：前缀（DYLD_ / JB_）与精确名（JBROOT / _MSSafeMode / _SafeMode / ROOTHIDE / ROOTLESS）。
NSArray<NSString *> *FLEXingJBProbePresetEnvPrefixes(void);
NSArray<NSString *> *FLEXingJBProbePresetEnvNames(void);

/// 纯 C 判定：环境变量名是否属于越狱 / 注入痕迹（不区分大小写）。
/// getenv C 钩子与 NSProcessInfo.environment ObjC 钩子共用同一套规则。
BOOL FLEXingJBProbeEnvShouldHide(const char * _Nullable name);

// ─── 命中遥测（C 热路径安全）────────────────────────────────────────────────

/// 记录一次探针命中。kind 越界忽略；sample 可为 NULL（只计数）；样本最多保留 159 字节。
/// 热路径只做原子加与首次样本拷贝：不分配内存、不调用 ObjC、不取锁。
void FLEXingJBProbeRecordHit(FLEXingJBProbeKind kind, const char * _Nullable sample);

/// 清零全部命中计数与样本（每次冷启动首次武装屏蔽时调用）。
void FLEXingJBProbeResetHits(void);

/// 命中快照：类别名（path / scheme / env / image / proxy / alert / runtime）→
/// @{@"count": @(次数), @"sample": @"首次命中样本"}；只包含 count > 0 的类别。
NSDictionary<NSString *, NSDictionary *> *FLEXingJBProbeHitSnapshot(void);

/// 单行摘要，写启动 trace（jbshield.hits）用：
/// "total=14 path=12(/Applications/Cydia.app) env=1(DYLD_INSERT_LIBRARIES)"。
/// 没有任何命中时返回 nil。
NSString * _Nullable FLEXingJBProbeHitSummary(void);

/// 崩溃信号处理器专用：把最近 48 条命中（按发生顺序，含 C 钩子命中）直接 write 到
/// trace fd，事件名 crash.probe，格式与 crash.signal 行一致。纯 C + snprintf + write，
/// 不分配内存、不调用 ObjC，可在信号上下文里调用。bundle / proc 为安装时缓存的 C 字符串。
void FLEXingJBProbeWriteRecentCrashLines(int fd, const char * _Nullable bundle, const char * _Nullable proc);

NS_ASSUME_NONNULL_END
