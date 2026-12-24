//
//  FLEXingAppDelegate.m
//  FLEXingManager
//

#import "FLEXingAppDelegate.h"
#import "FLEXingDesignSystem.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingTabBarController.h"
#import "FLEXingCIContextGuard.h"
#import "FLEXingNetworkSubscriptionManager.h"
#import "FLEXingNetworkPermission.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Shared/FLEXingAdMemory.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingShareInbox.h"

// 注入侧把规则写进目标 App 自己的沙盒后只会发 Darwin 通知；本 App 收到就立即导入，
// 有新增时再广播 App 内通知，让首页 / 测试台 / App 详情页自动刷新（无需手动下拉）。
// 本进程写盘 → Darwin 通知 → 再次导入，会形成自激回路：导入读到的容器镜像比刚写的
// 共享文件旧，容易把启停改回旧值。用一个短时间窗识别「自己写的回声」。
static BOOL FLEXingManagerSyncDeferred = NO;

/// 最近一次「用 FLEXing 打开」外部文件的交付时间（与分享收件箱自动导入互斥）。
static CFAbsoluteTime gFLEXingLastOpenFileDeliveryTime = 0;

static void FLEXingManagerSyncRulesFromContainers(void) {
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    }];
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

@interface FLEXingAppDelegate ()
- (void)deliverImportedFileURL:(NSURL *)url attempt:(NSInteger)attempt;
- (void)scanInboxForImportedFiles;
@end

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

    // 独立网络规则订阅：启动到期检查定时器并监听回前台（手动更新入口在订阅管理页）。
    [[FLEXingManagerNetworkSubscriptionManager sharedManager] start];

    // 蜂窝数据 / WLAN 权限（越狱 App 专用补全）：dpkg 安装的 App 不走 App Store 流程，
    // 系统可能不会自动在「设置 → 蜂窝网络 / WLAN」里登记 FLEXing，蜂窝下订阅更新会报
    // “A data connection is not currently allowed.”。启动时监听授权状态、主动让
    // CommCenter 建立数据允许策略记录，并在首帧后触发一次系统授权询问。
    [[FLEXingNetworkPermission sharedPermission] startMonitoring];
    [FLEXingNetworkPermission registerAppForCellularUsagePolicy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [FLEXingNetworkPermission requestSystemAuthorizationPrompt];
    });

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
    [FLEXingRuleStore prepareSharedRuleStorage];

    // 启动即 dump，便于和注入侧日志对比定位规则落点。
    // 容器导入与诊断 dump 都可能扫全部 App 容器，放到首帧之后的后台执行，避免拖慢启动。
    void (^registerRuleBundles)(void) = ^{
        NSArray<FLEXingRule *> *localRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
        NSMutableArray<NSString *> *ruleBundles = [NSMutableArray array];
        for (FLEXingRule *rule in localRules) {
            NSString *bundleID = rule.bundleIdentifier ?: @"";
            if (bundleID.length && ![ruleBundles containsObject:bundleID]) {
                [ruleBundles addObject:bundleID];
            }
        }
        FLEXingRegisterBundlesForPatches(ruleBundles);
    };

    // 1.7.28：注入侧从「默认放行」改成「必须显式授权」。这里做一次性兼容迁移，
    // 把「有规则但 Applications 里没有条目」的 App 补登记为显式授权，
    // 保证升级后用户已有的规则不会突然失效。只补不覆盖，首页另有兜底。
    registerRuleBundles();
    [FLEXingRuleStore syncRulesInBackgroundWithCompletion:^(NSUInteger imported) {
        if (imported > 0) registerRuleBundles();
        CFNotificationCenterPostNotification(CFNotificationCenterGetLocalCenter(),
                                             (__bridge CFStringRef)FLEXingManagerRulesDidSyncNotification,
                                             NULL, NULL, YES);
    }];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [FLEXingRuleStore diagnosticDump];
    });
    // 启动时把各 App 容器里由 FLEX 面板添加的网络规则镜像并入共享文件。
    FLEXingManagerSyncNetworkRulesFromContainers();
    FLEXingManagerSyncAdMemoryPublicLibrary();

    // 应用枚举要遍历多个 bundle 目录，首次较慢。启动后在后台预热缓存，
    // 用户点「+」进入应用列表时通常已可直接命中，不再等待扫描。
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [FLEXingAppEnumerator installedApplications];
    });

    // 「用 FLEXing 打开」冷启动：文件 URL / flexing:// 路由从 launchOptions 进来
    // （此时不会回调 application:openURL:options:）。等首帧布局完成后再处理，
    // 避免根控制器还没建好。
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:NSURL.class] && launchURL.isFileURL) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self openImportedFileURL:launchURL];
        });
    } else if ([launchURL isKindOfClass:NSURL.class] &&
               [launchURL.scheme.lowercaseString isEqualToString:@"flexing"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self openRouteURL:launchURL];
        });
    }
    return YES;
}

