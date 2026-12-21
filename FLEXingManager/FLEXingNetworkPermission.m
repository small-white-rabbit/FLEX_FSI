//
//  FLEXingNetworkPermission.m
//  FLEXingManager
//

#import "FLEXingNetworkPermission.h"
#import "../Shared/FLEXingConfig.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>

NSString * const FLEXingNetworkPermissionDidChangeNotification =
    @"com.roothide.flexpatch.networkpermissionchanged";

/// 本 App 的 Bundle ID：_CTServerConnectionSetCellularUsagePolicy 的 bundleID 参数必须用
/// 字面量 NSString（实测动态拼出来的字符串在 XPC 序列化时会失败，CommCenter 不更新策略），
/// 所以这里写死常量而不是读 NSBundle。
static NSString * const FLEXingManagerBundleIDLiteral = @"com.github.devnoname120.flexing.manager";

/// dlopen 结果进程内缓存：框架已随进程加载（不 dlclose，避免异步 XPC 回调悬空），
/// 没必要每次刷新权限都重新 dlopen / dlsym。
static void *FLEXingNetworkPermissionCoreTelephonyHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY);
    });
    return handle;
}

static void *FLEXingNetworkPermissionFTServicesHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/FTServices.framework/FTServices", RTLD_LAZY);
    });
    return handle;
}

@interface FLEXingNetworkPermission ()
@property (nonatomic, strong, nullable) CTCellularData *cellularData;
@property (nonatomic, assign, readwrite) CTCellularDataRestrictedState restrictedState;
@property (nonatomic, assign) BOOL monitoring;
- (void)refreshStateFromCellularData;
@end

@implementation FLEXingNetworkPermission

+ (instancetype)sharedPermission {
    static FLEXingNetworkPermission *permission;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ permission = [FLEXingNetworkPermission new]; });
    return permission;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _restrictedState = kCTCellularDataRestrictedStateUnknown;
    }
    return self;
}

#pragma mark - 状态监听

- (void)startMonitoring {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self startMonitoring]; });
        return;
    }
    if (self.monitoring && self.cellularData) {
        [self refreshStateFromCellularData];
        return;
    }
    self.monitoring = YES;

    // 创建 CTCellularData 实例本身就会让系统开始跟踪本 App 的蜂窝数据权限；
    // 首次调用时系统会走「是否允许 FLEXing 使用数据？」的授权流程。
    CTCellularData *data = [[CTCellularData alloc] init];
    self.cellularData = data;
    __weak typeof(self) weakSelf = self;
    data.cellularDataRestrictionDidUpdateNotifier = ^(CTCellularDataRestrictedState state) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            CTCellularDataRestrictedState resolved = state;
            if (resolved == kCTCellularDataRestrictedStateUnknown) {
                resolved = strongSelf.cellularData.restrictedState;
            }
            [strongSelf applyRestrictedState:resolved];
        });
    };
    [self refreshStateFromCellularData];
}

- (void)refreshStateFromCellularData {
    CTCellularData *data = self.cellularData;
    if (!data) return;
    [self applyRestrictedState:data.restrictedState];
}

- (void)applyRestrictedState:(CTCellularDataRestrictedState)state {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self applyRestrictedState:state]; });
        return;
    }
    if (self.restrictedState == state) return;
    self.restrictedState = state;
    FLEXingTraceLaunch(@"netperm.state", [self statusText]);
    [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingNetworkPermissionDidChangeNotification
                                                        object:self];
}

- (BOOL)isRestricted {
    return self.restrictedState == kCTCellularDataRestricted;
}

- (NSString *)statusText {
    switch (self.restrictedState) {
        case kCTCellularDataNotRestricted:
            return @"已允许（WLAN 与蜂窝网络）";
        case kCTCellularDataRestricted:
            return @"受限（仅 WLAN 或已关闭）";
        case kCTCellularDataRestrictedStateUnknown:
        default:
            return @"尚未授权";
    }
}

- (NSString *)detailText {
    switch (self.restrictedState) {
        case kCTCellularDataNotRestricted:
            return @"FLEXing 可以使用 WLAN 与蜂窝数据，可在系统「设置 → 蜂窝网络」里随时调整。";
        case kCTCellularDataRestricted:
            return @"系统当前不允许 FLEXing 使用蜂窝数据。请到「设置 → 蜂窝网络 → 使用 WLAN 与蜂窝网络的 App」把 FLEXing 设为「WLAN 与蜂窝网络」；列表里没有 FLEXing 时先点「刷新网络权限」。";
        case kCTCellularDataRestrictedStateUnknown:
        default:
            return @"系统还没返回蜂窝数据权限状态。首次联网时请在「允许 FLEXing 使用数据？」弹窗里选择允许；没弹窗就点「刷新网络权限」。";
    }
}

#pragma mark - CommCenter 策略登记

