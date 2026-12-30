//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import "FLEXingDesignSystem.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingTabBarController.h"
#import "FLEXingAppIconLoader.h"
#import "FLEXingCIContextGuard.h"
#import "FLEXingNetworkSubscriptionManager.h"
#import "FLEXingNetworkPermission.h"
#import "FLEXingImportCoordinator.h"
#import "../Shared/FLEXingImportInbox.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingAdMemory.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingPackManager.h"

// 注入侧把规则写进目标 App 自己的沙盒后只会发 Darwin 通知；本 App 收到就立即导入，
// 有新增时再广播 App 内通知，让首页 / 测试台 / App 详情页自动刷新（无需手动下拉）。
// 本进程写盘 → Darwin 通知 → 再次导入，会形成自激回路：导入读到的容器镜像比刚写的
// 共享文件旧，容易把启停改回旧值。用一个短时间窗识别「自己写的回声」。
static BOOL FLEXingManagerSyncDeferred = NO;
/// 首帧后的启动重任务是否已经启动：applicationDidBecomeActive 启动时会先于它触发，
/// 用它避免把规则导入 / 网络同步 / 权限登记在首帧前重复执行一遍。
static BOOL FLEXingManagerLaunchTasksCompleted = NO;

static void FLEXingManagerSyncRulesFromContainers(void) {
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    }];
}

/// 内置智能扩展包免手动导入：管理 App 启动时后台静默对齐内置整合包。
/// 未安装 → 自动安装并开启（识别推理情报已编译为常驻基线，不依赖安装/开关；
/// 安装用于落盘 ABC 越狱规则、越狱画像与路径隐藏）；
/// 内置版本变化（含 postinst 预置的 0.0.0-seeded 占位版本）→ 调 installPackData 升级，
/// 由 installPackData 保留用户原 enabled / bundleOverrides，不会把用户手动关掉的包重新打开。
static void FLEXingManagerAutoSyncBuiltInPacks(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @try {
            FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];
            NSArray<NSDictionary *> *builtIns = [mgr builtInPacks];
            if (builtIns.count == 0) return;

            NSMutableDictionary<NSString *, NSDictionary *> *installedByID = [NSMutableDictionary dictionary];
            for (NSDictionary *s in [mgr installedPackSummaries]) {
                NSString *pid = s[@"id"];
                if (pid.length > 0) installedByID[pid] = s;
            }

            for (NSDictionary *item in builtIns) {
                NSDictionary *pack = item[@"pack"];
                NSString *pid = pack[@"id"];
                NSString *bundledVer = pack[@"version"];
                NSString *path = item[@"path"];
                if (pid.length == 0 || path.length == 0) continue;

                NSDictionary *existing = installedByID[pid];
                NSString *installedVer = existing[@"version"];
                BOOL upToDate = (existing != nil && bundledVer.length > 0 && [installedVer isEqualToString:bundledVer]);
                if (upToDate) continue;

                NSData *data = [NSData dataWithContentsOfFile:path];
                if (data.length == 0) continue;
                BOOL hasIntelligence = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] &&
                                       [pack[@"intelligence"] count] > 0;
                [mgr installPackData:data enableImmediately:hasIntelligence error:nil];
            }

            // 清理旧版拆分内置包（仅在整合包当前确实已安装时执行，避免误删用户依赖包）。
            NSDictionary *unified = [mgr installedPackWithID:@"flexing-smart-pack-cn"];
            if (unified) {
                for (NSString *legacyID in @[@"ad-intel-engine-cn", @"jailbreak-bypass-generic", @"jailbreak-bypass-abc"]) {
                    if ([mgr installedPackWithID:legacyID]) {
                        [mgr uninstallPackWithID:legacyID error:nil];
                    }
                }
            }
        } @catch (__unused NSException *e) {
            // 自动同步失败不影响管理 App 正常使用；下次启动会再次自动对齐。
        }
    });
}

/// 广告类族记忆已改成跨 App 的公共资料库：管理 App 启动 / 回前台时把各 App 容器里
/// 学到的强标识广告类汇总进共享公共库文件（注入 App 只读，不碰共享配置）。
static void FLEXingManagerSyncAdMemoryPublicLibrary(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        FLEXingAdMemorySyncPublicLibrary();
    });
}

