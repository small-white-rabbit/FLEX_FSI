//
//  FLEXingAdSDKPresets.m
//  FlexPatch — 广告 SDK 运行时集成指纹
//
//  只扫描当前进程的 SDK 类 / Framework 集成指纹，不包含任何 per-SDK selector Hook 预设。
//

#import "FLEXingAdSDKPresets.h"
#import "FLEXingAdLoadSpecs.h"
#import "../Shared/FLEXingExternalAdLexicon.h"
#import "../Shared/FLEXingPackManager.h"
#import <objc/runtime.h>
#import <mach-o/dyld.h>

// ─── SDK 分组表（类名前缀 + 镜像关键词）─────────────────────────────────────

static NSArray<NSDictionary<NSString *, id> *> *FLEXingSDKGroups(void) {
    static NSArray *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        groups = @[
            @{@"sdkKey": @"admob", @"displayName": @"Google AdMob",
              @"classPrefixes": @[@"GAD"],
              @"frameworkHints": @[@"GoogleMobileAds"]},
            @{@"sdkKey": @"pangle", @"displayName": @"穿山甲 / Pangle",
              @"classPrefixes": @[@"BU", @"PAG", @"CSJ"],
              @"frameworkHints": @[@"BUAdSDK", @"Pangle", @"CSJAdSDK"]},
            @{@"sdkKey": @"gdt", @"displayName": @"优量汇",
              // 仅使用明确的 GDT / 腾讯广告类前缀，不匹配裸的 QAD / TGGDT 缩写。
              @"classPrefixes": @[@"GDT", @"QAD", @"Qad", @"TGGDT"],
              @"frameworkHints": @[@"GDTMobSDK"]},
            @{@"sdkKey": @"ks", @"displayName": @"快手",
              // 避免裸「KS」误命中 KSCrash / KSUserVip / KSChildrenLock 等非广告类。
              @"classPrefixes": @[@"KSAd", @"KSSplash", @"KSFeedAd", @"KSInterstitial",
                                  @"KSRewardedVideo", @"KSRewardVideo", @"KSNativeExpress",
                                  @"KSFullscreen", @"KSDrawAd", @"KSNativeAd", @"KSBannerAd"],
              @"frameworkHints": @[@"KSAdSDK", @"Kwai"]},
            @{@"sdkKey": @"baidu", @"displayName": @"百度",
              // 仅收录精确百度广告 SDK 前缀；不使用裸 BD，避免误命中普通业务类。
              @"classPrefixes": @[@"BaiduMob", @"BDM", @"BDNCAdvertise", @"BDNCSplashAdvertise",
                                  @"BDNCUIAdvertises", @"BDNCBUSplashAdvertise", @"BDNCPrologueAdvertise",
                                  @"BDNCMobileLeavesAdvertise", @"BDNCLastAdvertise",
                                  @"BDSplashAdapter", @"BDNativeAdapter", @"BDInterstitialAdapter",
                                  @"BDRewardVideoAdapter", @"BDFullVideoAdapter", @"BDSplashAdLoader",
                                  @"BDAdLoader"],
              @"frameworkHints": @[@"BaiduMobAdSDK"]},

            // ── 海外 / 聚合 ─────────────────────────────────────────────────
            @{@"sdkKey": @"applovin", @"displayName": @"AppLovin MAX",
              @"classPrefixes": @[@"ALSdk", @"MAAd", @"MAInterstitial", @"MARewarded",
                                  @"MAAdView", @"ALInterstitial", @"ALIncentivized"],
              @"frameworkHints": @[@"AppLovinSDK", @"AppLovin"]},
            @{@"sdkKey": @"facebook", @"displayName": @"Meta Audience Network",
              // 只用广告位类的精确前缀，避免命中 Facebook SDK 的 FBSDK* / FBAEM* 等非广告类。
              @"classPrefixes": @[@"FBAdView", @"FBInterstitialAd", @"FBNativeAd",
                                  @"FBRewardedVideoAd"],
              @"frameworkHints": @[@"FBAudienceNetwork"]},
            @{@"sdkKey": @"mintegral", @"displayName": @"Mintegral",
              @"classPrefixes": @[@"MTG"],
              @"frameworkHints": @[@"MintegralAdSDK", @"MTGSDK"]},
            @{@"sdkKey": @"sigmob", @"displayName": @"Sigmob",
              // Sigmob Wind 系列使用精确前缀，不用裸 Wind，避免命中 Window*。
              @"classPrefixes": @[@"Sigmob", @"WindAd", @"WindSplash", @"WindReward",
                                  @"WindInterstitial", @"WindNative", @"WindIntersititial", @"SMAd"],
              @"frameworkHints": @[@"SigmobAdSDK", @"Sigmob"]},
            @{@"sdkKey": @"unityads", @"displayName": @"Unity Ads",
              @"classPrefixes": @[@"UnityAds", @"UADS"],
              @"frameworkHints": @[@"UnityAds", @"UnityAdsSDK"]},
            @{@"sdkKey": @"ironsource", @"displayName": @"ironSource",
              @"classPrefixes": @[@"IronSource", @"ISInterstitial", @"ISRewardedVideo",
                                  @"ISBanner", @"ISNativeAd"],
              @"frameworkHints": @[@"IronSource", @"IronSourceSDK"]},
            @{@"sdkKey": @"chartboost", @"displayName": @"Chartboost",
              @"classPrefixes": @[@"CHB", @"Chartboost"],
              @"frameworkHints": @[@"Chartboost"]},
            @{@"sdkKey": @"inmobi", @"displayName": @"InMobi",
              @"classPrefixes": @[@"IMInterstitial", @"IMBanner", @"IMNative", @"InMobi"],
              @"frameworkHints": @[@"InMobi"]},
            @{@"sdkKey": @"vungle", @"displayName": @"Vungle / Liftoff",
              @"classPrefixes": @[@"Vungle"],
              @"frameworkHints": @[@"VungleSDK", @"Vungle"]},
            @{@"sdkKey": @"topon", @"displayName": @"TopOn",
              @"classPrefixes": @[@"ATInterstitial", @"ATRewarded", @"ATBanner",
                                  @"ATNative", @"ATAdManager"],
              @"frameworkHints": @[@"AnyThinkSDK", @"TopOn"]},
            @{@"sdkKey": @"gromore", @"displayName": @"穿山甲 GroMore",
              // GroMore 新版使用精确 GM* 前缀，不用裸 GM。
              @"classPrefixes": @[@"ABU", @"GMSplash", @"GMNativeExpress", @"GMReward",
                                  @"GMInterstitial", @"GMNativeAd", @"GMBannerAd"],
              @"frameworkHints": @[@"Ads-CN", @"ABUAdSDK"]},

            // ── 国内厂商 ────────────────────────────────────────────────────
            @{@"sdkKey": @"huawei", @"displayName": @"华为广告",
              @"classPrefixes": @[@"PPS", @"HwAds"],
              @"frameworkHints": @[@"HMSAds", @"HiAd"]},
            @{@"sdkKey": @"xiaomi", @"displayName": @"小米广告",
              @"classPrefixes": @[@"MiAd"],
              @"frameworkHints": @[@"MiAdSDK"]}
        ];
    });
    return groups;
}

