//
//  1. Shared/FLEXingProcessIdentity.h
//  FlexPatch — 注入进程身份判定的唯一实现
//
//  为什么单独抽出来（1.7.31 审查 F3-2）：
//  「这个进程是不是分享扩展 / XPC 服务 / 系统远程视图宿主 / 不该碰的 bundle」
//  原来有两份实现 —— Tweak.xm 的 FLEX4BetaIsShareServiceProcess 与
//  FLEXingNetworkAdBlocker.m 的 FLEXingWebAdHooksAllowedInThisProcess，
//  一份多认了 /Extensions/ 与 /XPCServices/，另一份多认了 bundle id 黑名单。
//  同一语义两份代码，改一处漏一处（1.7.30 的 +load 事故就是这个模式）。
//
//  约束：
//  · 只用 Foundation 的路径与 bundle id 字符串判断，不读共享偏好、不碰 jbroot、
//    不调 UIKit —— 这里会在 %ctor 第一行与 +load 期的类方法里被调用，必须零 IO。
//  · 纯头文件 static inline：tweak / Manager / 分享扩展三个 target 都直接 include，
//    不新增 .m，Makefile 不用改。
//

#import <Foundation/Foundation.h>

/// 路径是否落在 App 扩展 / XPC 服务里（.appex、PlugIns、Extensions、.xpc、XPCServices）。
static inline BOOL FLEXingProcessPathIsAppExtension(NSString *path) {
    if (path.length == 0) return NO;
    return [path containsString:@".appex/"] || [path hasSuffix:@".appex"] ||
           [path containsString:@"/PlugIns/"] || [path containsString:@"/Extensions/"] ||
           [path containsString:@".xpc"] || [path containsString:@"/XPCServices/"];
}

/// 注入后一定会出事的 bundle id 前缀：WebKit 子进程、守护进程、分享面板宿主、
/// 文档/输入/远程视图服务，以及 FLEXingManager 自己与它的分享扩展（救援控制台必须零注入副作用）。
static inline BOOL FLEXingProcessBundleIdentifierLooksUnsafe(NSString *bundleIdentifier) {
    static NSArray<NSString *> *unsafePrefixes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        unsafePrefixes = @[
            // ── 本项目自己的进程：Manager 是 UIKit App，+load / Logos 自动 init 都会跑 ──
            @"com.github.devnoname120.flexing.manager",
            // ── 系统守护进程 / WebKit 子进程 ──
            @"com.apple.WebKit.",
            @"com.apple.runningboard",
            @"com.apple.backboard",
            @"com.apple.frontboard.systemappservices",
            @"com.apple.mobileactivationd",
            @"com.apple.mobileassetd",
            @"com.apple.networkextension",
            @"com.apple.security",
            @"com.apple.xpc.",
            // ── 系统分享面板 / 分享服务 / 文档服务：它们会承载「更多」活动列表，
            //    被注入后一旦加载 FLEX 或写共享偏好，就是「点更多直接闪退」的现场 ──
            @"com.apple.share",
            @"com.apple.ShareSheet",
            @"com.apple.UIKit.activityviewservice",
            @"com.apple.UIKit.ActivityViewService",
            @"com.apple.FileProvider",
            @"com.apple.DocumentManager",
            @"com.apple.MobileSMS.MessagesViewService",
            // ── 远程视图 / QuickLook / 键盘类输入宿主：宿主里渲染别人家的 UI，不是目标 ──
            @"com.apple.UIKit.",
            @"com.apple.quicklook.",
            @"com.apple.textinput.",
            @"com.apple.PersistentUI",
        ];
    });
    if (bundleIdentifier.length == 0) return YES;
    for (NSString *prefix in unsafePrefixes) {
        if ([bundleIdentifier hasPrefix:prefix]) return YES;
    }
    return NO;
}

