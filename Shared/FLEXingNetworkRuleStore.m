//
//  FLEXingNetworkRuleStore.m
//  FlexPatch — 网络规则 / 订阅源持久化
//

#import "FLEXingNetworkRuleStore.h"
#import "FLEXingConfig.h"
#import <sys/stat.h>
#import <CoreFoundation/CoreFoundation.h>

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingNetworkRulesChangedNotification = @"com.roothide.flexpatch.networkruleschanged";
NSString * const FLEXingNetworkRulesPendingNotification = @"com.roothide.flexpatch.networkrulespending";
NSString * const FLEXingNetworkRuleStoreDidChangeNotification = @"com.roothide.flexpatch.networkrulesstorechanged";
const NSTimeInterval FLEXingNetworkDefaultUpdateInterval = 24 * 60 * 60;

/// 本进程最近一次写盘时间：管理 App 据此忽略自己写入触发的 Darwin 通知回声。
static CFAbsoluteTime gFLEXingNetLastLocalWriteTime = 0;

/// 注入进程容器里的镜像相对路径：与管理 App 扫描容器时使用的相对路径保持一致。
static NSString * const FLEXingNetContainerMirrorRelativePath =
    @"Library/Preferences/com.roothide.flexpatch.networkrules.json";

static NSString *FLEXingNetStoreTrim(NSString *s) {
    if (![s isKindOfClass:NSString.class]) return @"";
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

#pragma mark - FLEXingNetworkSubscription

@implementation FLEXingNetworkSubscription

+ (instancetype)subscriptionWithName:(NSString *)name
                           urlString:(NSString *)urlString
                      updateInterval:(NSTimeInterval)updateInterval {
    FLEXingNetworkSubscription *s = [FLEXingNetworkSubscription new];
    s.subscriptionID = [NSUUID UUID].UUIDString;
    s.name = FLEXingNetStoreTrim(name);
    s.urlString = FLEXingNetStoreTrim(urlString);
    s.enabled = YES;
    s.updateInterval = updateInterval > 0 ? updateInterval : FLEXingNetworkDefaultUpdateInterval;
    s.lastStatus = @"idle";
    s.rules = @[];
    return s;
}

- (NSUInteger)ruleCount { return self.rules.count; }

- (NSUInteger)enabledRuleCount {
    NSUInteger count = 0;
    for (FLEXingNetworkRule *r in self.rules) {
        if (r.enabled) count++;
    }
    return count;
}

- (NSString *)statusDisplayText {
    if ([self.lastStatus isEqualToString:@"ok"]) return @"更新成功";
    if ([self.lastStatus isEqualToString:@"error"]) return @"更新失败";
    if (self.lastUpdatedAt > 0) return @"已缓存";
    return @"尚未更新";
}

- (id)copyWithZone:(NSZone *)zone {
    FLEXingNetworkSubscription *c = [FLEXingNetworkSubscription new];
    c.subscriptionID = self.subscriptionID;
    c.name = self.name;
    c.urlString = self.urlString;
    c.enabled = self.enabled;
    c.updateInterval = self.updateInterval;
    c.lastUpdatedAt = self.lastUpdatedAt;
    c.nextUpdateAt = self.nextUpdateAt;
    c.lastAttemptAt = self.lastAttemptAt;
    c.lastStatus = self.lastStatus;
    c.lastError = self.lastError;
    c.rules = [self.rules copy];
    return c;
}

- (NSDictionary *)toDictionary {
    NSMutableArray *ruleDicts = [NSMutableArray arrayWithCapacity:self.rules.count];
    for (FLEXingNetworkRule *r in self.rules) {
        FLEXingNetworkRule *copy = [r copy];
        copy.source = @"subscription";
        copy.subscriptionID = self.subscriptionID;
        copy.subscriptionName = self.name;
        [ruleDicts addObject:[copy toDictionary]];
    }
    return @{
        @"id": self.subscriptionID ?: @"",
        @"name": self.name ?: @"",
        @"url": self.urlString ?: @"",
        @"enabled": @(self.enabled),
        @"updateInterval": @(self.updateInterval > 0 ? self.updateInterval : FLEXingNetworkDefaultUpdateInterval),
        @"lastUpdatedAt": @(self.lastUpdatedAt),
        @"nextUpdateAt": @(self.nextUpdateAt),
        @"lastAttemptAt": @(self.lastAttemptAt),
        @"lastStatus": self.lastStatus ?: @"idle",
        @"lastError": self.lastError ?: @"",
        @"rules": ruleDicts,
    };
}

+ (instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    NSString *url = FLEXingNetStoreTrim([dict[@"url"] isKindOfClass:NSString.class] ? dict[@"url"] : @"");
    if (url.length == 0) return nil;
    FLEXingNetworkSubscription *s = [FLEXingNetworkSubscription new];
    id sid = dict[@"id"] ?: dict[@"uuid"];
    s.subscriptionID = [sid isKindOfClass:NSString.class] && ((NSString *)sid).length
        ? sid : [NSUUID UUID].UUIDString;
    id name = dict[@"name"];
    s.name = [name isKindOfClass:NSString.class] && ((NSString *)name).length ? name : url;
    s.urlString = url;
    id enabled = dict[@"enabled"];
    s.enabled = [enabled respondsToSelector:@selector(boolValue)] ? [enabled boolValue] : YES;
    id interval = dict[@"updateInterval"];
    s.updateInterval = [interval respondsToSelector:@selector(doubleValue)]
        ? [interval doubleValue] : FLEXingNetworkDefaultUpdateInterval;
    if (s.updateInterval <= 0) s.updateInterval = FLEXingNetworkDefaultUpdateInterval;
    s.lastUpdatedAt = [dict[@"lastUpdatedAt"] respondsToSelector:@selector(doubleValue)]
        ? [dict[@"lastUpdatedAt"] doubleValue] : 0;
    s.nextUpdateAt = [dict[@"nextUpdateAt"] respondsToSelector:@selector(doubleValue)]
        ? [dict[@"nextUpdateAt"] doubleValue] : 0;
    s.lastAttemptAt = [dict[@"lastAttemptAt"] respondsToSelector:@selector(doubleValue)]
        ? [dict[@"lastAttemptAt"] doubleValue] : 0;
    id status = dict[@"lastStatus"];
    s.lastStatus = [status isKindOfClass:NSString.class] && ((NSString *)status).length
        ? status : (s.lastUpdatedAt > 0 ? @"ok" : @"idle");
    id err = dict[@"lastError"];
    s.lastError = [err isKindOfClass:NSString.class] && ((NSString *)err).length ? err : nil;

    NSMutableArray<FLEXingNetworkRule *> *rules = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    if ([dict[@"rules"] isKindOfClass:NSArray.class]) {
        for (id item in dict[@"rules"]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            FLEXingNetworkRule *rule = [FLEXingNetworkRule fromDictionary:item];
            if (!rule || rule.pattern.length == 0) continue;
            rule.source = @"subscription";
            rule.subscriptionID = s.subscriptionID;
            rule.subscriptionName = s.name;
            NSString *key = [rule dedupeKey];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [rules addObject:rule];
        }
    }
    s.rules = [rules copy];
    return s;
}

@end

#pragma mark - FLEXingNetworkRuleStore

@interface FLEXingNetworkRuleStore ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong) NSMutableArray<FLEXingNetworkRule *> *localStorage;
@property (nonatomic, strong) NSMutableArray<FLEXingNetworkSubscription *> *subscriptionStorage;
@property (nonatomic, assign) BOOL loadedOnce;
@end