static void FLEXingManagerRulesChangedCallback(CFNotificationCenterRef center,
                                               void *observer,
                                               CFStringRef name,
                                               const void *object,
                                               CFDictionaryRef userInfo) {
    // 1.5 秒内本进程刚写过盘：这条通知大概率是自己发出的回声，直接同步会立刻又触发
    // 一次全量容器导入（表现为「关闭全部没反应 / 切页后又全打开了」）。
    // 但不能丢掉通知——其它进程可能刚好也写了规则，所以延后到时间窗结束再同步一次。
    CFTimeInterval sinceLocalWrite = CFAbsoluteTimeGetCurrent() - [FLEXingRuleStore lastRuleWriteTime];
    if (sinceLocalWrite >= 0 && sinceLocalWrite < 1.5) {
        if (FLEXingManagerSyncDeferred) return;
        FLEXingManagerSyncDeferred = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingManagerSyncDeferred = NO;
            FLEXingManagerSyncRulesFromContainers();
        });
        return;
    }
    // 容器扫描放到串行后台队列，完成后再回主线程通知页面刷新，避免切前台卡住。
    FLEXingManagerSyncRulesFromContainers();
}

// ─── 独立网络规则：管理端 ↔ 注入侧（FLEX 面板）双向通信 ─────────────────────
// 注入侧在目标 App 沙盒里写不了共享文件，只能把网络规则写进自己的容器镜像并广播
// Pending 通知；管理 App 收到后导入容器镜像并合并回共享文件，再广播 Changed 让
// 注入侧热重载。管理 App 自己写盘触发的 Changed 通知按时间窗忽略，避免重复扫描。
static BOOL FLEXingManagerNetworkSyncScheduled = NO;
static BOOL FLEXingManagerNetworkSyncPending = NO;

/// 串行队列：导入会扫描全部容器镜像并写共享文件，并发导入会各自读到过期基准时间互相覆盖。
static dispatch_queue_t FLEXingManagerNetworkSyncQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.roothide.flexpatch.manager.networkrules.sync", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void FLEXingManagerSyncNetworkRulesFromContainers(void) {
    FLEXingManagerNetworkSyncScheduled = YES;
    FLEXingManagerNetworkSyncPending = NO;
    dispatch_async(FLEXingManagerNetworkSyncQueue(), ^{
        [FLEXingNetworkRuleStore importPendingRulesFromContainers];
        [[FLEXingNetworkRuleStore sharedStore] reloadFromDisk];
        dispatch_async(dispatch_get_main_queue(), ^{
            // 整轮导入彻底结束后才解除排队标记，扫描期间到达的新通知不会丢。
            FLEXingManagerNetworkSyncScheduled = NO;
            [[NSNotificationCenter defaultCenter]
                postNotificationName:FLEXingNetworkRuleStoreDidChangeNotification object:nil];
            if (FLEXingManagerNetworkSyncPending) {
                FLEXingManagerNetworkSyncPending = NO;
                FLEXingManagerSyncNetworkRulesFromContainers();
            }
        });
    });
}

static void FLEXingManagerNetworkRulesChangedCallback(CFNotificationCenterRef center,
                                                      void *observer,
                                                      CFStringRef name,
                                                      const void *object,
                                                      CFDictionaryRef userInfo) {
    NSString *note = name ? (__bridge NSString *)name : @"";
    BOOL isPending = [note isEqualToString:FLEXingNetworkRulesPendingNotification];
    if (!isPending) {
        // 自己的写盘回声：store 写盘后已经发过本地通知，不再重复扫描容器。
        CFTimeInterval sinceLocalWrite = CFAbsoluteTimeGetCurrent() - [FLEXingNetworkRuleStore lastLocalWriteTime];
        if (sinceLocalWrite >= 0 && sinceLocalWrite < 1.2) return;
    }
    if (FLEXingManagerNetworkSyncScheduled) {
        // 正在导入 / 等待防抖：记下来，等这一轮结束后立刻再导入一次，避免丢掉注入侧的新镜像。
        FLEXingManagerNetworkSyncPending = YES;
        return;
    }
    FLEXingManagerNetworkSyncScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FLEXingManagerSyncNetworkRulesFromContainers();
    });
}

// 未捕获异常的落盘：管理 App 里「分享面板点『更多』闪退」这类现场，系统只会给一段
// 崩溃日志，用户很难捞。这里把异常名 / reason / 前几帧调用栈写进启动 trace，
// 便于后续排查。
static void FLEXingManagerUncaughtExceptionHandler(NSException *exception) {
    NSArray<NSString *> *symbols = exception.callStackSymbols ?: @[];
    NSUInteger frameLimit = MIN(symbols.count, (NSUInteger)12);
    NSString *stack = [[symbols subarrayWithRange:NSMakeRange(0, frameLimit)]
                       componentsJoinedByString:@" ⏎ "];
    FLEXingTraceLaunch(@"crash.exception",
                       [NSString stringWithFormat:@"name=%@ reason=%@ stack=%@",
                        exception.name ?: @"", exception.reason ?: @"", stack ?: @""]);
}

