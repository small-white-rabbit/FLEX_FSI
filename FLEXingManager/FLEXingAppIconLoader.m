//
//  FLEXingAppIconLoader.m
//  FLEXingManager
//

#import "FLEXingAppIconLoader.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <math.h>
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Patches/FLEXingRuleModel.h"

// 请求/生命周期状态只在主线程访问；磁盘 I/O 独立于最多 2 路的系统接口读取。
static NSCache<NSString *, UIImage *> *FLEXingIconSources;
static NSCache<NSString *, UIImage *> *FLEXingIconRenders;
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *FLEXingIconRenderKeys;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *FLEXingIconRequests;
static NSMutableDictionary<NSString *, NSNumber *> *FLEXingIconFailures;
static NSSet<NSString *> *FLEXingIconRetainedBundles;
static dispatch_queue_t FLEXingIconDiskQueue;
static NSOperationQueue *FLEXingIconSystemQueue;
static NSUInteger FLEXingIconRequestSeed;
static NSUInteger FLEXingIconSyncGeneration;

static void FLEXingInitializeIconCache(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        FLEXingIconSources = [NSCache new];
        FLEXingIconSources.totalCostLimit = 16 * 1024 * 1024;
        FLEXingIconRenders = [NSCache new];
        FLEXingIconRenders.totalCostLimit = 8 * 1024 * 1024;
        FLEXingIconRenderKeys = [NSMutableDictionary dictionary];
        FLEXingIconRequests = [NSMutableDictionary dictionary];
        FLEXingIconFailures = [NSMutableDictionary dictionary];
        FLEXingIconRetainedBundles = [NSSet set];
        FLEXingIconDiskQueue = dispatch_queue_create("com.roothide.flexpatch.icons.disk", DISPATCH_QUEUE_SERIAL);
        FLEXingIconSystemQueue = [NSOperationQueue new];
        FLEXingIconSystemQueue.name = @"com.roothide.flexpatch.icons.system";
        FLEXingIconSystemQueue.maxConcurrentOperationCount = 2;
        FLEXingIconSystemQueue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
}

static NSString *FLEXingIconCacheDirectory(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [caches stringByAppendingPathComponent:@"FlexPatchAppIcons-v1"];
}

// Bundle ID 编成 UTF-8 十六进制：路径永远是本缓存目录的单个文件，不接受路径分隔符。
static NSString *FLEXingIconDiskPath(NSString *bundleID) {
    NSData *bytes = [bundleID dataUsingEncoding:NSUTF8StringEncoding];
    const unsigned char *ptr = bytes.bytes;
    NSMutableString *name = [NSMutableString stringWithCapacity:bytes.length * 2];
    for (NSUInteger i = 0; i < bytes.length; i++) [name appendFormat:@"%02x", ptr[i]];
    return [FLEXingIconCacheDirectory() stringByAppendingPathComponent:[name stringByAppendingString:@".png"]];
}

// 仅在 disk queue 读写此清单，删除只针对清单登记的本应用生成的 PNG。
static NSMutableDictionary *FLEXingIconDiskManifest(void) {
    NSString *path = [FLEXingIconCacheDirectory() stringByAppendingPathComponent:@"manifest.plist"];
    return [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] ?: [NSMutableDictionary dictionary];
}

static void FLEXingWriteIconManifest(NSDictionary *manifest) {
    [manifest writeToFile:[FLEXingIconCacheDirectory() stringByAppendingPathComponent:@"manifest.plist"] atomically:YES];
}

static void FLEXingRemoveIconMemory(NSString *bundleID) {
    [FLEXingIconSources removeObjectForKey:bundleID];
    for (NSString *key in FLEXingIconRenderKeys[bundleID]) [FLEXingIconRenders removeObjectForKey:key];
    [FLEXingIconRenderKeys removeObjectForKey:bundleID];
    [FLEXingIconFailures removeObjectForKey:bundleID];
}