#pragma mark - 「用 FLEXing 打开」文件 / flexing:// 路由

- (void)applicationDidBecomeActive:(UIApplication *)application {
    // 兜底：「打开方式 → FLEXing」若系统已把文件复制进容器 Documents/Inbox 却没有回调
    // openURL（部分系统版本 / 从文件 App 共享面板进入时会这样），回前台时扫一次收件箱。
    [self scanInboxForImportedFiles];
    // 分享扩展（分享 → FLEXing）保存的内容：打开管理端自动进导入预览，不用再去收件箱里找。
    [self autoImportPendingShareInboxItem];
    // 目标 App 在后台学习的新记忆，回到管理 App 时汇总进公共资料库。
    FLEXingManagerSyncAdMemoryPublicLibrary();
    // 目标 App 里 FLEX 面板添加的网络规则可能落在后台期间，回前台补一次导入。
    FLEXingManagerSyncNetworkRulesFromContainers();
    // 回前台顺手刷新一次蜂窝数据策略记录（用户在系统设置里改过权限后能及时同步）。
    [FLEXingNetworkPermission registerAppForCellularUsagePolicy];
}

- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (url.isFileURL) {
        [self openImportedFileURL:url];
        return YES;
    }
    if ([url.scheme.lowercaseString isEqualToString:@"flexing"]) {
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

/// 扫描 Documents/Inbox：系统「打开方式 / 共享到 App」会把文件拷到这里。
/// 与 openURL 回调共用 openImportedFileURL: 的 2 秒同路径去重，避免一次打开触发两遍导入。
- (void)scanInboxForImportedFiles {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length == 0) return;
    NSString *inbox = [docs stringByAppendingPathComponent:@"Inbox"];
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:inbox error:nil];
    if (names.count == 0) return;
    NSMutableArray<NSString *> *sorted = [names mutableCopy];
    [sorted sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *da = [[NSFileManager defaultManager] attributesOfItemAtPath:[inbox stringByAppendingPathComponent:a] error:nil][NSFileModificationDate];
        NSDate *db = [[NSFileManager defaultManager] attributesOfItemAtPath:[inbox stringByAppendingPathComponent:b] error:nil][NSFileModificationDate];
        return [da compare:db ?: NSDate.distantPast];
    }];
    FLEXingTraceLaunch(@"manager.inbox.scan",
                       [NSString stringWithFormat:@"count=%lu files=%@",
                        (unsigned long)sorted.count, [sorted componentsJoinedByString:@","]]);
    for (NSString *name in sorted) {
        if ([name hasPrefix:@"."]) continue;
        NSURL *url = [NSURL fileURLWithPath:[inbox stringByAppendingPathComponent:name]];
        [self openImportedFileURL:url];
    }
}