+ (void)registerAppForCellularUsagePolicy {
    void (^work)(void) = ^{
        void *handle = FLEXingNetworkPermissionCoreTelephonyHandle();
        if (!handle) {
            FLEXingTraceLaunch(@"netperm.register", @"dlopen CoreTelephony failed");
            return;
        }
        typedef CFTypeRef (*FLEXingCreateConnectionFn)(CFAllocatorRef, NSString *, dispatch_queue_t, void *);
        typedef int (*FLEXingSetPolicyFn)(CFTypeRef, NSString *, NSDictionary *);
        FLEXingCreateConnectionFn createConnection =
            (FLEXingCreateConnectionFn)dlsym(handle, "_CTServerConnectionCreateOnTargetQueue");
        FLEXingSetPolicyFn setPolicy =
            (FLEXingSetPolicyFn)dlsym(handle, "_CTServerConnectionSetCellularUsagePolicy");
        if (!createConnection || !setPolicy) {
            FLEXingTraceLaunch(@"netperm.register", @"dlsym CoreTelephony symbols missing");
            return;
        }

        // 以系统「设置」的身份创建连接（与 PreferencesUI 修改 App 网络权限走同一条 XPC）；
        // 连接名与 bundleID 都必须是字面量 NSString。
        CFTypeRef connection = createConnection(kCFAllocatorDefault,
                                                @"com.apple.Preferences",
                                                dispatch_get_main_queue(),
                                                NULL);
        if (!connection) {
            FLEXingTraceLaunch(@"netperm.register", @"connection create failed");
            return;
        }
        NSDictionary *policy = @{@"kCTCellularUsagePolicyDataAllowed": @YES};
        int result = setPolicy(connection, FLEXingManagerBundleIDLiteral, policy);
        CFRelease(connection);
        FLEXingTraceLaunch(@"netperm.register",
            [NSString stringWithFormat:@"policy result=%d", result]);
        // 不 dlclose：CoreTelephony 已随进程加载，避免正在进行的 XPC 回调悬空。
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

+ (void)requestSystemAuthorizationPrompt {
    void (^work)(void) = ^{
        void *handle = FLEXingNetworkPermissionFTServicesHandle();
        if (!handle) return;
        Class networkSupportClass = NSClassFromString(@"FTNetworkSupport");
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if (!networkSupportClass || ![networkSupportClass respondsToSelector:sharedSel]) return;
        id (*sharedIMP)(id, SEL) = (id (*)(id, SEL))[networkSupportClass methodForSelector:sharedSel];
        id support = sharedIMP(networkSupportClass, sharedSel);
        SEL reachableSel = NSSelectorFromString(@"dataActiveAndReachable");
        if (!support || ![support respondsToSelector:reachableSel]) return;
        // 权限未确定时，这次调用会触发系统「允许 FLEXing 使用数据？」弹窗；
        // 已确定时只是查一下可达性，不会有副作用。
        BOOL (*reachableIMP)(id, SEL) = (BOOL (*)(id, SEL))[support methodForSelector:reachableSel];
        reachableIMP(support, reachableSel);
        FLEXingTraceLaunch(@"netperm.prompt", @"requested");
        // 不 dlclose：dataActiveAndReachable 内部有异步 XPC，立即卸载会让回调悬空。
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

+ (void)refreshNetworkPermission {
    [self registerAppForCellularUsagePolicy];
    [self requestSystemAuthorizationPrompt];
    FLEXingNetworkPermission *permission = [self sharedPermission];
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [permission startMonitoring];
            [permission refreshStateFromCellularData];
        });
        return;
    }
    [permission startMonitoring];
    [permission refreshStateFromCellularData];
}

#pragma mark - 跳系统设置

+ (void)openSettingsURLString:(NSString *)urlString {
    NSURL *url = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    UIApplication *app = UIApplication.sharedApplication;
    if (url && [app canOpenURL:url]) {
        [app openURL:url options:@{} completionHandler:^(BOOL success) {
            if (success) return;
            dispatch_async(dispatch_get_main_queue(), ^{ [self openAppSettingsFallback]; });
        }];
        return;
    }
    [self openAppSettingsFallback];
}

+ (void)openAppSettingsFallback {
    NSURL *url = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
    if (!url) return;
    UIApplication *app = UIApplication.sharedApplication;
    [app openURL:url options:@{} completionHandler:nil];
}

+ (void)openCellularSettings {
    [self openSettingsURLString:@"App-Prefs:root=CELLULAR"];
}

+ (void)openWiFiSettings {
    [self openSettingsURLString:@"App-Prefs:root=WIFI"];
}

#pragma mark - 错误提示

+ (BOOL)isDataConnectionDeniedError:(NSError *)error {
    if (![error isKindOfClass:NSError.class]) return NO;
    if (error.code == NSURLErrorNotConnectedToInternet) return YES;
    NSString *lower = (error.localizedDescription ?: @"").lowercaseString;
    return [lower containsString:@"data connection"] ||
           [lower containsString:@"not currently allowed"];
}

+ (NSString *)actionableMessageForNetworkError:(NSError *)error {
    if (![error isKindOfClass:NSError.class]) return @"网络请求失败";
    NSString *description = error.localizedDescription ?: @"网络请求失败";
    if (![self isDataConnectionDeniedError:error]) return description;

    CTCellularDataRestrictedState state = [self sharedPermission].restrictedState;
    if (state == kCTCellularDataRestricted) {
        return @"系统当前禁止 FLEXing 使用蜂窝数据（仅 WLAN 或已关闭）。请到「设置 → 蜂窝网络 → 使用 WLAN 与蜂窝网络的 App」把 FLEXing 设为「WLAN 与蜂窝网络」；列表里找不到 FLEXing 时，请先到 FLEXing「设置 → 网络权限」点「刷新网络权限」。";
    }
    if (state == kCTCellularDataRestrictedStateUnknown) {
        return @"系统尚未授予 FLEXing 蜂窝数据权限：请在「允许 FLEXing 使用数据？」弹窗中选择允许；没有弹窗时，请到 FLEXing「设置 → 网络权限」点「刷新网络权限」，再确认「设置 → 蜂窝网络」里已出现 FLEXing。";
    }
    return @"当前无法连接网络：请检查 Wi-Fi / 蜂窝数据是否开启，并确认系统「设置 → 蜂窝网络」里 FLEXing 的蜂窝数据没有被关闭。";
}

@end