static NSArray<NSString *> *FLEXingNetPathCandidates(NSString *resolvedPath) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (resolvedPath.length == 0) return candidates;
    NSString *realPath = nil;
    NSRange range = [resolvedPath rangeOfString:@"/var/mobile/Library/Preferences/"];
    if (range.location != NSNotFound) {
        realPath = [resolvedPath substringFromIndex:range.location];
        if ([realPath isEqualToString:resolvedPath]) realPath = nil;
    }
#ifdef FLEXING_MANAGER_APP
    if (realPath.length > 0) {
        for (NSString *prefix in FLEXingRootPrefixCandidates()) {
            if (prefix.length == 0) continue;
            NSString *jbrootPath = [prefix stringByAppendingString:realPath];
            if (![candidates containsObject:jbrootPath]) [candidates addObject:jbrootPath];
        }
    }
#endif
    if (resolvedPath.length > 0 && ![candidates containsObject:resolvedPath]) {
        [candidates addObject:resolvedPath];
    }
    if (realPath.length > 0 && ![candidates containsObject:realPath]) {
        [candidates addObject:realPath];
    }
    return candidates;
}

@implementation FLEXingNetworkRuleStore

+ (instancetype)sharedStore {
    static FLEXingNetworkRuleStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [[FLEXingNetworkRuleStore alloc] initPrivate];
    });
    return store;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _lock = [NSRecursiveLock new];
        _localStorage = [NSMutableArray array];
        _subscriptionStorage = [NSMutableArray array];
    }
    return self;
}

+ (NSString *)storePath {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.roothide.flexpatch.networkrules.json");
}