@implementation FLEXingAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    NSSetUncaughtExceptionHandler(&FLEXingManagerUncaughtExceptionHandler);

    // 分享面板「更多」闪退的定点修复：本进程拿不到 Metal 设备（IOServiceOpen
    // 开 IOAccelDevice 返回 kIOReturnNotPermitted → CoreImage 回退 EAGL →
    // CI::GLContext 里调空指针）时，让 CIContext 改走软件渲染。
    // 必须在任何 CoreImage / MobileIcons 图标合成之前装好，故放在建窗口之前。
    FLEXingInstallCIContextGuard();

    FLEXingTraceLaunch(@"manager.launch",
                       [NSString stringWithFormat:@"bundle=%@ version=%@",
                        NSBundle.mainBundle.bundleIdentifier ?: @"",
                        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @""]);

    // P7 路径一致性：FLEXingManager 不硬链 libroothide（否则 dyld 启动崩溃），
    // 改由 FLEXingResolveRootPath 运行时解析 jbroot，与注入侧读写同一份规则。
    // 设置项已合并进本 App：根控制器为四页 Tab（首页 / 测试台 / 导入导出 / 设置）。
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    // 与列表页底色一致，避免启动屏结束到首帧之间闪一下白屏。
    self.window.backgroundColor = FLEXingDSColorBackground();
    self.window.rootViewController = [[FLEXingTabBarController alloc] init];
    [self.window makeKeyAndVisible];

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)(self),
                                    FLEXingManagerRulesChangedCallback,
                                    (__bridge CFStringRef)FLEXingRulesChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    // 网络规则双向通信：注入侧（FLEX 面板）写容器镜像后广播 Pending / Changed，
    // 管理 App 立即导入合并并刷新页面；管理 App 自己写盘的 Changed 回声按时间窗忽略。
    for (NSString *note in @[FLEXingNetworkRulesChangedNotification, FLEXingNetworkRulesPendingNotification]) {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)(self),
                                        FLEXingManagerNetworkRulesChangedCallback,
                                        (__bridge CFStringRef)note,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }

    // 先建立共享规则文件：目标 App 容器受沙盒保护读不了，只能靠这份文件同步。
    // 候选路径已按进程缓存，这里只剩几次 stat，开销可忽略。
    [FLEXingRuleStore prepareSharedRuleStorage];

    // 首帧之后再做重任务：蜂窝权限的同步 XPC、规则导入 / 诊断 dump、内置包对齐、
    // 网络规则与记忆同步、应用枚举都会占用主线程或磁盘 IO，放在首帧前会直接拉长
    // 开屏白屏。推迟到首帧渲染完成后再统一启动。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FLEXingManagerLaunchTasksCompleted = YES;
        // 外部导入收件箱与 Files 文件夹投放目录；恢复上次未消费的投递。
        [[FLEXingImportCoordinator sharedCoordinator] prepareImportDirectories];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
            FLEXingImportInboxCleanup(7 * 24 * 60 * 60);
        });
        // 冷启动时「系统拷进 Documents/Inbox 但没回调 openURL」的兜底扫描。
        [[FLEXingImportCoordinator sharedCoordinator] scanFallbackInboxes];
        // 只注册图标变化通知；首轮图标同步由首页刷新统一完成，避免主线程提前读规则。
        [FLEXingAppIconLoader startManagingSelectedApplicationIcons];
        // 独立网络规则订阅：启动到期检查定时器并监听回前台（手动更新入口在订阅管理页）。
        // start 内部会把蜂窝权限登记再推迟到首帧之后，避免主线程同步 XPC。
        [[FLEXingManagerNetworkSubscriptionManager sharedManager] start];
        // 内置智能扩展包自动安装 / 对齐版本（免手动导入，后台执行不拖慢首屏）。
        FLEXingManagerAutoSyncBuiltInPacks();
        // 容器导入 / 诊断 dump 都可能扫全部 App 容器，后台执行。
        FLEXingManagerSyncRulesFromContainers();
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [FLEXingRuleStore diagnosticDump];
        });
        // 启动时把各 App 容器里由 FLEX 面板添加的网络规则镜像并入共享文件。
        FLEXingManagerSyncNetworkRulesFromContainers();
        FLEXingManagerSyncAdMemoryPublicLibrary();
        // 应用枚举要遍历多个 bundle 目录，首次较慢；后台预热缓存，用户点「+」时通常已命中。
        // 同时把本机实际枚举到的系统应用写进注入过滤器，补齐静态列表漏掉的机型/系统版本内置应用。
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [FLEXingAppEnumerator syncSystemAppInjectionFilter];
            [FLEXingAppEnumerator installedApplications];
        });
        // 蜂窝数据 / WLAN 权限（越狱 App 专用补全）：等权限登记完成后再触发系统授权询问。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [FLEXingNetworkPermission requestSystemAuthorizationPrompt];
        });
    });

    // 「用 FLEXing 打开」/ flexing:// 路由冷启动：URL 从 launchOptions 进来
    // （此时不会回调 application:openURL:options:）。文件 URL 先同步复制进收件箱，
    // 界面切页与自动判定统一交给 FLEXingImportCoordinator 在首帧后执行。
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:NSURL.class]) {
        FLEXingTraceLaunch(@"manager.import.probe.launch",
            [NSString stringWithFormat:@"url=%@ keys=%@",
             launchURL.absoluteString ?: @"(nil)",
             [launchOptions.allKeys componentsJoinedByString:@","] ?: @""]);
        if (launchURL.isFileURL) {
            [[FLEXingImportCoordinator sharedCoordinator] enqueueFileURL:launchURL source:@"launch-file"];
        } else if ([launchURL.scheme.lowercaseString isEqualToString:@"flexing"]) {
            if (![[FLEXingImportCoordinator sharedCoordinator] handleFlexingURL:launchURL]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self openRouteURL:launchURL];
                });
            }
        }
    }
    return YES;
}

