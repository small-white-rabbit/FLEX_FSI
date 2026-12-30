//
//  FLEXingJailbreakShield.h
//  FlexPatch — 开关式越狱检测屏蔽（App 通用）
//
//  场景：不少带越狱检测的 App 一打开就闪退 / 卡在检测页，界面根本进不去，规则也无从添加。
//  「摇一摇屏蔽」是「单 App 开关 + 进程内钩子 + 关闭即还原」的模式，这里沿用同一套：
//  在管理 App「单 App 设置 → Hook 与加载 → 越狱检测屏蔽」打开开关，目标 App 冷启动时
//  由注入侧在 %ctor 最早期安装屏蔽钩子，不写常驻规则、不依赖 FLEX 面板与规则授权。
//
//  通用性来自「声明式探针目录」而不是按 App 写死（见 Shared/FLEXingJailbreakProbes.h）：
//  路径 / URL Scheme / 环境变量 / 镜像词 / 弹窗关键词都在目录里维护，所有开了开关的
//  App 共用同一套检测面；用户还可以追加自定义隐藏路径（FLEXingJailbreakShieldCustomPaths）。
//
//  屏蔽范围（全部只在本 App 进程内，关闭 / 撤销授权 / 热重载即还原）：
//    · 文件探测：NSFileManager 的存在性 / 可读可写 / 可删除 / 目录枚举（路径与 URL 两种）/
//      子路径 / 属性 / 文件系统属性 / 符号链接 / 创建文件，NSURL 可达性与资源值，
//      NSString / NSData 写入测试；C 层 stat / lstat / stat64 / lstat64 / access / faccessat /
//      fstatat / fopen / opendir / open / openat / readlink / realpath / statfs / syscall 与
//      getenv(DYLD_* / JB_*) 对目录内的越狱探针路径返回不存在或失败；
//    · 越狱 URL Scheme：UIApplication 的 canOpenURL / openURL 对越狱工具 scheme 返回不可打开；
//    · 运行环境：NSProcessInfo.environment 与 getenv 去掉 DYLD_* / JB_* / JBROOT /
//      _MSSafeMode / _SafeMode / ROOTHIDE / ROOTLESS；sysctl / sysctlbyname 清 P_TRACED；
//      statfs("/") 伪装为只读，fork / system / popen 返回失败；
//    · 镜像：_dyld_get_image_name 对隐藏镜像返回占位系统库名（不改索引 / 计数 / header /
//      slide），objc_copyImageNames 过滤隐藏镜像名；
//    · 代理 / VPN：CFNetworkCopySystemProxySettings 返回空设置、
//      NSURLSessionConfiguration.connectionProxyDictionary 置空；
//    · 风险提示弹窗：UIAlertController 与 UIAlertView 的标题或正文命中目录关键词时吞掉 present/show；
//    · 命中遥测：被隐藏的路径 / scheme / 环境变量 / 镜像 / 代理 / 弹窗 / 运行态调用只做原子计数，
//      启动后汇总成 jbshield.hits 写进启动 trace，管理 App 注入诊断可见。
//
//  稳定性边界：不 hook ObjC 运行时 / dyld / dlsym / dladdr / dlopen / posix_spawn 等自举热路径，
//  不做启动期全量类扫描；C 钩子内不调用 ObjC、不分配内存。
//  能力边界：不处理服务端风控、设备指纹、强完整性校验 / 证书校验、硬件级检测；App 自身按
//  方法名 / 类名识别的越狱检测或随机命名方法需用规则补充。只用于调试自己开发或已获授权的 App。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingJailbreakShield : NSObject

+ (instancetype)sharedShield;

/// 开关式越狱检测屏蔽（幂等）。内部检查本 App 的「越狱检测屏蔽」开关：
/// 关闭时等价于 stop（还原全部钩子），开启时安装 / 保持屏蔽钩子。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部钩子（关闭开关 / 撤销授权 / 热重载时调用）。
- (void)stop;

/// 诊断快照：enabled / bundle / hooks（ObjC 钩子）/ cPathFilterActive /
/// hits（各类别命中次数与首次样本）/ hitSummary（单行摘要）。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