/// 注入到目标 App 的进程只有自己沙盒容器的写权限，共享 Preferences 目录会被沙盒拒绝。
/// 因此给注入进程额外准备一份「进程本地镜像」：在 FLEX 面板里添加的网络规则先写这里
/// 并立即生效，同时广播 Pending 通知，由管理 App 导入并合并回共享文件。
/// 独立 App 不返回本地路径：它必须写共享目录，规则才能对所有 App 生效。
+ (NSString *)processLocalStorePath {
#ifdef FLEXING_MANAGER_APP
    return @"";
#else
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return @"";
    return [library stringByAppendingPathComponent:FLEXingNetContainerMirrorRelativePath];
#endif
}

+ (CFAbsoluteTime)lastLocalWriteTime {
    return gFLEXingNetLastLocalWriteTime;
}

+ (NSArray<NSString *> *)storePathCandidates {
    NSMutableArray<NSString *> *candidates = [FLEXingNetPathCandidates([self storePath]) mutableCopy];
    // 注入侧：共享路径在前（能写就直接写共享文件），进程本地镜像兜底在后。
    // 管理 App 的 processLocalStorePath 为空串，不会把自己的容器混进候选。
    NSString *localPath = [self processLocalStorePath];
    if (localPath.length > 0 && ![candidates containsObject:localPath]) {
        [candidates addObject:localPath];
    }
    return candidates;
}

#ifdef FLEXING_MANAGER_APP
/// 容器根候选：优先用本 App 自己容器的上一级，再补常见挂载点（与 FLEXingRuleStore 同款）。
+ (NSArray<NSString *> *)containerRoots {
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    void (^addRoot)(NSString *) = ^(NSString *path) {
        if (path.length == 0) return;
        if (![roots containsObject:path]) [roots addObject:path];
    };
    NSString *home = NSHomeDirectory();
    NSString *parent = [home stringByDeletingLastPathComponent];
    if ([parent.lastPathComponent isEqualToString:@"Application"]) addRoot(parent);
    addRoot(@"/var/mobile/Containers/Data/Application");
    addRoot(@"/private/var/mobile/Containers/Data/Application");
    return roots;
}

/// 各 App 容器里的网络规则镜像路径：优先 LSApplicationWorkspace 的 dataContainerURL，
/// 拿不到时再用目录扫描兜底。
+ (NSArray<NSString *> *)pendingContainerStorePaths {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^addContainer)(NSString *) = ^(NSString *container) {
        if (container.length == 0) return;
        NSString *path = [container stringByAppendingPathComponent:FLEXingNetContainerMirrorRelativePath];
        if (![paths containsObject:path]) [paths addObject:path];
    };

    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSelector]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSelector])(workspaceClass, defaultSelector);
            if (workspace && [workspace respondsToSelector:listSelector]) {
                NSArray *proxies = ((id (*)(id, SEL))[workspace methodForSelector:listSelector])(workspace, listSelector);
                if (![proxies isKindOfClass:NSArray.class]) proxies = nil;
                for (id proxy in proxies) {
                    SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
                    if (![proxy respondsToSelector:containerSelector]) continue;
                    id containerURL = ((id (*)(id, SEL))[proxy methodForSelector:containerSelector])(proxy, containerSelector);
                    if ([containerURL isKindOfClass:NSURL.class]) {
                        addContainer([(NSURL *)containerURL path]);
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"[FlexPatch] 枚举应用容器失败（网络规则）：%@", exception.reason);
    }

    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *root in [self containerRoots]) {
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            addContainer([root stringByAppendingPathComponent:child]);
        }
    }
    return paths;
}
#endif

+ (NSUInteger)importPendingRulesFromContainers {
#ifdef FLEXING_MANAGER_APP
    FLEXingNetworkRuleStore *store = [self sharedStore];
    [store reloadFromDisk];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger imported = 0;
    for (NSString *path in [self pendingContainerStorePaths]) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length == 0) continue;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = json;
        NSArray *rawRules = [dict[@"networkRules"] isKindOfClass:NSArray.class]
            ? dict[@"networkRules"]
            : ([dict[@"localRules"] isKindOfClass:NSArray.class] ? dict[@"localRules"] : nil);
        if (![rawRules isKindOfClass:NSArray.class]) continue;
        NSMutableArray<FLEXingNetworkRule *> *rules = [NSMutableArray array];
        for (id item in rawRules) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            FLEXingNetworkRule *rule = [FLEXingNetworkRule fromDictionary:item];
            if (!rule || rule.pattern.length == 0 || [rule validationError] != nil) continue;
            rule.source = @"local";
            rule.subscriptionID = nil;
            rule.subscriptionName = nil;
            [rules addObject:rule];
        }
        if (rules.count == 0) continue;
        NSDictionary<NSString *, NSNumber *> *result = [store mergeLocalRules:rules];
        imported += [result[@"added"] unsignedIntegerValue];
        // 合并成功后删除容器镜像：共享文件成为唯一数据源，避免管理端删除规则后又被旧镜像复活。
        if ([result[@"ok"] boolValue]) {
            [fm removeItemAtPath:path error:nil];
        }
    }
    return imported;