/// 从 .app 目录里的传统 PNG 图标文件读图；资源目录（Assets.car）型应用会读不到。
static UIImage *FLEXingIconFromBundlePath(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    if ([info isKindOfClass:NSDictionary.class]) {
        NSDictionary *icons = info[@"CFBundleIcons"];
        if (![icons isKindOfClass:NSDictionary.class]) icons = info[@"CFBundleIcons~ipad"];
        if ([icons isKindOfClass:NSDictionary.class]) {
            NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
            if ([primary isKindOfClass:NSDictionary.class]) {
                NSArray *files = primary[@"CFBundleIconFiles"];
                if ([files isKindOfClass:NSArray.class]) [names addObjectsFromArray:files];
                NSString *iconName = primary[@"CFBundleIconName"];
                if ([iconName isKindOfClass:NSString.class]) [names addObject:iconName];
            }
        }
        NSString *legacy = info[@"CFBundleIconFile"];
        if ([legacy isKindOfClass:NSString.class] && legacy.length > 0) [names addObject:legacy];
    }
    [names addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon76x76", @"Icon-60", @"Icon", @"AppIcon"]];

    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @".png"];
    for (NSString *name in names) {
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        NSString *base = name;
        if ([base.pathExtension.lowercaseString isEqualToString:@"png"]) {
            base = base.stringByDeletingPathExtension;
        }
        for (NSString *suffix in suffixes) {
            NSString *path = [bundlePath stringByAppendingPathComponent:[base stringByAppendingString:suffix]];
            if ([manager fileExistsAtPath:path]) {
                UIImage *image = [UIImage imageWithContentsOfFile:path];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// 从 Assets.car 资源目录里按图标名取图（纯资源目录型 App 没有独立 PNG 文件）。
static UIImage *FLEXingIconFromBundleAssets(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle) return nil;

    // 先从 Info.plist 取真实的图标资源名（CFBundleIconName / CFBundleIconFiles），
    // 再退回常见默认名；否则只认默认名的资源目录型 App 会全部落到慢速兜底链。
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    if ([info isKindOfClass:NSDictionary.class]) {
        NSDictionary *icons = info[@"CFBundleIcons"];
        if (![icons isKindOfClass:NSDictionary.class]) icons = info[@"CFBundleIcons~ipad"];
        if ([icons isKindOfClass:NSDictionary.class]) {
            NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
            if ([primary isKindOfClass:NSDictionary.class]) {
                NSString *iconName = primary[@"CFBundleIconName"];
                if ([iconName isKindOfClass:NSString.class] && iconName.length > 0) {
                    [candidates addObject:iconName];
                }
                NSArray *files = primary[@"CFBundleIconFiles"];
                if ([files isKindOfClass:NSArray.class]) {
                    for (id file in files) {
                        if ([file isKindOfClass:NSString.class] && [file length] > 0) {
                            [candidates addObject:file];
                        }
                    }
                }
            }
        }
    }
    [candidates addObjectsFromArray:@[
        @"AppIcon60x60", @"AppIcon76x76", @"AppIcon",
        @"AppIcon60x60@2x", @"AppIcon60x60@3x",
    ]];

    for (NSString *name in candidates) {
        UIImage *image = [UIImage imageNamed:name
                                    inBundle:bundle
               compatibleWithTraitCollection:nil];
        if (image) return image;
    }
    return nil;
}

/// LSApplicationProxy 的 iconDataForVariant:，不依赖 App 自身进程能否读图标资源。
static UIImage *FLEXingIconFromProxyData(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (!proxyClass) return nil;
    SEL proxySelector = @selector(applicationProxyForIdentifier:);
    if (![proxyClass respondsToSelector:proxySelector]) return nil;
    id proxy = [proxyClass performSelector:proxySelector withObject:bundleIdentifier];
    if (!proxy) return nil;

    SEL variantSelector = NSSelectorFromString(@"iconDataForVariant:");
    if ([proxy respondsToSelector:variantSelector]) {
        typedef id (*IconDataFunction)(id, SEL, unsigned int);
        IconDataFunction function = (IconDataFunction)[proxy methodForSelector:variantSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, variantSelector, variant);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }

    SEL optionsSelector = NSSelectorFromString(@"iconDataForVariant:withOptions:");
    if ([proxy respondsToSelector:optionsSelector]) {
        typedef id (*IconDataOptionsFunction)(id, SEL, unsigned int, id);
        IconDataOptionsFunction function = (IconDataOptionsFunction)[proxy methodForSelector:optionsSelector];
        for (unsigned int variant = 0; variant <= 3; variant++) {
            id result = function(proxy, optionsSelector, variant, nil);
            if ([result isKindOfClass:NSData.class] && ((NSData *)result).length > 0) {
                UIImage *image = [UIImage imageWithData:(NSData *)result];
                if (image) return image;
            }
        }
    }
    return nil;
}

/// SpringBoardServices 的图标接口，兼容资源目录型应用（Assets.car）。
static UIImage *FLEXingSpringBoardIcon(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return nil;

    static void *handle = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                        RTLD_LAZY);
    });
    if (!handle) return nil;

    typedef CFTypeRef (*IconFunction)(CFStringRef);
    IconFunction function = (IconFunction)dlsym(handle, "SBSCopyIconImagePNGDataForDisplayIdentifier");
    if (!function) return nil;

    CFTypeRef data = function((__bridge CFStringRef)bundleIdentifier);
    if (!data) return nil;
    if (CFGetTypeID(data) != CFDataGetTypeID()) {
        CFRelease(data);
        return nil;
    }
    NSData *pngData = (__bridge_transfer NSData *)data;
    return [UIImage imageWithData:pngData];
}