// ─── 运行时类 / 镜像快照（镜像数变化或超时后刷新，不再 dispatch_once 永久只扫一次）──
// 原因：广告 SDK 常由广告模块按需 dlopen / 延迟加载 Framework；只在启动早期扫一次会漏掉
// 后续加载的 SDK 类，导致集成度误判为「未安装」。

static NSArray<NSString *> *gFLEXingRuntimeClassNames;
static NSDictionary<NSString *, NSString *> *gFLEXingImageByClassName;
static NSArray<NSString *> *gFLEXingBundleImagePaths;
static uint32_t gFLEXingSnapshotImageCount = 0;
static NSTimeInterval gFLEXingSnapshotTime = 0;
static NSLock *gFLEXingSnapshotLock = nil;

static void FLEXingLoadRuntimeSnapshot(void) {
    static dispatch_once_t lockOnce;
    dispatch_once(&lockOnce, ^{ gFLEXingSnapshotLock = [NSLock new]; });
    [gFLEXingSnapshotLock lock];
    uint32_t nowImageCount = _dyld_image_count();
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL stale = (gFLEXingRuntimeClassNames == nil) ||
                 (nowImageCount != gFLEXingSnapshotImageCount) ||
                 (now - gFLEXingSnapshotTime > 30.0);
    if (stale) {
        NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *images = [NSMutableDictionary dictionary];

        int capacity = objc_getClassList(NULL, 0);
        if (capacity > 0) {
            Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)capacity);
            if (classes) {
                int classCount = objc_getClassList(classes, capacity);
                if (classCount > capacity) classCount = capacity;
                for (int i = 0; i < classCount; i++) {
                    Class cls = classes[i];
                    if (!cls) continue;
                    const char *image = class_getImageName(cls);
                    if (!image) continue;
                    NSString *path = [NSString stringWithUTF8String:image];
                    if (!path) continue;
                    // 只看当前 App bundle（含内嵌 Frameworks）里的类。
                    if (bundlePath.length > 0 && ![path hasPrefix:bundlePath]) continue;
                    NSString *name = NSStringFromClass(cls);
                    if (name.length == 0) continue;
                    [names addObject:name];
                    images[name] = path;
                }
                free(classes);
            }
        }

        NSMutableOrderedSet<NSString *> *imagePaths = [NSMutableOrderedSet orderedSet];
        @try {
            uint32_t imageCount = _dyld_image_count();
            for (uint32_t i = 0; i < imageCount; i++) {
                const char *name = _dyld_get_image_name(i);
                if (!name) continue;
                NSString *path = [NSString stringWithUTF8String:name];
                if (path.length == 0) continue;
                if (bundlePath.length > 0 && ![path hasPrefix:bundlePath]) continue;
                [imagePaths addObject:path];
            }
        } @catch (NSException *exception) {
            // _dyld_* 在个别环境不可用；降级为仅类检测。
        }

        gFLEXingRuntimeClassNames = [names copy];
        gFLEXingImageByClassName = [images copy];
        gFLEXingBundleImagePaths = [imagePaths.array copy];
        gFLEXingSnapshotImageCount = nowImageCount;
        gFLEXingSnapshotTime = now;
    }
    [gFLEXingSnapshotLock unlock];
}