#else
    return 0;
#endif
}

#pragma mark 磁盘读写

- (NSString *)_newestExistingPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSDate *date = attrs[NSFileModificationDate];
        if (!best || (date && [date compare:bestDate ?: [NSDate distantPast]] == NSOrderedDescending)) {
            best = path;
            bestDate = date;
        }
    }
    return best;
}

/// 解析单个存储文件，把规则 / 订阅追加到传入数组（调用方负责加锁）。
- (void)_loadStoreFileAtPath:(NSString *)path
                      locals:(NSMutableArray<FLEXingNetworkRule *> *)locals
               subscriptions:(NSMutableArray<FLEXingNetworkSubscription *> *)subs {
    if (path.length == 0) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return;
    NSDictionary *dict = json;
    NSArray *rawRules = [dict[@"networkRules"] isKindOfClass:NSArray.class]
        ? dict[@"networkRules"]
        : ([dict[@"localRules"] isKindOfClass:NSArray.class] ? dict[@"localRules"] : @[]);
    for (id item in rawRules) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        FLEXingNetworkRule *rule = [FLEXingNetworkRule fromDictionary:item];
        if (!rule || rule.pattern.length == 0) continue;
        rule.source = @"local";
        rule.subscriptionID = nil;
        rule.subscriptionName = nil;
        [locals addObject:rule];
    }
    if ([dict[@"subscriptions"] isKindOfClass:NSArray.class]) {
        for (id item in dict[@"subscriptions"]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            FLEXingNetworkSubscription *sub = [FLEXingNetworkSubscription fromDictionary:item];
            if (sub) [subs addObject:sub];
        }
    }
}

- (void)reloadFromDisk {
    [self.lock lock];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *localPath = [FLEXingNetworkRuleStore processLocalStorePath];
    NSMutableArray<FLEXingNetworkRule *> *locals = [NSMutableArray array];
    NSMutableArray<FLEXingNetworkSubscription *> *subs = [NSMutableArray array];

    if (localPath.length == 0) {
        // 管理 App：只有共享文件一份数据源，取最新的候选路径（兼容 rootless / roothide 挂载点）。
        NSString *path = [self _newestExistingPath];
        if (path.length > 0) [self _loadStoreFileAtPath:path locals:locals subscriptions:subs];
    } else {
        // 注入进程：共享文件（管理端下发）与容器镜像（FLEX 面板添加）并存。
        // 共享文件能读到时以它为底，再把镜像里的本地规则按去重键叠加（镜像覆盖同键），
        // 这样在 FLEX 面板加一条规则不会把该进程里的订阅规则冲掉；共享文件读不到时
        // 才完全退回镜像。
        NSString *sharedPath = nil;
        for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
            if ([path isEqualToString:localPath]) continue;
            if ([fm fileExistsAtPath:path]) { sharedPath = path; break; }
        }
        if (sharedPath) [self _loadStoreFileAtPath:sharedPath locals:locals subscriptions:subs];
        if ([fm fileExistsAtPath:localPath]) {
            NSMutableArray<FLEXingNetworkRule *> *mirrorLocals = [NSMutableArray array];
            NSMutableArray<FLEXingNetworkSubscription *> *mirrorSubs = [NSMutableArray array];
            [self _loadStoreFileAtPath:localPath locals:mirrorLocals subscriptions:mirrorSubs];
            for (FLEXingNetworkRule *rule in mirrorLocals) {
                NSString *key = [rule dedupeKey];
                NSUInteger existingIndex = NSNotFound;
                for (NSUInteger i = 0; i < locals.count; i++) {
                    if ([[locals[i] dedupeKey] isEqualToString:key]) { existingIndex = i; break; }
                }
                if (existingIndex != NSNotFound) locals[existingIndex] = rule;
                else [locals addObject:rule];
            }
            if (subs.count == 0 && mirrorSubs.count > 0) [subs addObjectsFromArray:mirrorSubs];
        }
    }

    self.localStorage = locals;
    self.subscriptionStorage = subs;
    self.loadedOnce = YES;
    [self.lock unlock];
}

- (void)_ensureLoadedLocked {
    if (!self.loadedOnce) {
        [self.lock unlock];
        [self reloadFromDisk];
        [self.lock lock];
    }
}

