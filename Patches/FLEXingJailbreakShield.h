//
//  FLEXingJailbreakShield.h
//  FlexPatch — 开关式越狱检测屏蔽
//
//  场景：不少带越狱检测的 App 一打开就闪退 / 卡在检测页，界面根本进不去，规则也无从添加。
//  「摇一摇屏蔽」是「单 App 开关 + 进程内钩子 + 关闭即还原」的模式，这里沿用同一套：
//  在管理 App「单 App 设置 → Hook 与加载 → 越狱检测屏蔽」打开开关，目标 App 冷启动时
//  由注入侧在 %ctor 最早期安装屏蔽钩子，不写常驻规则、不依赖 FLEX 面板与规则授权。
//
//  屏蔽范围（全部只在本 App 进程内，关闭 / 撤销授权 / 热重载即还原）：
//    · 文件探测：NSFileManager 的存在性 / 可读可写 / 目录枚举 / 属性查询；C 层
//      stat / lstat / access / fopen / opendir / open / openat 与 getenv(DYLD_*)；
//    · 越狱 URL Scheme：UIApplication -canOpenURL: 对越狱工具 scheme 返回 NO；
//    · 运行环境：NSProcessInfo.environment 去掉 DYLD_* / JB_*；sysctl / sysctlbyname 清 P_TRACED；
//    · 镜像与符号：_dyld_image_count / _dyld_get_image_name / _dyld_get_image_header /
//      _dyld_get_image_vmaddr_slide 隐藏越狱与注入 dylib；dlsym 拦截越狱 / hook 符号；
//      NSClassFromString / objc_getClass / objc_lookUpClass / objc_getClassList /
//      objc_copyClassList 隐藏注入镜像里的类（插件自身调用按调用方地址豁免）；
//    · 越狱命名检测方法：App 自身镜像里名字含 jailbreak / prisonbreak / cydia / isRooted 等
//      的零参方法，BOOL 返回 NO、数组 / 字典返回空容器、对象返回 nil、整数返回 0；
//    · 越狱提示弹窗：UIAlertController 标题或正文含越狱关键词时吞掉 present。
//
//  边界：不处理服务端风控、设备指纹、强完整性校验 / 证书校验、硬件级检测；只用于
//  调试自己开发或已获授权的 App。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingJailbreakShield : NSObject

+ (instancetype)sharedShield;

/// 开关式越狱检测屏蔽（幂等）。内部检查本 App 的「越狱检测屏蔽」开关：
/// 关闭时等价于 stop（还原全部钩子），开启时安装 / 保持屏蔽钩子并补扫新加载的类。
- (void)startForBundle:(NSString *)bundleIdentifier;

/// 还原全部钩子（关闭开关 / 撤销授权 / 热重载时调用）。
- (void)stop;

/// 诊断快照：enabled / bundle / hooks（ObjC 钩子）/ autoMethodHookCount /
/// autoMethodHooks（自动命中的越狱检测方法）/ cPathFilterActive。
- (NSDictionary<NSString *, id> *)diagnostics;

@end

NS_ASSUME_NONNULL_END