/// 把图标缩到固定尺寸并切圆角。
static UIImage *FLEXingRoundedIcon(UIImage *image, CGFloat side) {
    if (!image) return nil;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:side * 0.22];
        [path addClip];
        [image drawInRect:rect];
    }];
}

static void FLEXingIconConfigurationChanged(CFNotificationCenterRef center, void *observer,
                                            CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    [FLEXingAppIconLoader synchronizeSelectedApplicationIcons];
}

@implementation FLEXingAppIconLoader

+ (UIImage *)cachedIconForBundleIdentifier:(NSString *)bundleIdentifier side:(CGFloat)side {
    FLEXingInitializeIconCache();
    if (bundleIdentifier.length == 0 || side <= 0 || !isfinite(side)) return nil;
    NSString *key = [NSString stringWithFormat:@"%@|%.2f|%.1f", bundleIdentifier, side, UIScreen.mainScreen.scale];
    UIImage *rendered = [FLEXingIconRenders objectForKey:key];
    if (rendered) return rendered;
    UIImage *source = [FLEXingIconSources objectForKey:bundleIdentifier];
    if (!source) return nil;
    rendered = FLEXingRoundedIcon(source, side);
    if (rendered) {
        [FLEXingIconRenders setObject:rendered forKey:key cost:(NSUInteger)(rendered.size.width * rendered.size.height * rendered.scale * rendered.scale * 4)];
        // 仅管理器的主线程路径登记渲染 key；原同步 API 可以由后台旧调用方使用。
        if (NSThread.isMainThread) {
            if (!FLEXingIconRenderKeys[bundleIdentifier]) FLEXingIconRenderKeys[bundleIdentifier] = [NSMutableSet set];
            [FLEXingIconRenderKeys[bundleIdentifier] addObject:key];
        }
    }
    return rendered;
}

+ (void)preloadDiskCachedIconsForBundleIdentifiers:(NSArray<NSString *> *)bundleIdentifiers
                                              side:(CGFloat)side {
    FLEXingInitializeIconCache();
    if (bundleIdentifiers.count == 0 || side <= 0 || !isfinite(side)) return;

    // 只读本地小 PNG（通常几 KB），一次性填进渲染缓存，随后 cellForRow 直接命中内存。
    // 只写 FLEXingIconRenders 不写 FLEXingIconSources：sources 仍代表「本次进程从系统取到的新图」，
    // 避免 synchronize 误把磁盘已有图标再编码落盘一遍。
    for (NSString *bundleID in bundleIdentifiers) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
        // key 必须与 cachedIconForBundleIdentifier:side: 完全一致，否则无法命中渲染缓存。
        NSString *key = [NSString stringWithFormat:@"%@|%.2f|%.1f", bundleID, side, UIScreen.mainScreen.scale];
        if ([FLEXingIconRenders objectForKey:key]) continue;

        UIImage *source = [FLEXingIconSources objectForKey:bundleID]
            ?: [UIImage imageWithContentsOfFile:FLEXingIconDiskPath(bundleID)];
        if (!source) continue;

        UIImage *rendered = FLEXingRoundedIcon(source, side);
        if (!rendered) continue;
        [FLEXingIconRenders setObject:rendered forKey:key
                                 cost:(NSUInteger)(rendered.size.width * rendered.size.height * rendered.scale * rendered.scale * 4)];
        if (!FLEXingIconRenderKeys[bundleID]) FLEXingIconRenderKeys[bundleID] = [NSMutableSet set];
        [FLEXingIconRenderKeys[bundleID] addObject:key];
    }
}

