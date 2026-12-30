//
//  FLEXingAppEnumerator.m
//  FlexPatch
//

#import "FLEXingAppEnumerator.h"
#import "FLEXingConfig.h"
#import <sys/stat.h>

@implementation FLEXingAppInfo

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %@>", self.displayName, self.bundleIdentifier];
}

@end

/// 应用枚举结果缓存：60 秒内复用，避免首页 / 应用加载页来回切换重复全量扫描。
static NSArray<FLEXingAppInfo *> *gFLEXingCachedApplications = nil;
static NSTimeInterval gFLEXingCachedApplicationsAt = 0;
static NSLock *gFLEXingAppCacheLock = nil;
/// 串行队列把并发扫描合并成一次：启动预热与首页首次刷新同时触发时，
/// 后到的调用等前一次扫完直接命中缓存，不再做第二份全量扫描。
static dispatch_queue_t gFLEXingAppScanQueue = nil;
static dispatch_once_t gFLEXingAppCacheOnce;

static void FLEXingEnsureAppCacheInitialized(void) {
    dispatch_once(&gFLEXingAppCacheOnce, ^{
        gFLEXingAppCacheLock = [NSLock new];
        gFLEXingAppScanQueue = dispatch_queue_create("com.flexing.appEnumerator.scan", DISPATCH_QUEUE_SERIAL);
    });
}

static NSArray<FLEXingAppInfo *> *FLEXingCachedApplicationsSnapshot(void) {
    FLEXingEnsureAppCacheInitialized();
    [gFLEXingAppCacheLock lock];
    NSArray<FLEXingAppInfo *> *snapshot = gFLEXingCachedApplications;
    [gFLEXingAppCacheLock unlock];
    return snapshot;
}

static BOOL FLEXingCachedApplicationsAreFresh(void) {
    FLEXingEnsureAppCacheInitialized();
    [gFLEXingAppCacheLock lock];
    BOOL fresh = (gFLEXingCachedApplications != nil &&
                  CFAbsoluteTimeGetCurrent() - gFLEXingCachedApplicationsAt < 60.0);
    [gFLEXingAppCacheLock unlock];
    return fresh;
}

@implementation FLEXingAppEnumerator

#pragma mark - Public

+ (NSArray<FLEXingAppInfo *> *)installedApplications {
    FLEXingEnsureAppCacheInitialized();

    // 快速路径：缓存仍新鲜时直接返回，不进入串行队列。
    if (FLEXingCachedApplicationsAreFresh()) {
        NSArray<FLEXingAppInfo *> *cached = FLEXingCachedApplicationsSnapshot();
        if (cached) return cached;
    }

    __block NSArray<FLEXingAppInfo *> *result = nil;
    dispatch_sync(gFLEXingAppScanQueue, ^{
        // 排队期间前一次扫描可能已完成，再检查一次缓存。
        if (FLEXingCachedApplicationsAreFresh()) {
            result = FLEXingCachedApplicationsSnapshot();
            if (result) return;
        }

        NSMutableDictionary<NSString *, FLEXingAppInfo *> *byIdentifier = [NSMutableDictionary dictionary];
        NSFileManager *fileManager = NSFileManager.defaultManager;

        // Everything below touches jailbreak paths and private API. An uncaught
        // exception must never escape: the app would terminate, so partial results
        // are always preferable to a crash.
        @try {
            for (NSDictionary<NSString *, id> *root in [self searchRoots]) {
                NSString *path = root[@"path"];
                NSNumber *depth = root[@"depth"];
                if (![path isKindOfClass:NSString.class] || path.length == 0) {
                    continue;
                }
                if (![depth isKindOfClass:NSNumber.class]) {
                    continue;
                }

                [self scanDirectory:path
                     remainingDepth:depth.integerValue
                            results:byIdentifier
                        fileManager:fileManager];
            }

            [self mergeWorkspaceApplicationsInto:byIdentifier];
        } @catch (NSException *exception) {
            NSLog(@"[FlexPatch] application enumeration aborted: %@", exception.reason);
        }

        NSArray<FLEXingAppInfo *> *applications = [byIdentifier.allValues
            sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *first, FLEXingAppInfo *second) {
            return [first.displayName localizedCaseInsensitiveCompare:second.displayName];
        }];

        [gFLEXingAppCacheLock lock];
        gFLEXingCachedApplications = applications;
        gFLEXingCachedApplicationsAt = CFAbsoluteTimeGetCurrent();
        [gFLEXingAppCacheLock unlock];
        result = applications;
    });
    return result ?: @[];
}