- (NSDictionary *)_snapshotDictionaryLocked {
    NSMutableArray *rules = [NSMutableArray arrayWithCapacity:self.localStorage.count];
    for (FLEXingNetworkRule *rule in self.localStorage) [rules addObject:[rule toDictionary]];
    NSMutableArray *subs = [NSMutableArray arrayWithCapacity:self.subscriptionStorage.count];
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) [subs addObject:[sub toDictionary]];
    return @{
        @"version": @1,
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
        @"networkRules": rules,
        @"subscriptions": subs,
    };
}

/// 调用方必须持有 lock。写入成功返回 YES；post=YES 时广播本地 + Darwin 通知。
- (BOOL)_persistLocked:(BOOL)post error:(NSError **)outError {
    NSDictionary *dict = [self _snapshotDictionaryLocked];
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&jsonError];
    if (!data) {
        if (outError) *outError = jsonError;
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL wrote = NO;
    BOOL wroteToProcessLocal = NO;
    NSError *lastError = nil;
    NSString *localPath = [FLEXingNetworkRuleStore processLocalStorePath];
    for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *writeError = nil;
        if ([data writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
            chmod(path.fileSystemRepresentation, 0666);
            wroteToProcessLocal = (localPath.length > 0 && [path isEqualToString:localPath]);
            // 容器镜像要允许管理 App（mobile uid）读取并在导入后清理，目录也要可遍历。
            if (wroteToProcessLocal) chmod(dir.fileSystemRepresentation, 0777);
            wrote = YES;
            break;
        }
        lastError = writeError;
    }
    if (!wrote) {
        if (outError) *outError = lastError ?: [NSError errorWithDomain:@"FLEXingNetworkStore"
                                                                  code:1
                                                              userInfo:@{NSLocalizedDescriptionKey: @"无法写入网络规则文件"}];
        return NO;
    }
    gFLEXingNetLastLocalWriteTime = CFAbsoluteTimeGetCurrent();
    if (post) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                             NULL, NULL, YES);
        if (wroteToProcessLocal) {
            // 注入侧退写到容器镜像：通知管理 App 扫描容器并合并回共享文件。
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 (__bridge CFStringRef)FLEXingNetworkRulesPendingNotification,
                                                 NULL, NULL, YES);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingNetworkRuleStoreDidChangeNotification
                                                                object:nil];
        });
    }
    return YES;
}

#pragma mark 读取

- (NSArray<FLEXingNetworkRule *> *)localRules {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSArray *copy = [self.localStorage copy];
    [self.lock unlock];
    return copy;
}

- (NSArray<FLEXingNetworkSubscription *> *)subscriptions {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSArray *copy = [self.subscriptionStorage copy];
    [self.lock unlock];
    return copy;
}

- (FLEXingNetworkSubscription *)subscriptionWithID:(NSString *)subscriptionID {
    if (subscriptionID.length == 0) return nil;
    [self.lock lock];
    [self _ensureLoadedLocked];
    FLEXingNetworkSubscription *found = nil;
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if ([sub.subscriptionID isEqualToString:subscriptionID]) { found = sub; break; }
    }
    [self.lock unlock];
    return found;
}

- (NSArray<FLEXingNetworkRule *> *)rulesForSubscriptionID:(NSString *)subscriptionID {
    return [self subscriptionWithID:subscriptionID].rules ?: @[];
}

- (NSArray<FLEXingNetworkRule *> *)allDisplayRules {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableArray<FLEXingNetworkRule *> *result = [NSMutableArray array];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        FLEXingNetworkRule *copy = [rule copy];
        copy.source = @"local";
        copy.subscriptionID = nil;
        copy.subscriptionName = nil;
        [result addObject:copy];
    }
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        for (FLEXingNetworkRule *rule in sub.rules) {
            FLEXingNetworkRule *copy = [rule copy];
            copy.source = @"subscription";
            copy.subscriptionID = sub.subscriptionID;
            copy.subscriptionName = sub.name;
            [result addObject:copy];
        }
    }
    [self.lock unlock];
    return [result copy];
}

- (NSArray<FLEXingNetworkRule *> *)effectiveRulesForBundle:(NSString *)bundleID {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableArray<FLEXingNetworkRule *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        if (![rule appliesToBundle:bundleID]) continue;
        FLEXingNetworkRule *copy = [rule copy];
        copy.source = @"local";
        copy.subscriptionID = nil;
        copy.subscriptionName = nil;
        [result addObject:copy];
        [seen addObject:[copy dedupeKey]];
    }
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if (!sub.enabled) continue;
        for (FLEXingNetworkRule *rule in sub.rules) {
            if (![rule appliesToBundle:bundleID]) continue;
            FLEXingNetworkRule *copy = [rule copy];
            copy.source = @"subscription";
            copy.subscriptionID = sub.subscriptionID;
            copy.subscriptionName = sub.name;
            NSString *key = [copy dedupeKey];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [result addObject:copy];
        }
    }
    [self.lock unlock];
    return [result copy];
}