/// 内置系统应用（App Store / Safari / 设置等）的已知 bundle id。
/// 系统应用正常都位于 .app bundle 内，已被路径判定放行；这里用于路径被系统规范化成
/// 非 .app 形态时的兜底，避免在「com.apple.* 一律不走 fallback」的规则下被误杀。
static inline BOOL FLEXingProcessBundleIdentifierIsKnownSystemApp(NSString *bundleIdentifier) {
    static NSArray<NSString *> *knownSystemApps = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        knownSystemApps = @[
            @"com.apple.AppStore",
            @"com.apple.mobilesafari",
            @"com.apple.Preferences",
            @"com.apple.MobileSMS",
            @"com.apple.mobilemail",
            @"com.apple.mobilecal",
            @"com.apple.mobiletimer",
            @"com.apple.mobilephone",
            @"com.apple.MobileAddressBook",
            @"com.apple.mobilenotes",
            @"com.apple.reminders",
            @"com.apple.mobileslideshow",
            @"com.apple.camera",
            @"com.apple.Maps",
            @"com.apple.Health",
            @"com.apple.Home",
            @"com.apple.Music",
            @"com.apple.podcasts",
            @"com.apple.iBooks",
            @"com.apple.news",
            @"com.apple.tv",
            @"com.apple.tips",
            @"com.apple.stocks",
            @"com.apple.weather",
            @"com.apple.calculator",
            @"com.apple.compass",
            @"com.apple.measure",
            @"com.apple.VoiceMemos",
            @"com.apple.DocumentsApp",
            @"com.apple.facetime",
            @"com.apple.findmy",
            @"com.apple.Passbook",
            @"com.apple.Bridge",
            @"com.apple.shortcuts",
            @"com.apple.Translate",
            @"com.apple.freeform",
            @"com.apple.Passwords",
            @"com.apple.MobileStore",
            @"com.apple.Videos",
            @"com.apple.Fitness",
            @"com.apple.journal",
            @"com.apple.Magnifier",
            @"com.apple.springboard"
        ];
    });
    if (bundleIdentifier.length == 0) return NO;
    return [knownSystemApps containsObject:bundleIdentifier];
}

/// 路径看起来像一个真正的前台 App bundle（.app 或 /Bundle/Application/ 容器），
/// 且不是扩展。
static inline BOOL FLEXingProcessPathLooksLikeAppBundle(NSString *path) {
    if (path.length == 0 || FLEXingProcessPathIsAppExtension(path)) return NO;

    if ([path hasSuffix:@".app"] || [path containsString:@".app/"]) return YES;

    NSArray<NSString *> *appContainerFragments = @[
        @"/Bundle/Application/",
        @"/Containers/Bundle/Application/",
        @"/var/containers/Bundle/Application/",
        @"/private/var/containers/Bundle/Application/",
        @"/var/mobile/Containers/Bundle/Application/",
        @"/private/var/mobile/Containers/Bundle/Application/",
        @"/Applications/",
        @"/System/Applications/",
        @"/System/Cryptexes/"
    ];
    for (NSString *fragment in appContainerFragments) {
        if ([path containsString:fragment]) return YES;
    }
    return NO;
}

/// 分享扩展 / 分享面板宿主 / 系统 XPC 服务 / 远程视图宿主 / 本项目 Manager。
/// 命中 = 注入侧任何动作（加载 FLEX、装钩子、写文件、落 trace）都不该做，直接 return。
static inline BOOL FLEXingProcessIsServiceOrExtension(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *executablePath = NSProcessInfo.processInfo.arguments.firstObject ?: @"";
    NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier ?: @"";

    if (FLEXingProcessPathIsAppExtension(bundlePath) ||
        FLEXingProcessPathIsAppExtension(executablePath)) {
        return YES;
    }
    // 空 bundle id 不直接判成「分享服务」：%ctor 曾因此在第一道闸静默 return，
    // 连 ctor.reached trace 都不写，系统应用（早期 NSBundle 解析不到 id）在注入
    // 诊断里就完全消失。扩展 / XPC 已由上面的路径判定拦住；其余交给后续 UI 进程
    // 判定（isLikelyUIProcess 对空 id 仍返回 NO，不会误装钩子）。
    if (bundleIdentifier.length == 0) {
        return NO;
    }
    if (FLEXingProcessBundleIdentifierLooksUnsafe(bundleIdentifier)) {
        return YES;
    }
    return NO;
}