@implementation FLEXingAdSDKPresets

+ (nullable NSString *)sdkNameForClassName:(NSString *)className {
    if (className.length == 0) return nil;
    for (NSDictionary<NSString *, id> *group in FLEXingSDKGroups()) {
        for (NSString *prefix in group[@"classPrefixes"]) {
            if ([className hasPrefix:prefix]) return group[@"displayName"];
        }
    }
    NSString *packSDK = FLEXingPackSDKNameForClassName(className, NSBundle.mainBundle.bundleIdentifier);
    if (packSDK.length > 0) return packSDK;
    return FLEXingExternalLexiconIsKnownSDKClass(className) ? @"用户导入的 SDK 情报" : nil;
}

+ (NSArray<FLEXingSDKPresence *> *)detectPresencesForBundle:(NSString *)bundleID {
    FLEXingLoadRuntimeSnapshot();
    NSArray<NSString *> *runtimeClasses = nil;
    NSDictionary<NSString *, NSString *> *imageByClass = nil;
    NSArray<NSString *> *bundleImagePaths = nil;
    [gFLEXingSnapshotLock lock];
    runtimeClasses = [gFLEXingRuntimeClassNames copy] ?: @[];
    imageByClass = [gFLEXingImageByClassName copy] ?: @{};
    bundleImagePaths = [gFLEXingBundleImagePaths copy] ?: @[];
    [gFLEXingSnapshotLock unlock];

    NSMutableArray<FLEXingSDKPresence *> *result = [NSMutableArray array];

    for (NSDictionary<NSString *, id> *group in FLEXingSDKGroups()) {
        NSString *sdkKey = group[@"sdkKey"];
        NSArray<NSString *> *prefixes = group[@"classPrefixes"];
        NSArray<NSString *> *hints = group[@"frameworkHints"];

        NSMutableArray<NSString *> *matched = [NSMutableArray array];
        NSInteger classCount = 0;
        for (NSString *className in runtimeClasses) {
            BOOL hit = NO;
            for (NSString *prefix in prefixes) {
                if ([className hasPrefix:prefix]) { hit = YES; break; }
            }
            if (!hit) continue;
            classCount++;
            if (matched.count < 40) [matched addObject:className];
        }

        NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
        for (NSString *className in matched) {
            NSString *path = imageByClass[className];
            if (path.length > 0) [paths addObject:path];
        }
        BOOL frameworkHit = NO;
        for (NSString *path in bundleImagePaths) {
            for (NSString *hint in hints) {
                if ([path rangeOfString:hint].location != NSNotFound) {
                    [paths addObject:path];
                    frameworkHit = YES;
                    break;
                }
            }
        }

        FLEXingSDKConfidence confidence = FLEXingSDKConfidenceNone;
        if (classCount >= 2 && frameworkHit) {
            confidence = FLEXingSDKConfidenceStrong;
        } else if (classCount >= 2) {
            confidence = FLEXingSDKConfidenceMedium;
        } else if (classCount == 1) {
            confidence = FLEXingSDKConfidenceWeak;
        }

        FLEXingSDKPresence *presence = [FLEXingSDKPresence new];
        presence.sdkKey = sdkKey;
        presence.displayName = group[@"displayName"];
        presence.confidence = confidence;
        presence.matchedClasses = matched;
        presence.classCount = classCount;
        presence.frameworkPaths = paths.array;
        presence.isIntegrated = (confidence != FLEXingSDKConfidenceNone);

        // 第二类证据（只读）：该 SDK 的「加载方法 → 失败回调」指纹在场条数。
        // 不改变上面的集成度判定，只作为附加证据展示；未收录的 SDK 保持 0 / 空。
        NSUInteger loadSpecTotal = [FLEXingAdLoadSpecs specCountForSDKKey:sdkKey];
        presence.loadSpecCount = (NSInteger)loadSpecTotal;
        if (loadSpecTotal > 0) {
            NSArray<FLEXingAdLoadSpec *> *presentSpecs =
                [FLEXingAdLoadSpecs presentSpecsForSDKKey:sdkKey];
            presence.presentLoadSpecCount = (NSInteger)presentSpecs.count;
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (FLEXingAdLoadSpec *spec in presentSpecs) {
                if (lines.count >= 12) break;
                [lines addObject:[NSString stringWithFormat:@"%@ %@",
                                  spec.className, [spec displayLine]]];
            }
            presence.presentLoadSpecLines = lines;
        }
        [result addObject:presence];
    }

    // 智能扩展包提供的 SDK 画像：精确类 + 前缀 + Framework 镜像名三路并查（总开关开启的包，兼容旧索引 bundleOverrides）。
    NSArray<NSDictionary<NSString *, id> *> *packSDKGroups = FLEXingPackSDKGroupsForBundle(bundleID);
    for (NSDictionary<NSString *, id> *group in packSDKGroups) {
        NSString *name = group[@"displayName"];
        if (name.length == 0) continue;
        NSArray *prefixes = group[@"classPrefixes"] ?: @[];
        NSSet *exactSet = [NSSet setWithArray:group[@"exactClasses"] ?: @[]];
        NSArray *hints = group[@"frameworkHints"] ?: @[];

        NSMutableArray<NSString *> *matched = [NSMutableArray array];
        NSInteger classCount = 0;
        for (NSString *className in runtimeClasses) {
            BOOL hit = [exactSet containsObject:className];
            if (!hit) {
                for (NSString *prefix in prefixes) {
                    if ([className hasPrefix:prefix]) { hit = YES; break; }
                }
            }
            if (!hit) continue;
            classCount++;
            if (matched.count < 80) [matched addObject:className];
        }
        NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
        for (NSString *className in matched) {
            NSString *path = imageByClass[className];
            if (path.length > 0) [paths addObject:path];
        }
        BOOL frameworkHit = NO;
        for (NSString *path in bundleImagePaths) {
            for (NSString *hint in hints) {
                if ([path rangeOfString:hint].location != NSNotFound) {
                    [paths addObject:path];
                    frameworkHit = YES;
                    break;
                }
            }
        }
        if (classCount == 0 && !frameworkHit) continue; // 未集成的不占位展示

        FLEXingSDKConfidence confidence = FLEXingSDKConfidenceWeak;
        if ((classCount >= 2 && frameworkHit) || classCount >= 5) confidence = FLEXingSDKConfidenceStrong;
        else if (classCount >= 2 || (frameworkHit && classCount >= 1)) confidence = FLEXingSDKConfidenceMedium;

        FLEXingSDKPresence *presence = [FLEXingSDKPresence new];
        presence.sdkKey = [NSString stringWithFormat:@"pack.%@", group[@"sdkKey"] ?: @"custom"];
        presence.displayName = [NSString stringWithFormat:@"%@（扩展包）", name];
        presence.confidence = confidence;
        presence.matchedClasses = matched;
        presence.classCount = classCount;
        presence.frameworkPaths = paths.array;
        presence.isIntegrated = YES;
        [result addObject:presence];
    }

    // 用户导入的 SDK 类只作为集成证据展示，不自动生成 selector / Hook 规则。
    NSArray<NSString *> *importedSDKClasses = FLEXingExternalLexiconSDKClassNames();
    if (importedSDKClasses.count > 0) {
        NSSet<NSString *> *importedSet = [NSSet setWithArray:importedSDKClasses];
        NSMutableArray<NSString *> *matched = [NSMutableArray array];
        NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
        for (NSString *className in runtimeClasses) {
            if (![importedSet containsObject:className]) continue;
            // 已由内置 SDK 类指纹识别的类不重复计入「用户导入」分组。
            BOOL builtIn = NO;
            for (NSDictionary *group in FLEXingSDKGroups()) {
                for (NSString *prefix in group[@"classPrefixes"]) {
                    if ([className hasPrefix:prefix]) { builtIn = YES; break; }
                }
                if (builtIn) break;
            }
            if (builtIn) continue;
            if (matched.count < 80) [matched addObject:className];
            NSString *path = imageByClass[className];
            if (path.length > 0) [paths addObject:path];
        }
        if (matched.count > 0) {
            FLEXingSDKPresence *presence = [FLEXingSDKPresence new];
            presence.sdkKey = @"user-imported";
            presence.displayName = @"用户导入的 SDK 情报";
            presence.confidence = matched.count >= 2 ? FLEXingSDKConfidenceMedium : FLEXingSDKConfidenceWeak;
            presence.matchedClasses = matched;
            presence.classCount = (NSInteger)matched.count;
            presence.frameworkPaths = paths.array;
            presence.isIntegrated = YES;
            [result addObject:presence];
        }
    }

    [result sortUsingComparator:^NSComparisonResult(FLEXingSDKPresence *a, FLEXingSDKPresence *b) {
        if (a.confidence == b.confidence) {
            return [a.displayName compare:b.displayName];
        }
        return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
    }];
    return result;
}

@end