- (NSUInteger)enabledLocalRuleCount {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSUInteger n = 0;
    for (FLEXingNetworkRule *rule in self.localStorage) if (rule.enabled) n++;
    [self.lock unlock];
    return n;
}

- (NSUInteger)totalRuleCount {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSUInteger n = self.localStorage.count;
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) n += sub.rules.count;
    [self.lock unlock];
    return n;
}

#pragma mark 本地规则 CRUD

- (BOOL)saveLocalRule:(FLEXingNetworkRule *)rule error:(NSError **)outError {
    if (!rule || rule.pattern.length == 0) {
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:2
                                                 userInfo:@{NSLocalizedDescriptionKey: @"规则内容不能为空"}];
        return NO;
    }
    [self.lock lock];
    [self _ensureLoadedLocked];
    FLEXingNetworkRule *stored = [rule copy];
    stored.source = @"local";
    stored.subscriptionID = nil;
    stored.subscriptionName = nil;
    stored.updatedAt = [[NSDate date] timeIntervalSince1970];
    if (stored.ruleUUID.length == 0) stored.ruleUUID = [NSUUID UUID].UUIDString;
    BOOL replaced = NO;
    for (NSUInteger i = 0; i < self.localStorage.count; i++) {
        if ([self.localStorage[i].ruleUUID isEqualToString:stored.ruleUUID]) {
            self.localStorage[i] = stored;
            replaced = YES;
            break;
        }
    }
    if (!replaced) [self.localStorage addObject:stored];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && !replaced) [self.localStorage removeLastObject];
    [self.lock unlock];
    return ok;
}

- (BOOL)_deleteLocalRuleLocked:(NSString *)uuid {
    if (uuid.length == 0) return NO;
    for (NSUInteger i = 0; i < self.localStorage.count; i++) {
        if ([self.localStorage[i].ruleUUID isEqualToString:uuid]) {
            [self.localStorage removeObjectAtIndex:i];
            return YES;
        }
    }
    return NO;
}

- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError **)outError {
    [self.lock lock];
    [self _ensureLoadedLocked];
    BOOL removed = [self _deleteLocalRuleLocked:uuid];
    BOOL ok = removed ? [self _persistLocked:YES error:outError] : NO;
    [self.lock unlock];
    return ok;
}

- (BOOL)setRuleEnabled:(BOOL)enabled
                  uuid:(NSString *)uuid
        subscriptionID:(NSString *)subscriptionID
                 error:(NSError **)outError {
    if (uuid.length == 0) return NO;
    [self.lock lock];
    [self _ensureLoadedLocked];
    BOOL found = NO;
    if (subscriptionID.length == 0) {
        for (FLEXingNetworkRule *rule in self.localStorage) {
            if ([rule.ruleUUID isEqualToString:uuid]) { rule.enabled = enabled; found = YES; break; }
        }
    } else {
        for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
            if (![sub.subscriptionID isEqualToString:subscriptionID]) continue;
            for (FLEXingNetworkRule *rule in sub.rules) {
                if ([rule.ruleUUID isEqualToString:uuid]) { rule.enabled = enabled; found = YES; break; }
            }
            break;
        }
    }
    BOOL ok = found ? [self _persistLocked:YES error:outError] : NO;
    [self.lock unlock];
    return ok;
}

- (NSDictionary<NSString *, NSNumber *> *)mergeLocalRules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSUInteger added = 0, updated = 0, skipped = 0;
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableDictionary<NSString *, FLEXingNetworkRule *> *byKey = [NSMutableDictionary dictionary];
    for (FLEXingNetworkRule *existing in self.localStorage) byKey[[existing dedupeKey]] = existing;

    for (FLEXingNetworkRule *incoming in rules ?: @[]) {
        if (![incoming isKindOfClass:FLEXingNetworkRule.class]) { skipped++; continue; }
        if ([incoming validationError] != nil) { skipped++; continue; }
        NSString *key = [incoming dedupeKey];
        FLEXingNetworkRule *existing = byKey[key];
        if (existing) {
            existing.type = incoming.type;
            existing.action = incoming.action;
            existing.pattern = incoming.pattern;
            existing.hostsIP = incoming.hostsIP;
            existing.priority = incoming.priority;
            existing.appScope = incoming.appScope ?: @"";
            if (incoming.note.length > 0) existing.note = incoming.note;
            existing.updatedAt = [[NSDate date] timeIntervalSince1970];
            updated++;
        } else {
            FLEXingNetworkRule *copy = [incoming copy];
            copy.ruleUUID = [NSUUID UUID].UUIDString;
            copy.source = @"local";
            copy.subscriptionID = nil;
            copy.subscriptionName = nil;
            copy.updatedAt = [[NSDate date] timeIntervalSince1970];
            [self.localStorage addObject:copy];
            byKey[key] = copy;
            added++;
        }
    }
    BOOL ok = (added + updated) > 0 ? [self _persistLocked:YES error:nil] : YES;
    [self.lock unlock];
    return @{@"added": @(added), @"updated": @(updated), @"skipped": @(skipped), @"ok": @(ok)};
}