+ (nullable NSString *)bundlePathForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return nil;

    // 1. 枚举缓存里已有就直接用（多数情况下启动预热已经扫完）。
    //    这里不能调 installedApplications：缓存过期时会触发全量扫描，图标请求等不起。
    for (FLEXingAppInfo *info in FLEXingCachedApplicationsSnapshot()) {
        if ([info.bundleIdentifier isEqualToString:bundleIdentifier]) {
            if (info.bundlePath.length > 0) return info.bundlePath;
            break;
        }
    }

    // 2. LSApplicationProxy.bundleURL：单次查询很快，且不需要遍历目录。
    @try {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        if (!proxyClass) return nil;
        SEL proxySelector = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if (![proxyClass respondsToSelector:proxySelector]) return nil;
        typedef id (*ProxyFunction)(id, SEL, NSString *);
        ProxyFunction proxyFunction = (ProxyFunction)[proxyClass methodForSelector:proxySelector];
        id proxy = proxyFunction(proxyClass, proxySelector, bundleIdentifier);
        if (!proxy) return nil;

        SEL urlSelector = NSSelectorFromString(@"bundleURL");
        if (![proxy respondsToSelector:urlSelector]) return nil;
        typedef id (*URLFunction)(id, SEL);
        URLFunction urlFunction = (URLFunction)[proxy methodForSelector:urlSelector];
        id url = urlFunction(proxy, urlSelector);
        if ([url isKindOfClass:NSURL.class]) {
            return [(NSURL *)url path];
        }
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] bundle path lookup skipped: %@", exception.reason);
    }
    return nil;
}

#pragma mark - Display name sanitization

// Some Info.plist files ship an unresolved build/localization placeholder such
// as "%app.name%" instead of a real name. LSApplicationWorkspace can return the
// same raw template for localizedName. Left untouched, that literal sorts to
// the very top of the list ( '%' < 'A' ) and looks like a real application.
static BOOL FLEXingIsUsableDisplayName(NSString *name) {
    if (![name isKindOfClass:NSString.class] || name.length == 0) {
        return NO;
    }
    if ([name isEqualToString:@"(null)"] || [name isEqualToString:@"<null>"]) {
        return NO;
    }
    // Pure placeholder token, e.g. "%app.name%" / "%APP_NAME%".
    if ([name hasPrefix:@"%"] && [name hasSuffix:@"%"] && name.length <= 64) {
        return NO;
    }
    // Placeholder token embedded anywhere in the string.
    NSRegularExpression *token = [NSRegularExpression regularExpressionWithPattern:@"%[A-Za-z_][A-Za-z0-9_.]*%" options:0 error:nil];
    if ([token numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] > 0) {
        return NO;
    }
    return YES;
}

// Picks the first real display name from an ordered candidate list and always
// returns a non-empty string so sorting and cell rendering never see nil.
static NSString *FLEXingCleanDisplayName(NSArray<NSString *> *candidates, NSString *fallback) {
    for (NSString *candidate in candidates) {
        NSString *trimmed = [candidate isKindOfClass:NSString.class]
            ? [candidate stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : nil;
        if (FLEXingIsUsableDisplayName(trimmed)) {
            return trimmed;
        }
    }
    return fallback.length ? fallback : @"Unknown App";
}

#pragma mark - Search roots

+ (NSArray<NSDictionary<NSString *, id> *> *)searchRoots {
    NSMutableArray<NSDictionary<NSString *, id> *> *roots = [NSMutableArray array];

    void (^addRoot)(NSString *, NSInteger) = ^(NSString *path, NSInteger depth) {
        if (path.length == 0) {
            return;
        }
        [roots addObject:@{ @"path": path, @"depth": @(depth) }];
    };

    // App Store and system locations. These live outside jbroot.
    addRoot(@"/var/containers/Bundle/Application", 2);
    addRoot(@"/private/var/containers/Bundle/Application", 2);
    addRoot(@"/System/Applications", 0);
    // 真实 rootfs 的系统应用目录（App Store / Safari / 设置等）。在 rootless / roothide 下
    // FLEXING_ROOT_PATH_NS(@"/Applications") 只会落到 jbroot 里的 Applications（越狱应用），
    // 不再等于真实 /Applications，必须显式加上，否则系统应用会从列表里漏掉。
    addRoot(@"/Applications", 0);
    // iOS 16+ 的 App Store / Safari 等内置应用放进独立更新的 App cryptex，
    // 目录为 /System/Cryptexes/<名称>/System/Applications，逐个枚举补齐。
    addRoot(@"/System/Cryptexes/App/System/Applications", 0);
    for (NSString *cryptex in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/System/Cryptexes" error:nil]) {
        addRoot([NSString stringWithFormat:@"/System/Cryptexes/%@/System/Applications", cryptex], 0);
    }
    // SpringBoard.app lives here, so the status bar host can be whitelisted too.
    addRoot(@"/System/Library/CoreServices", 0);

    // Jailbreak-installed applications. On roothide this resolves through
    // jbroot() to the randomized jailbreak root; on rootless it becomes
    // /var/jb/Applications.
    addRoot(FLEXING_ROOT_PATH_NS(@"/Applications"), 0);
    addRoot(FLEXING_ROOT_PATH_NS(@"/var/containers/Bundle/Application"), 2);

    // /var 与 /private/var、jbroot 与真实路径可能指向同一目录。
    // 去重后再扫描，避免同一批 bundle 被遍历两遍。
    NSMutableArray<NSDictionary<NSString *, id> *> *uniqueRoots = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary<NSString *, id> *root in roots) {
        NSString *resolved = [root[@"path"] stringByResolvingSymlinksInPath];
        if (resolved.length == 0 || [seen containsObject:resolved]) {
            continue;
        }
        [seen addObject:resolved];
        [uniqueRoots addObject:root];
    }

    return uniqueRoots;
}