#pragma mark - flexing:// 路由

- (void)applicationDidBecomeActive:(UIApplication *)application {
    // 冷启动时本回调早于首帧后的启动任务触发：同步与权限登记都交给启动任务统一做，
    // 避免首帧前重复扫描容器 / 同步 XPC。
    if (!FLEXingManagerLaunchTasksCompleted) return;
    // 目标 App 在后台学习的新记忆，回到管理 App 时汇总进公共资料库。
    FLEXingManagerSyncAdMemoryPublicLibrary();
    // 目标 App 里 FLEX 面板添加的网络规则可能落在后台期间，回前台补一次导入。
    FLEXingManagerSyncNetworkRulesFromContainers();
    // 回前台刷新蜂窝数据策略记录（用户在系统设置里改过权限后能及时同步）。
    // 推迟到转场之后再执行，避免主线程同步 XPC 卡住界面。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [FLEXingNetworkPermission registerAppForCellularUsagePolicy];
    });
    // 回前台兜底扫描 Documents/Inbox 与 Documents/Import，并推进外部导入队列。
    [[FLEXingImportCoordinator sharedCoordinator] scanFallbackInboxes];
    [[FLEXingImportCoordinator sharedCoordinator] noteUIReady];
}

- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    FLEXingTraceLaunch(@"manager.import.probe.openurl",
        [NSString stringWithFormat:@"url=%@ isFile=%@ inPlace=%@",
         url.absoluteString ?: @"(nil)", url.isFileURL ? @"YES" : @"NO",
         options[UIApplicationOpenURLOptionsOpenInPlaceKey] ?: @"-"]);
    if (url.isFileURL) {
        [[FLEXingImportCoordinator sharedCoordinator] enqueueFileURL:url source:@"open-url"];
        return YES;
    }
    if ([url.scheme.lowercaseString isEqualToString:@"flexing"]) {
        if ([[FLEXingImportCoordinator sharedCoordinator] handleFlexingURL:url]) return YES;
        [self openRouteURL:url];
        return YES;
    }
    return NO;
}

/// flexing://network / flexing://subscriptions / flexing://test → 导入导出页内对应功能页。
- (void)openRouteURL:(NSURL *)url {
    if (![url.scheme.lowercaseString isEqualToString:@"flexing"]) return;
    UIViewController *root = self.window.rootViewController;
    if (![root isKindOfClass:FLEXingTabBarController.class]) return;
    FLEXingTabBarController *tabBar = (FLEXingTabBarController *)root;
    void (^begin)(void) = ^{
        UIViewController *presented = tabBar.presentedViewController;
        if (presented) {
            [presented dismissViewControllerAnimated:NO completion:^{
                [tabBar openRoute:url.host.lowercaseString];
            }];
            return;
        }
        [tabBar openRoute:url.host.lowercaseString];
    };
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        begin();
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), begin);
    }
}

@end