#pragma mark 订阅 CRUD

- (BOOL)saveSubscription:(FLEXingNetworkSubscription *)subscription error:(NSError **)outError {
    if (!subscription || subscription.urlString.length == 0) {
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:3
                                                 userInfo:@{NSLocalizedDescriptionKey: @"订阅地址不能为空"}];
        return NO;
    }
    [self.lock lock];
    [self _ensureLoadedLocked];
    FLEXingNetworkSubscription *stored = [subscription copy];
    if (stored.subscriptionID.length == 0) stored.subscriptionID = [NSUUID UUID].UUIDString;
    if (stored.updateInterval <= 0) stored.updateInterval = FLEXingNetworkDefaultUpdateInterval;
    for (FLEXingNetworkRule *rule in stored.rules) {
        rule.source = @"subscription";
        rule.subscriptionID = stored.subscriptionID;
        rule.subscriptionName = stored.name;
    }
    BOOL replaced = NO;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:stored.subscriptionID]) {
            self.subscriptionStorage[i] = stored;
            replaced = YES;
            break;
        }
    }
    if (!replaced) [self.subscriptionStorage addObject:stored];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && !replaced) [self.subscriptionStorage removeLastObject];
    [self.lock unlock];
    return ok;
}

- (BOOL)deleteSubscriptionWithID:(NSString *)subscriptionID error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    [self.lock lock];
    [self _ensureLoadedLocked];
    BOOL removed = NO;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            [self.subscriptionStorage removeObjectAtIndex:i];
            removed = YES;
            break;
        }
    }
    BOOL ok = removed ? [self _persistLocked:YES error:outError] : NO;
    [self.lock unlock];
    return ok;
}

- (BOOL)setSubscriptionEnabled:(BOOL)enabled
                subscriptionID:(NSString *)subscriptionID
                         error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    [self.lock lock];
    [self _ensureLoadedLocked];
    BOOL found = NO;
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if ([sub.subscriptionID isEqualToString:subscriptionID]) {
            sub.enabled = enabled;
            found = YES;
            break;
        }
    }
    BOOL ok = found ? [self _persistLocked:YES error:outError] : NO;
    [self.lock unlock];
    return ok;
}

- (BOOL)finishUpdateForSubscriptionID:(NSString *)subscriptionID
                                rules:(NSArray<FLEXingNetworkRule *> *)newRules
                         errorMessage:(NSString *)errorMessage
                               atDate:(NSDate *)date
                                error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    NSTimeInterval now = date ? [date timeIntervalSince1970] : [[NSDate date] timeIntervalSince1970];
    [self.lock lock];
    [self _ensureLoadedLocked];
    FLEXingNetworkSubscription *target = nil;
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if ([sub.subscriptionID isEqualToString:subscriptionID]) { target = sub; break; }
    }
    if (!target) { [self.lock unlock]; return NO; }
    target.lastAttemptAt = now;
    if (errorMessage != nil) {
        // 失败：保留旧规则，记录错误并设置 15 分钟后重试
        target.lastStatus = @"error";
        target.lastError = errorMessage.length > 0 ? errorMessage : @"更新失败";
        target.nextUpdateAt = now + 15 * 60;
    } else {
        NSMutableDictionary<NSString *, NSNumber *> *oldEnabled = [NSMutableDictionary dictionary];
        for (FLEXingNetworkRule *old in target.rules) {
            oldEnabled[[old dedupeKey]] = @(old.enabled ? 1 : 0);
        }
        NSMutableArray<FLEXingNetworkRule *> *cleaned = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (FLEXingNetworkRule *incoming in newRules ?: @[]) {
            if (![incoming isKindOfClass:FLEXingNetworkRule.class]) continue;
            if ([incoming validationError] != nil) continue;
            FLEXingNetworkRule *copy = [incoming copy];
            copy.source = @"subscription";
            copy.subscriptionID = target.subscriptionID;
            copy.subscriptionName = target.name;
            copy.ruleUUID = [NSUUID UUID].UUIDString;
            NSString *key = [copy dedupeKey];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            NSNumber *oldState = oldEnabled[key];
            if (oldState) copy.enabled = oldState.boolValue;
            [cleaned addObject:copy];
        }
        target.rules = [cleaned copy];
        target.lastUpdatedAt = now;
        target.lastStatus = @"ok";
        target.lastError = nil;
        NSTimeInterval interval = target.updateInterval > 0 ? target.updateInterval : FLEXingNetworkDefaultUpdateInterval;
        target.nextUpdateAt = now + interval;
    }
    BOOL ok = [self _persistLocked:YES error:outError];
    [self.lock unlock];
    return ok;
}