#pragma mark - Filesystem scan

+ (void)scanDirectory:(NSString *)directory
       remainingDepth:(NSInteger)remainingDepth
              results:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results
          fileManager:(NSFileManager *)fileManager {
    NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:directory error:nil];
    for (NSString *child in children) {
        NSString *path = [directory stringByAppendingPathComponent:child];
        BOOL isDirectory = NO;
        if (!FLEXingPathExistsAndIsDirectory(path, &isDirectory) || !isDirectory) {
            continue;
        }

        if ([path.pathExtension.lowercaseString isEqualToString:@"app"]) {
            FLEXingAppInfo *application = [self applicationAtPath:path];
            if (application && results[application.bundleIdentifier] == nil) {
                results[application.bundleIdentifier] = application;
            }
            continue;
        }

        if (remainingDepth > 0) {
            [self scanDirectory:path
                 remainingDepth:remainingDepth - 1
                        results:results
                    fileManager:fileManager];
        }
    }
}

+ (FLEXingAppInfo *)applicationAtPath:(NSString *)path {
    NSString *infoPath = [path stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:NSDictionary.class]) {
        return nil;
    }

    NSString *bundleIdentifier = info[@"CFBundleIdentifier"];
    if (![bundleIdentifier isKindOfClass:NSString.class] || bundleIdentifier.length == 0) {
        return nil;
    }

    NSString *fileName = path.lastPathComponent.stringByDeletingPathExtension;
    NSString *displayName = FLEXingCleanDisplayName(@[
        info[@"CFBundleDisplayName"] ?: @"",
        info[@"CFBundleName"] ?: @"",
        fileName ?: @""
    ], bundleIdentifier);

    FLEXingAppInfo *application = [FLEXingAppInfo new];
    application.displayName = displayName;
    application.bundleIdentifier = bundleIdentifier;
    application.systemApplication = [bundleIdentifier hasPrefix:@"com.apple."];
    NSString *executable = info[@"CFBundleExecutable"];
    application.executableName = [executable isKindOfClass:NSString.class] ? executable : fileName;
    application.bundlePath = path;
    return application;
}

#pragma mark - LSApplicationWorkspace fallback

// These selectors are resolved at runtime. ARC cannot prove ownership of their
// return values and the project builds with -Werror, so silence that one
// diagnostic around this method.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

+ (void)mergeWorkspaceApplicationsInto:(NSMutableDictionary<NSString *, FLEXingAppInfo *> *)results {
    // LSApplicationWorkspace needs entitlements an app sandbox may not grant.
    // Any exception must stay contained here.
    @try {
        // Resolved at runtime so this target carries no link-time dependency on
        // the private MobileCoreServices class.
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!workspaceClass) {
            return;
        }

        id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
        if (!workspace) {
            return;
        }

        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (![workspace respondsToSelector:listSelector]) {
            return;
        }

        NSArray *proxies = [workspace performSelector:listSelector];
        if (![proxies isKindOfClass:NSArray.class]) {
            return;
        }

        for (id proxy in proxies) {
            NSString *(^stringValue)(NSString *) = ^NSString *(NSString *key) {
                SEL selector = NSSelectorFromString(key);
                if (![proxy respondsToSelector:selector]) {
                    return nil;
                }
                id value = [proxy performSelector:selector];
                return [value isKindOfClass:NSString.class] ? value : nil;
            };

            NSString *bundleIdentifier = stringValue(@"applicationIdentifier");
            if (bundleIdentifier.length == 0 || results[bundleIdentifier] != nil) {
                continue;
            }

            NSString *localizedName = stringValue(@"localizedName");
            NSString *itemName = stringValue(@"itemName");
            NSString *applicationType = stringValue(@"applicationType");

            NSString *displayName = FLEXingCleanDisplayName(@[
                localizedName ?: @"",
                itemName ?: @""
            ], bundleIdentifier);

            FLEXingAppInfo *application = [FLEXingAppInfo new];
            application.displayName = displayName;
            application.bundleIdentifier = bundleIdentifier;
            application.systemApplication = [applicationType isEqualToString:@"System"] || [bundleIdentifier hasPrefix:@"com.apple."];
            SEL urlSelector = NSSelectorFromString(@"bundleURL");
            if ([proxy respondsToSelector:urlSelector]) {
                id url = [proxy performSelector:urlSelector];
                if ([url isKindOfClass:NSURL.class]) application.bundlePath = [(NSURL *)url path];
            }
            // LS 回退条目（系统应用等）也需要可执行文件名，才能判断运行状态。
            if (application.bundlePath.length > 0) {
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                    [application.bundlePath stringByAppendingPathComponent:@"Info.plist"]];
                NSString *executable = [info isKindOfClass:NSDictionary.class] ? info[@"CFBundleExecutable"] : nil;
                if ([executable isKindOfClass:NSString.class] && executable.length > 0) {
                    application.executableName = executable;
                }
            }
            results[bundleIdentifier] = application;
        }
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] LSApplicationWorkspace fallback skipped: %@", exception.reason);
    }
}

