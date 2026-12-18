#import "FLEXingStartupStore.h"
#import "FLEXingStartupProtocol.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <unistd.h>

@implementation FLEXingStartupStore

+ (NSString *)containerPathForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return nil;
#ifdef FLEXING_MANAGER_APP
    @try {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
        id proxy = nil;
        if (proxyClass && [proxyClass respondsToSelector:factory]) {
            IMP imp = [proxyClass methodForSelector:factory];
            id (*send)(id, SEL, id) = (void *)imp;
            proxy = send(proxyClass, factory, bundleIdentifier);
        }
        SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
        if (proxy && [proxy respondsToSelector:containerSelector]) {
            IMP imp = [proxy methodForSelector:containerSelector];
            id (*send)(id, SEL) = (void *)imp;
            id value = send(proxy, containerSelector);
            if ([value isKindOfClass:NSURL.class]) return [(NSURL *)value path];
        }
    } @catch (__unused NSException *exception) { }
    return nil;
#else
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:bundleIdentifier]) return nil;
    return NSHomeDirectory();
#endif
}

+ (NSString *)_directoryForContainer:(NSString *)container {
    if (container.length == 0) return nil;
    return [[container stringByAppendingPathComponent:@"Library/Preferences"]
            stringByAppendingPathComponent:@"FLEXingStartup"];
}

+ (NSString *)configurationPathForBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *container = [self containerPathForBundleIdentifier:bundleIdentifier];
    NSString *directory = [self _directoryForContainer:container];
    return directory ? [directory stringByAppendingPathComponent:FLEXingStartupConfigurationFileName] : nil;
}

+ (NSString *)eventsPathForBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *container = [self containerPathForBundleIdentifier:bundleIdentifier];
    NSString *directory = [self _directoryForContainer:container];
    return directory ? [directory stringByAppendingPathComponent:FLEXingStartupEventsFileName] : nil;
}

+ (NSDictionary *)configurationForCurrentProcess {
    NSString *path = [self configurationPathForBundleIdentifier:NSBundle.mainBundle.bundleIdentifier ?: @""];
    NSDictionary *configuration = path.length ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    return [configuration isKindOfClass:NSDictionary.class] ? configuration : @{};
}

+ (BOOL)saveConfiguration:(NSDictionary *)configuration
       forBundleIdentifier:(NSString *)bundleIdentifier
                     error:(NSError **)error {
    NSString *path = [self configurationPathForBundleIdentifier:bundleIdentifier];
    if (path.length == 0) {
        if (error) *error = [NSError errorWithDomain:@"FLEXingStartupStore" code:1 userInfo:@{NSLocalizedDescriptionKey: @"无法定位目标 App 数据容器。请确认 App 已安装且管理端具有容器访问权限。"}];
        return NO;
    }
    NSString *directory = [path stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:error]) return NO;
    NSMutableDictionary *safe = [configuration isKindOfClass:NSDictionary.class] ? [configuration mutableCopy] : [NSMutableDictionary dictionary];
    safe[@"bundleID"] = bundleIdentifier;
    safe[FLEXingStartupKeyUpdatedAt] = @([NSDate date].timeIntervalSince1970);
    BOOL ok = [safe writeToFile:path atomically:YES];
    if (!ok && error) *error = [NSError errorWithDomain:@"FLEXingStartupStore" code:2 userInfo:@{NSLocalizedDescriptionKey: @"写入启动探索配置失败。"}];
    if (ok) {
        chmod(path.fileSystemRepresentation, 0600);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)FLEXingStartupConfigurationChangedNotification, NULL, NULL, YES);
    }
    return ok;
}

+ (BOOL)saveConfigurationForCurrentProcess:(NSDictionary *)configuration error:(NSError **)error {
    return [self saveConfiguration:configuration forBundleIdentifier:NSBundle.mainBundle.bundleIdentifier ?: @"" error:error];
}

+ (NSArray<NSDictionary *> *)eventsForBundleIdentifier:(NSString *)bundleIdentifier limit:(NSUInteger)limit {
    NSString *path = [self eventsPathForBundleIdentifier:bundleIdentifier];
    if (path.length == 0) return @[];
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (data.length == 0) return @[];
    NSString *contents = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (contents.length == 0) return @[];
    NSArray<NSString *> *lines = [contents componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    for (NSString *line in lines) {
        if (line.length == 0) continue;
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        id value = [NSJSONSerialization JSONObjectWithData:lineData options:NSJSONReadingFragmentsAllowed error:nil];
        if ([value isKindOfClass:NSDictionary.class]) [events addObject:value];
    }
    NSUInteger maximum = limit > 0 ? limit : 200;
    if (events.count > maximum) return [[events subarrayWithRange:NSMakeRange(events.count - maximum, maximum)] copy];
    return events;
}

+ (BOOL)clearEventsForBundleIdentifier:(NSString *)bundleIdentifier error:(NSError **)error {
    NSString *path = [self eventsPathForBundleIdentifier:bundleIdentifier];
    if (path.length == 0) return NO;
    NSString *directory = [path stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:error]) return NO;
    return [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:error];
}

@end