+ (void)_persistSelectedIcon:(UIImage *)image bundleIdentifier:(NSString *)bundleID {
    if (!image || ![FLEXingIconRetainedBundles containsObject:bundleID]) return;
    // 主线程确认选择状态，然后串行落盘；取消动作同队列随后删除，旧请求不会复活缓存。
    dispatch_async(FLEXingIconDiskQueue, ^{
        @autoreleasepool {
            NSData *png = UIImagePNGRepresentation(image);
            if (!png.length) return;
            [[NSFileManager defaultManager] createDirectoryAtPath:FLEXingIconCacheDirectory()
                                     withIntermediateDirectories:YES attributes:nil error:nil];
            if ([png writeToFile:FLEXingIconDiskPath(bundleID) options:NSDataWritingAtomic error:nil]) {
                NSMutableDictionary *manifest = FLEXingIconDiskManifest();
                manifest[bundleID] = @YES;
                FLEXingWriteIconManifest(manifest);
            }
        }
    });
}

+ (void)_finishIconRequest:(NSString *)bundleID token:(NSUInteger)token image:(UIImage *)image {
    NSMutableDictionary *request = FLEXingIconRequests[bundleID];
    if (!request || [request[@"token"] unsignedIntegerValue] != token) return;
    NSArray *callbacks = [request[@"callbacks"] copy];
    [FLEXingIconRequests removeObjectForKey:bundleID];
    if (image) {
        [FLEXingIconFailures removeObjectForKey:bundleID];
        [FLEXingIconSources setObject:image forKey:bundleID cost:(NSUInteger)(image.size.width * image.size.height * image.scale * image.scale * 4)];
        if (!FLEXingIconRenderKeys[bundleID]) FLEXingIconRenderKeys[bundleID] = [NSMutableSet set];
        [self _persistSelectedIcon:image bundleIdentifier:bundleID];
    } else {
        FLEXingIconFailures[bundleID] = @(CFAbsoluteTimeGetCurrent());
    }
    for (void (^callback)(UIImage *) in callbacks) callback(image);
}

+ (void)requestIconForBundleIdentifier:(NSString *)bundleIdentifier bundlePath:(NSString *)bundlePath
                                side:(CGFloat)side completion:(void (^)(UIImage *))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self requestIconForBundleIdentifier:bundleIdentifier bundlePath:bundlePath side:side completion:completion];
        });
        return;
    }
    FLEXingInitializeIconCache();
    if (bundleIdentifier.length == 0 || side <= 0 || !isfinite(side)) { if (completion) completion(nil); return; }
    UIImage *cached = [self cachedIconForBundleIdentifier:bundleIdentifier side:side];
    if (cached) { if (completion) completion(cached); return; }
    NSNumber *failedAt = FLEXingIconFailures[bundleIdentifier];
    if (failedAt && CFAbsoluteTimeGetCurrent() - failedAt.doubleValue < 0.75) {
        if (completion) completion(nil);
        return;
    }
    void (^callback)(UIImage *) = ^(UIImage *image) {
        if (completion) completion(image ? [self cachedIconForBundleIdentifier:bundleIdentifier side:side] : nil);
    };
    NSMutableDictionary *existing = FLEXingIconRequests[bundleIdentifier];
    if (existing) {
        if (completion) [existing[@"callbacks"] addObject:[callback copy]];
        return;
    }
    NSUInteger token = ++FLEXingIconRequestSeed;
    NSMutableArray *callbacks = completion ? [NSMutableArray arrayWithObject:[callback copy]] : [NSMutableArray array];
    FLEXingIconRequests[bundleIdentifier] = [@{@"token": @(token), @"callbacks": callbacks} mutableCopy];
    dispatch_async(FLEXingIconDiskQueue, ^{
        @autoreleasepool {
            // 已缓存应用只需读取一个小 PNG，不被慢系统图标服务占用工作槽拖住。
            UIImage *diskImage = [UIImage imageWithContentsOfFile:FLEXingIconDiskPath(bundleIdentifier)];
            if (diskImage) diskImage = FLEXingRoundedIcon(diskImage, 72.0); // 后台解码，主线程只取已就绪图片。
            if (diskImage) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self _finishIconRequest:bundleIdentifier token:token image:diskImage]; });
                return;
            }
            [FLEXingIconSystemQueue addOperationWithBlock:^{
                @autoreleasepool {
                    UIImage *image = nil;
                    @try {
                        NSString *path = bundlePath.length ? bundlePath : [FLEXingAppEnumerator bundlePathForBundleIdentifier:bundleIdentifier];
                        image = [self iconForBundleIdentifier:bundleIdentifier bundlePath:path side:72.0];
                    } @catch (NSException *exception) {
                        NSLog(@"[FlexPatch] 图标读取失败 %@: %@", bundleIdentifier, exception.reason);
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{ [self _finishIconRequest:bundleIdentifier token:token image:image]; });
                }
            }];
        }
    });
}