#pragma clang diagnostic pop

#pragma mark - 系统应用注入过滤器

/// 注入器（roothide / ElleKit / MobileSubstrate）读取的过滤器安装位置。
/// 与 tweak dylib 同目录，文件名必须与 dylib 同名。
+ (NSString *)injectionFilterPath {
    return FLEXING_ROOT_PATH_NS(@"/Library/MobileSubstrate/DynamicLibraries/FLEXing.plist");
}

/// 从过滤器文本里提取所有引号里的 bundle id（OpenStep plist 与 XML plist 都适用）。
+ (NSArray<NSString *> *)injectionFilterBundleIdentifiersInText:(NSString *)text {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    if (text.length == 0) return identifiers;
    NSArray<NSString *> *parts = [text componentsSeparatedByString:@"\""];
    for (NSUInteger i = 1; i < parts.count; i += 2) {
        NSString *token = parts[i];
        if (token.length == 0) continue;
        // 只收 bundle id 形态（含点号，且不含空白 / 换行），避免把其它字符串写回去。
        if ([token rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) continue;
        if ([token rangeOfString:@"."].location == NSNotFound) continue;
        if (![identifiers containsObject:token]) [identifiers addObject:token];
    }
    return identifiers;
}

+ (BOOL)injectionFilterContainsBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return NO;
    NSString *path = [self injectionFilterPath];
    NSString *text = path.length > 0
        ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
    if (text.length == 0) return NO;
    return [text containsString:[NSString stringWithFormat:@"\"%@\"", bundleIdentifier]];
}

+ (BOOL)syncSystemAppInjectionFilter {
    NSString *path = [self injectionFilterPath];
    if (path.length == 0) return NO;

    NSMutableArray<NSString *> *bundles = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *bundleID) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) return;
        if (![bundles containsObject:bundleID]) [bundles addObject:bundleID];
    };
    // 框架过滤器：让普通 App 与系统 App 都能命中（与仓库 FLEXing.plist 同口径）。
    add(@"com.apple.UIKit");
    add(@"com.apple.UIKitCore");
    add(@"com.apple.springboard");

    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    for (NSString *bundleID in [self injectionFilterBundleIdentifiersInText:existing]) add(bundleID);

    // 枚举本机实际安装的系统应用：iOS 16+ 很多内置应用在 cryptex 里，静态列表容易漏。
    NSArray<FLEXingAppInfo *> *applications = [self installedApplications] ?: @[];
    for (FLEXingAppInfo *application in applications) {
        if (!application.isSystemApplication) continue;
        add(application.bundleIdentifier);
    }

    NSMutableString *text = [NSMutableString stringWithString:@"{\n    Filter =     {\n        Bundles =         (\n"];
    for (NSUInteger i = 0; i < bundles.count; i++) {
        [text appendFormat:@"            \"%@\"%@\n", bundles[i], (i + 1 < bundles.count) ? @"," : @""];
    }
    [text appendString:@"        );\n    };\n}\n"];

    if (existing.length > 0 && [text isEqualToString:existing]) {
        return YES;
    }

    // 已安装文件可能属于 root：先尽量放开权限，再尝试原子写；原子写失败时直接覆盖。
    chmod(path.fileSystemRepresentation, 0666);
    NSError *error = nil;
    BOOL ok = [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error];
    if (!ok) {
        ok = [text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:&error];
    }
    if (!ok) {
        NSLog(@"[FlexPatch] 写入系统应用注入过滤器失败: %@ (%@)", path, error.localizedDescription);
    }
    return ok;
}

@end