- (NSDictionary<NSString *, NSNumber *> *)mergeSubscriptions:(NSArray<FLEXingNetworkSubscription *> *)subscriptions {
    NSUInteger added = 0, updated = 0, skipped = 0;
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableDictionary<NSString *, FLEXingNetworkSubscription *> *byURL = [NSMutableDictionary dictionary];
    for (FLEXingNetworkSubscription *existing in self.subscriptionStorage) {
        NSString *url = FLEXingNetStoreTrim(existing.urlString);
        if (url.length > 0) byURL[url] = existing;
    }
    for (FLEXingNetworkSubscription *incoming in subscriptions ?: @[]) {
        if (![incoming isKindOfClass:FLEXingNetworkSubscription.class]) { skipped++; continue; }
        NSString *url = FLEXingNetStoreTrim(incoming.urlString);
        if (url.length == 0) { skipped++; continue; }
        FLEXingNetworkSubscription *existing = byURL[url];
        if (existing) {
            if (incoming.name.length > 0) existing.name = incoming.name;
            if (incoming.updateInterval > 0) existing.updateInterval = incoming.updateInterval;
            NSMutableArray<FLEXingNetworkRule *> *merged = [existing.rules mutableCopy] ?: [NSMutableArray array];
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (FLEXingNetworkRule *r in merged) [seen addObject:[r dedupeKey]];
            for (FLEXingNetworkRule *r in incoming.rules) {
                NSString *key = [r dedupeKey];
                if ([seen containsObject:key]) continue;
                FLEXingNetworkRule *copy = [r copy];
                copy.ruleUUID = [NSUUID UUID].UUIDString;
                copy.source = @"subscription";
                copy.subscriptionID = existing.subscriptionID;
                copy.subscriptionName = existing.name;
                [merged addObject:copy];
                [seen addObject:key];
            }
            existing.rules = [merged copy];
            updated++;
        } else {
            FLEXingNetworkSubscription *copy = [incoming copy];
            copy.subscriptionID = [NSUUID UUID].UUIDString;
            copy.enabled = incoming.enabled;
            for (FLEXingNetworkRule *r in copy.rules) {
                r.source = @"subscription";
                r.subscriptionID = copy.subscriptionID;
                r.subscriptionName = copy.name;
            }
            [self.subscriptionStorage addObject:copy];
            byURL[url] = copy;
            added++;
        }
    }
    BOOL ok = (added + updated) > 0 ? [self _persistLocked:YES error:nil] : YES;
    [self.lock unlock];
    return @{@"added": @(added), @"updated": @(updated), @"skipped": @(skipped), @"ok": @(ok)};
}

#pragma mark 导入导出

- (NSDictionary<NSString *, id> *)exportBundleDictionary {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableArray *rules = [NSMutableArray arrayWithCapacity:self.localStorage.count];
    for (FLEXingNetworkRule *rule in self.localStorage) [rules addObject:[rule toDictionary]];
    NSMutableArray *subs = [NSMutableArray arrayWithCapacity:self.subscriptionStorage.count];
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) [subs addObject:[sub toDictionary]];
    NSDictionary *bundle = @{
        @"version": @1,
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
        @"networkRules": rules,
        @"localRules": rules,
        @"subscriptions": subs,
    };
    [self.lock unlock];
    return bundle;
}

+ (NSArray<FLEXingNetworkSubscription *> *)subscriptionsFromJSONObject:(id)json {
    NSMutableArray<FLEXingNetworkSubscription *> *subs = [NSMutableArray array];
    NSArray *raw = nil;
    if ([json isKindOfClass:NSArray.class]) raw = json;
    else if ([json isKindOfClass:NSDictionary.class] && [json[@"subscriptions"] isKindOfClass:NSArray.class]) {
        raw = json[@"subscriptions"];
    }
    for (id item in raw ?: @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = item;
        if (d[@"url"] == nil) continue;
        FLEXingNetworkSubscription *sub = [FLEXingNetworkSubscription fromDictionary:d];
        if (sub) [subs addObject:sub];
    }
    return [subs copy];
}

@end