/// 分享扩展保存到收件箱的文件：打开管理端时自动接住最新一条并弹出导入预览。
/// 与「用 FLEXing 打开」（Documents/Inbox / openURL）互斥：3 秒内刚交付过外部文件时
/// 不再自动弹分享收件箱，避免一次操作推出两层预览。
- (void)autoImportPendingShareInboxItem {
    // 3 秒内刚交付过外部文件（openURL / Documents/Inbox）时不再自动弹分享收件箱，
    // 避免一次操作推出两层预览。
    if (CFAbsoluteTimeGetCurrent() - gFLEXingLastOpenFileDeliveryTime < 3.0) return;

    NSArray<NSDictionary *> *items = FLEXingShareInboxItems();
    if (items.count == 0) return;
    NSString *path = [items.firstObject[@"path"] isKindOfClass:NSString.class] ? items.firstObject[@"path"] : nil;
    if (path.length == 0) return;
    NSString *extension = path.pathExtension.lowercaseString;
    BOOL importable = [extension isEqualToString:@"json"]
                   || [extension isEqualToString:@"gz"]
                   || [extension isEqualToString:@"plist"]
                   || [extension isEqualToString:@"txt"];
    if (!importable) return;

    // 与 FLEXingDataViewController 用同一去重键：同一条文件只自动弹一次。
    // 这里只做预检，真正写入标记在 DataViewController 里（避免这里先标记后对方跳过导入）。
    static NSString * const autoPromptedPathKey = @"FLEXingShareInboxLastAutoImportPath";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([[defaults stringForKey:autoPromptedPathKey] isEqualToString:path]) return;

    FLEXingTraceLaunch(@"manager.shareinbox.auto",
                       [NSString stringWithFormat:@"name=%@", path.lastPathComponent ?: @""]);
    __weak typeof(self) weakSelf = self;
    // 等激活转场结束再切页推预览，避免布局中间态。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *root = weakSelf.window.rootViewController;
        if ([root isKindOfClass:FLEXingTabBarController.class]) {
            [(FLEXingTabBarController *)root openShareInboxAutoImport];
        }
    });
}

/// 文件默认进「导入导出」页的文件导入链路（解析 → 预览 → 勾选写入），
/// 而不是让用户再去分享收件箱里手动找。
- (void)openImportedFileURL:(NSURL *)url {
    if (!url.isFileURL) return;
    gFLEXingLastOpenFileDeliveryTime = CFAbsoluteTimeGetCurrent();

    // 冷启动时同一个文件可能既出现在 launchOptions 又回调 openURL，
    // 用短时间窗去重，避免一次打开推出两层导入预览。
    static NSString *lastPath = nil;
    static CFAbsoluteTime lastTime = 0;
    NSString *path = url.path ?: @"";
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (path.length && [path isEqualToString:lastPath] && now - lastTime < 2.0) return;
    lastPath = path;
    lastTime = now;

    FLEXingTraceLaunch(@"manager.openfile.received",
                       [NSString stringWithFormat:@"name=%@ state=%ld path=%@",
                        url.lastPathComponent ?: @"", (long)UIApplication.sharedApplication.applicationState, path]);
    [self deliverImportedFileURL:url attempt:0];
}

/// 冷启动 / 转场期间窗口根控制器可能还没就绪：以前直接 return 会导致「打开文件完全没反应」，
/// 这里短间隔重试若干次，仍不就绪才放弃并写 trace 便于诊断。
- (void)deliverImportedFileURL:(NSURL *)url attempt:(NSInteger)attempt {
    UIViewController *root = self.window.rootViewController;
    if (![root isKindOfClass:FLEXingTabBarController.class]) {
        if (attempt < 20) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self deliverImportedFileURL:url attempt:attempt + 1];
            });
        } else {
            FLEXingTraceLaunch(@"manager.openfile.root-not-ready", url.lastPathComponent ?: @"");
        }
        return;
    }
    FLEXingTabBarController *tabBar = (FLEXingTabBarController *)root;

    void (^beginImport)(void) = ^{
        // 有弹窗时先收起，否则预览页会推在被遮挡的导航栈里，看起来像「没反应」。
        UIViewController *presented = tabBar.presentedViewController;
        if (presented) {
            [presented dismissViewControllerAnimated:NO completion:^{
                [tabBar openImportForFileURL:url];
            }];
            return;
        }
        [tabBar openImportForFileURL:url];
    };

    // 冷启动 / 从后台唤起时先等激活转场结束再切页推预览，避免布局中间态。
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        beginImport();
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), beginImport);
    }
}

@end