+ (void)startManagingSelectedApplicationIcons {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self,
                                         FLEXingIconConfigurationChanged, (__bridge CFStringRef)FLEXingRulesChangedNotification,
                                         NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self,
                                         FLEXingIconConfigurationChanged, (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                         NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_selectedIconsChanged:)
                                                    name:FLEXingManagerRulesDidSyncNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_selectedIconsChanged:)
                                                    name:FLEXingNetworkRuleStoreDidChangeNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_selectedIconsChanged:)
                                                    name:UIApplicationDidBecomeActiveNotification object:nil];
    });
    // 首轮同步交给首页刷新（后台读完规则后统一执行），避免启动阶段主线程提前触发
    // 规则存储初始化；这里只负责注册通知，后续规则变化由通知驱动同步。
}

+ (void)_selectedIconsChanged:(NSNotification *)notification {
    [self synchronizeSelectedApplicationIcons];
}

+ (void)synchronizeSelectedApplicationIcons {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self synchronizeSelectedApplicationIcons]; });
        return;
    }
    FLEXingInitializeIconCache();
    NSUInteger generation = ++FLEXingIconSyncGeneration;
    NSMutableSet<NSString *> *ruleBundles = [NSMutableSet set];
    for (FLEXingRule *rule in [[FLEXingRuleStore sharedStore] allLocalRules]) {
        if (rule.bundleIdentifier.length) [ruleBundles addObject:rule.bundleIdentifier];
    }
    // 任一规则即可保留图标：只有专属网络规则的 App 也在首页 / 测试台展示，不能当成已取消选择清掉缓存。
    for (NSString *bundleID in [[FLEXingNetworkRuleStore sharedStore] allScopedBundleIdentifiers] ?: @[]) {
        if (bundleID.length > 0) [ruleBundles addObject:bundleID];
    }
    dispatch_async(FLEXingIconDiskQueue, ^{
        NSMutableSet<NSString *> *retained = [ruleBundles mutableCopy];
        NSDictionary *preferences = FLEXingLoadPreferences();
        id applications = preferences[@"Applications"];
        if ([applications isKindOfClass:NSDictionary.class]) {
            for (id bundleID in applications) {
                id settings = applications[bundleID];
                if (![bundleID isKindOfClass:NSString.class] || ![bundleID length] || ![settings isKindOfClass:NSDictionary.class]) continue;
                id enabled = settings[@"Enabled"];
                if ([enabled respondsToSelector:@selector(boolValue)] && [enabled boolValue]) [retained addObject:bundleID];
            }
        }
        NSSet<NSString *> *active = retained.copy;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != FLEXingIconSyncGeneration) return;
            NSMutableSet<NSString *> *added = [active mutableCopy];
            [added minusSet:FLEXingIconRetainedBundles];
            NSMutableSet<NSString *> *removed = [FLEXingIconRetainedBundles mutableCopy];
            [removed addObjectsFromArray:FLEXingIconRenderKeys.allKeys];
            [removed addObjectsFromArray:FLEXingIconRequests.allKeys];
            [removed minusSet:active];
            FLEXingIconRetainedBundles = active;
            for (NSString *bundleID in removed) {
                FLEXingRemoveIconMemory(bundleID);
                // 使旧任务失效，并回调 nil 解除页面的 loading 标记。
                NSArray *callbacks = [FLEXingIconRequests[bundleID][@"callbacks"] copy];
                [FLEXingIconRequests removeObjectForKey:bundleID];
                for (void (^callback)(UIImage *) in callbacks) callback(nil);
            }
            dispatch_async(FLEXingIconDiskQueue, ^{
                NSMutableDictionary *manifest = FLEXingIconDiskManifest();
                for (NSString *bundleID in [manifest.allKeys copy]) {
                    if ([active containsObject:bundleID]) continue;
                    if ([[NSFileManager defaultManager] removeItemAtPath:FLEXingIconDiskPath(bundleID) error:nil] ||
                        ![[NSFileManager defaultManager] fileExistsAtPath:FLEXingIconDiskPath(bundleID)]) {
                        [manifest removeObjectForKey:bundleID];
                    }
                }
                FLEXingWriteIconManifest(manifest);
            });
            // 启动、添加规则、选择加载时主动预热；不等到该行进入屏幕才开始取图。
            for (NSString *bundleID in active) {
                // 先前可能在测试台只读到内存，此次刚被选择时也要补落盘。
                if ([added containsObject:bundleID]) {
                    [self _persistSelectedIcon:[FLEXingIconSources objectForKey:bundleID] bundleIdentifier:bundleID];
                }
                [self requestIconForBundleIdentifier:bundleID bundlePath:nil side:36.0 completion:nil];
            }
        });
    });
}

