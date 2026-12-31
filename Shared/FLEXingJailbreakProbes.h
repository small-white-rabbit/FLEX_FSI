//
//  FLEXingJailbreakProbes.h
//  FlexPatch — 命中遥测与环境变量判定（Shared，管理 App 与注入侧共用）
//
//  命中遥测：FLEXingPackRuntime 的越狱路径画像过滤命中时只做「原子计数 + 首次样本拷贝」，
//  不做任何内存分配、不调用 ObjC、不取锁 —— 保证可以在 stat / open / getenv 这类
//  高频 C 钩子里安全调用。崩溃处理器用最近命中写 crash.probe。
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

/// 纯 C 判定：环境变量名是否属于越狱 / 注入痕迹（不区分大小写）。
/// getenv C 钩子与 NSProcessInfo.environment ObjC 钩子共用同一套规则。
BOOL FLEXingJBProbeEnvShouldHide(const char * _Nullable name);

// ─── 命中遥测（C 热路径安全）────────────────────────────────────────────────

/// 记录一次探针命中。kind 越界忽略；sample 可为 NULL（只计数）；样本最多保留 159 字节。
/// 热路径只做原子加与首次样本拷贝：不分配内存、不调用 ObjC、不取锁。
void FLEXingJBProbeRecordHit(FLEXingJBProbeKind kind, const char * _Nullable sample);

/// 崩溃信号处理器专用：把最近 48 条命中（按发生顺序，含 C 钩子命中）直接 write 到
/// trace fd，事件名 crash.probe，格式与 crash.signal 行一致。纯 C + snprintf + write，
/// 不分配内存、不调用 ObjC，可在信号上下文里调用。bundle / proc 为安装时缓存的 C 字符串。
void FLEXingJBProbeWriteRecentCrashLines(int fd, const char * _Nullable bundle, const char * _Nullable proc);

NS_ASSUME_NONNULL_END