+ (nullable UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier
                                  bundlePath:(nullable NSString *)bundlePath
                                        side:(CGFloat)side {
    if (bundleIdentifier.length == 0 || side <= 0 || !isfinite(side)) return nil;
    UIImage *cached = [self cachedIconForBundleIdentifier:bundleIdentifier side:side];
    if (cached) return cached;

    UIImage *icon = FLEXingIconFromBundlePath(bundlePath);
    if (!icon) icon = FLEXingIconFromBundleAssets(bundlePath);
    if (!icon) icon = FLEXingIconFromProxyData(bundleIdentifier);

    // UIKit 私有接口：老版本用 scale，新版本再尝试 format 变体（默认/深色/着色）。
    if (!icon) {
        SEL imageSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:scale:");
        if ([UIImage respondsToSelector:imageSelector]) {
            typedef UIImage *(*IconFunction)(id, SEL, NSString *, CGFloat);
            icon = ((IconFunction)objc_msgSend)([UIImage class], imageSelector,
                                               bundleIdentifier, UIScreen.mainScreen.scale);
        }
    }

    if (!icon) {
        SEL formatSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
        if ([UIImage respondsToSelector:formatSelector]) {
            typedef UIImage *(*IconFormatFunction)(id, SEL, NSString *, NSInteger, CGFloat);
            IconFormatFunction function = (IconFormatFunction)[UIImage methodForSelector:formatSelector];
            for (NSInteger format = 0; format <= 3 && !icon; format++) {
                icon = function([UIImage class], formatSelector,
                                bundleIdentifier, format, UIScreen.mainScreen.scale);
            }
        }
    }

    if (!icon) {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL proxySelector = @selector(applicationProxyForIdentifier:);
        if (proxyClass && [proxyClass respondsToSelector:proxySelector]) {
            id proxy = [proxyClass performSelector:proxySelector withObject:bundleIdentifier];
            SEL proxyIconSelector = NSSelectorFromString(@"iconForStyle:");
            if ([proxy respondsToSelector:proxyIconSelector]) {
                typedef id (*ProxyIconFunction)(id, SEL, NSInteger);
                id styleIcon = ((ProxyIconFunction)objc_msgSend)(proxy, proxyIconSelector, 0);
                if ([styleIcon isKindOfClass:UIImage.class]) icon = styleIcon;
            }
        }
    }

    if (!icon) icon = FLEXingSpringBoardIcon(bundleIdentifier);
    return icon ? FLEXingRoundedIcon(icon, side) : nil;
}

+ (UIImage *)placeholderIconForDisplayName:(nullable NSString *)displayName
                                      side:(CGFloat)side {
    // 按组合字符序列取首字：避免 substringToIndex:1 把 emoji / 代理对 / 组合字符从中间截断。
    NSString *initial = @"?";
    if (displayName.length > 0) {
        NSRange composed = [displayName rangeOfComposedCharacterSequenceAtIndex:0];
        if (composed.location != NSNotFound && composed.length > 0 && NSMaxRange(composed) <= displayName.length) {
            initial = [[displayName substringWithRange:composed] uppercaseString] ?: @"?";
        }
    }

    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0, 0, side, side);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                        cornerRadius:side * 0.22];
        [UIColor.tertiarySystemFillColor setFill];
        [path fill];

        NSDictionary<NSAttributedStringKey, id> *attributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:side * 0.42 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: UIColor.secondaryLabelColor,
        };
        CGSize textSize = [initial sizeWithAttributes:attributes];
        [initial drawAtPoint:CGPointMake((side - textSize.width) / 2.0,
                                         (side - textSize.height) / 2.0)
              withAttributes:attributes];
    }];
}

@end
