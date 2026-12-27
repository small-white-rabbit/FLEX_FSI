//
//  FLEXingNetworkRuleStore.m
//  FlexPatch — 网络规则 / 订阅源持久化
//

#import "FLEXingNetworkRuleStore.h"
#import "FLEXingConfig.h"
#import <sys/stat.h>
#import <math.h>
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

#ifdef FLEXING_MANAGER_APP
/// 管理端正在导入容器镜像（importPendingRulesFromContainers 持锁执行期间为 YES）：
/// 防止导入内部触发的写盘前吸收再次递归进入导入。
static BOOL gFLEXingNetImportInProgress = NO;
#endif

/// 注入进程容器里的镜像相对路径（相对容器根）：与管理 App 扫描容器时使用的相对路径保持一致。
static NSString * const FLEXingNetContainerMirrorRelativePath =
    @"Library/Preferences/com.roothide.flexpatch.networkrules.json";
/// 注入进程 Library 目录下的镜像相对路径（<容器>/Library/Preferences/…）。
/// 注意不能直接拼 FLEXingNetContainerMirrorRelativePath，否则会变成
/// <容器>/Library/Library/Preferences/…，管理端扫描容器时永远找不到。
static NSString * const FLEXingNetProcessLocalMirrorRelativePath =
    @"Preferences/com.roothide.flexpatch.networkrules.json";
/// 旧版注入进程误拼出的路径（<容器>/Library/Library/Preferences/…）：仅用于迁移与兼容扫描。
static NSString * const FLEXingNetLegacyContainerMirrorRelativePath =
    @"Library/Library/Preferences/com.roothide.flexpatch.networkrules.json";

static NSString *FLEXingNetStoreTrim(NSString *s) {
    if (![s isKindOfClass:NSString.class]) return @"";
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/// 规则作用域的归一化形式（与 FLEXingNetworkRule.normalizedAppScope 一致）。
static NSString *FLEXingNetStoreNormalizedScope(NSString *scope) {
    NSString *s = FLEXingNetStoreTrim(scope ?: @"");
    if ([s isEqualToString:@"*"] || [s isEqualToString:@"all"]) return @"";
    return s;
}

/// 快照写入时间：优先用文件内 savedAt（秒级双精度、单调递增语义），旧文件回退到文件 mtime。
/// 用内容里的时间而不是单纯依赖文件 mtime：容器镜像 / 共享文件可能落在不同挂载点、
/// 原子写 rename 或同一秒内连续写入，mtime 比较容易出现平局或倒挂。
static NSTimeInterval FLEXingNetSnapshotTimestamp(NSDictionary *dict, NSString *path) {
    if ([dict isKindOfClass:NSDictionary.class]) {
        id raw = dict[@"savedAt"];
        if ([raw respondsToSelector:@selector(doubleValue)]) {
            NSTimeInterval t = [raw doubleValue];
            if (t > 0) return t;
        }
    }
    if (path.length > 0) {
        NSDate *m = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        if (m) return [m timeIntervalSince1970];
    }
    return 0;
}

/// 读取一个存储文件的快照时间（不解析整份规则；文件不存在 / 损坏返回 0）。
static NSTimeInterval FLEXingNetStoreFileTimestamp(NSString *path) {
    if (path.length == 0) return 0;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) {
            return FLEXingNetSnapshotTimestamp(json, path);
        }
    }
    return FLEXingNetSnapshotTimestamp(nil, path);
}

/// 合并同一去重键的重复规则：管理端反复新建 / 导入可能留下同键多条规则（不同 UUID），
/// 导致列表里同一条规则一条开一条关、切一条另一条还是关。合并后保留 updatedAt 较新的一条，
/// 启停取并集（只要有一份启用，这条规则就算启用）。
static NSArray<FLEXingNetworkRule *> *FLEXingNetMergedRules(NSArray<FLEXingNetworkRule *> *rules) {
    if (rules.count < 2) return rules ?: @[];
    NSMutableArray<FLEXingNetworkRule *> *out = [NSMutableArray arrayWithCapacity:rules.count];
    NSMutableDictionary<NSString *, NSNumber *> *indexByKey = [NSMutableDictionary dictionary];
    for (FLEXingNetworkRule *rule in rules) {
        if (![rule isKindOfClass:FLEXingNetworkRule.class]) continue;
        NSString *key = [rule dedupeKey];
        if (key.length == 0) { [out addObject:rule]; continue; }
        NSNumber *idx = indexByKey[key];
        if (!idx) {
            indexByKey[key] = @(out.count);
            [out addObject:rule];
            continue;
        }
        NSUInteger i = idx.unsignedIntegerValue;
        FLEXingNetworkRule *existing = out[i];
        BOOL anyEnabled = existing.enabled || rule.enabled;
        if (rule.updatedAt > existing.updatedAt) {
            FLEXingNetworkRule *merged = [rule copy];
            merged.enabled = anyEnabled;
            out[i] = merged;
        } else {
            existing.enabled = anyEnabled;
        }
    }
    return [out copy];
}

/// 解析持久化的去重键数组：只保留非空字符串并去重，保持原顺序。
static NSArray<NSString *> *FLEXingNetUniqueKeyArray(id raw) {
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)raw) {
        if (![item isKindOfClass:NSString.class] || [(NSString *)item length] == 0) continue;
        if ([seen containsObject:item]) continue;
        [seen addObject:item];
        [out addObject:item];
    }
    return [out copy];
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
    s.deletedRuleKeys = @[];
    s.deletedMethodRuleKeys = @[];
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
    c.deletedRuleKeys = [self.deletedRuleKeys copy] ?: @[];
    c.deletedMethodRuleKeys = [self.deletedMethodRuleKeys copy] ?: @[];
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
        @"deletedRuleKeys": self.deletedRuleKeys ?: @[],
        @"deletedMethodRuleKeys": self.deletedMethodRuleKeys ?: @[],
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

    // 已删除的订阅规则记录：解析后用于过滤 rules，避免用户删掉的规则被旧数据带回来。
    s.deletedRuleKeys = FLEXingNetUniqueKeyArray(dict[@"deletedRuleKeys"]);
    s.deletedMethodRuleKeys = FLEXingNetUniqueKeyArray(dict[@"deletedMethodRuleKeys"]);
    NSSet<NSString *> *deletedSet = [NSSet setWithArray:s.deletedRuleKeys];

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
            if ([deletedSet containsObject:key]) continue;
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
/// 仅对某个 App 生效的启停覆盖：bundleID → dedupeKey → BOOL。
/// 只用于「全局规则在某一个 App 里单独关掉 / 打开」，不影响其它 App 与规则自身 enabled。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *appOverrideStorage;
/// 每个属主 App 已导入过的容器镜像快照时间（bundleID → savedAt）。
/// 用来区分「从未导入过的待合并镜像」与「已合并过的历史旧镜像」：即使管理端某次写盘把共享文件
/// 的 savedAt 刷得比待导入镜像更新，只要该属主的镜像时间大于这里记录的水位，导入时仍会合并它的
/// 覆盖表 / 专属规则启停，不再因为「比共享文件旧」就整份丢弃导致 FLEX 面板改动永久丢失。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *mirrorImportStorage;
/// 读到的快照里是否已带 mirrorImports 表（旧版本快照没有，首次升级时按旧规则只认比共享新的镜像，
/// 避免把升级前遗留的陈旧镜像当成待导入改动回滚当前状态）。
@property (nonatomic, assign) BOOL mirrorImportsKnown;
@property (nonatomic, assign) BOOL loadedOnce;
/// 内存数据版本号：每次成功写盘或 reloadFromDisk 自增，供 UI 判断是否需要重新拷贝规则 / 重建匹配器。
@property (nonatomic, assign) NSUInteger revision;
/// 本进程写盘时 savedAt 的单调下限：每次新快照的 savedAt 严格大于已见过的最大快照时间，
/// 保证「刚写入的修改」在共享文件 / 容器镜像仲裁里一定是最新的一份。
@property (nonatomic, assign) NSTimeInterval lastPersistStamp;
/// 本进程最近一次成功写盘所用快照的 savedAt（0 表示还没写过）。
/// reloadFromDisk 用它判断「磁盘上是否真的出现了比本进程这次写入更新的快照」：
/// 没有任何文件更新就直接沿用内存，避免刚切换的开关被并发导入的中间态 / 旧镜像回读成旧值。
@property (nonatomic, assign) NSTimeInterval lastWriteStamp;
/// 最近一次 reloadFromDisk 读到的快照信息（诊断用）。
@property (nonatomic, copy) NSString *lastSharedPath;
@property (nonatomic, assign) NSTimeInterval lastSharedSavedAt;
@property (nonatomic, assign) NSTimeInterval lastMirrorSavedAt;
@property (nonatomic, assign) BOOL lastReloadUsedMirror;
+ (void)relaxProcessLocalStoreFilePermissions;
- (NSDictionary<NSString *, NSNumber *> *)mergeLocalRules:(NSArray<FLEXingNetworkRule *> *)rules
                                   preferIncomingEnabled:(BOOL)preferIncomingEnabled;
- (NSDictionary<NSString *, NSNumber *> *)_mergeLocalRulesLocked:(NSArray<FLEXingNetworkRule *> *)rules
                                         preferIncomingEnabled:(BOOL)preferIncomingEnabled
                                                    ownerBundle:(NSString *)ownerBundle;
/// 用一份覆盖表替换单个 App 的覆盖项（其它 App 的覆盖原样保留），返回是否有变化（不落盘）。
- (BOOL)_replaceOverridesLockedForBundle:(NSString *)bundleID map:(nullable id)json;
/// 某个属主 App 已导入过的镜像水位（没有记录返回 0）。调用方无需持锁。
- (NSTimeInterval)_mirrorWatermarkForOwner:(NSString *)owner;
/// 启动 / 重载时写入 trace 的网络规则状态摘要（定位「某条规则重启后变回关闭」用）。
- (NSString *)diagnosticsTraceSummaryForBundle:(nullable NSString *)bundleID;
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

@synthesize revision = _revision;

- (NSUInteger)revision {
    [self.lock lock];
    NSUInteger r = _revision;
    [self.lock unlock];
    return r;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _lock = [NSRecursiveLock new];
        _localStorage = [NSMutableArray array];
        _subscriptionStorage = [NSMutableArray array];
        _appOverrideStorage = [NSMutableDictionary dictionary];
        _mirrorImportStorage = [NSMutableDictionary dictionary];
        // 注入进程启动即放开旧镜像文件的权限，管理 App 才能跨容器导入；管理端此调用是空操作。
        [FLEXingNetworkRuleStore relaxProcessLocalStoreFilePermissions];
    }
    return self;
}

/// 注入进程每次启动把本进程容器里的旧镜像权限放开，并把旧版误写到
/// <容器>/Library/Library/Preferences/… 的镜像迁回管理端可扫描的正确路径。
/// 属主是自己，chmod / 写入一定成功（管理端没有这个权限）。
+ (void)relaxProcessLocalStoreFilePermissions {
#ifndef FLEXING_MANAGER_APP
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = [self processLocalStorePath];
    if (path.length == 0) return;
    NSString *dir = [path stringByDeletingLastPathComponent];
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length > 0) {
        NSString *legacyPath = [library stringByAppendingPathComponent:FLEXingNetContainerMirrorRelativePath];
        if (FLEXingPathExists(legacyPath)) {
            NSDate *legacyDate = [fm attributesOfItemAtPath:legacyPath error:nil][NSFileModificationDate];
            NSDate *currentDate = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate];
            BOOL shouldMigrate = currentDate == nil ||
                (legacyDate && [legacyDate compare:currentDate] == NSOrderedDescending);
            if (shouldMigrate) {
                NSData *data = [NSData dataWithContentsOfFile:legacyPath];
                if (data.length > 0) {
                    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                    if ([data writeToFile:path options:NSDataWritingAtomic error:nil]) {
                        chmod(path.fileSystemRepresentation, 0666);
                        chmod(dir.fileSystemRepresentation, 0777);
                        [fm removeItemAtPath:legacyPath error:nil];
                    }
                }
            } else {
                [fm removeItemAtPath:legacyPath error:nil];
            }
        }
    }
    if (dir.length > 0 && FLEXingPathExists(dir)) {
        chmod(dir.fileSystemRepresentation, 0777);
    }
    if (FLEXingPathExists(path)) {
        chmod(path.fileSystemRepresentation, 0666);
    }
#endif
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
    return [library stringByAppendingPathComponent:FLEXingNetProcessLocalMirrorRelativePath];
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

/// 从容器目录推断它的属主 App（读容器元数据里的 MCMMetadataIdentifier）。
/// 目录扫描兜底路径拿不到 LSApplicationProxy 时用它判断镜像属于哪个 App。
static NSString *FLEXingNetContainerOwnerBundleID(NSString *container) {
    if (container.length == 0) return nil;
    NSString *metadata = [container stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:metadata];
    id identifier = [info isKindOfClass:NSDictionary.class] ? info[@"MCMMetadataIdentifier"] : nil;
    if ([identifier isKindOfClass:NSString.class] && [(NSString *)identifier length] > 0) {
        return identifier;
    }
    return nil;
}

/// 容器镜像路径列表的短期缓存：管理端每次写盘前都要快速判断是否存在更新的待导入镜像，
/// 枚举全部 App 容器（LSApplicationWorkspace + 目录扫描）开销较大，这里只缓存「容器路径列表」2 秒；
/// 镜像是否存在 / 时间戳每次仍实时读取。
static NSArray<NSDictionary *> *gFLEXingNetCachedContainerStores = nil;
static CFAbsoluteTime gFLEXingNetCachedContainerStoresAt = 0;

/// 各 App 容器里的网络规则镜像：优先 LSApplicationWorkspace 的 dataContainerURL，
/// 拿不到时再用目录扫描兜底。每项包含 path 与属主 bundle（可能为空串）。
/// 属主信息很关键：镜像里的「仅此 App 启停」覆盖表只是该 App 自己的视角，导入时只能取它自己那一份，
/// 否则一个 App 的旧镜像会把别的 App 刚切换的开关覆盖掉。
+ (NSArray<NSDictionary *> *)pendingContainerStores {
    CFAbsoluteTime cacheNow = CFAbsoluteTimeGetCurrent();
    if (gFLEXingNetCachedContainerStores && cacheNow >= gFLEXingNetCachedContainerStoresAt &&
        cacheNow - gFLEXingNetCachedContainerStoresAt < 2.0) {
        return gFLEXingNetCachedContainerStores;
    }
    NSMutableArray<NSDictionary *> *stores = [NSMutableArray array];
    NSSet<NSString *> *sharedPaths = [NSSet setWithArray:[self storePathCandidates]];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    void (^addContainer)(NSString *, NSString *) = ^(NSString *container, NSString *bundleID) {
        if (container.length == 0) return;
        NSString *owner = bundleID.length > 0 ? bundleID : FLEXingNetContainerOwnerBundleID(container);
        // 正确路径 + 旧版误写路径都扫：旧版镜像不必等目标 App 启动迁移也能导入。
        for (NSString *relative in @[FLEXingNetContainerMirrorRelativePath, FLEXingNetLegacyContainerMirrorRelativePath]) {
            NSString *path = [container stringByAppendingPathComponent:relative];
            // 系统 App 的 dataContainerURL 可能是 /var/mobile，拼出的路径正好就是共享文件本身。
            // 绝不能把它当成「容器镜像」读取：否则每轮同步都会误判有镜像待导入而触发写盘，
            // 还可能把共享文件本身当成镜像清理掉。
            if ([sharedPaths containsObject:path]) continue;
            if ([seenPaths containsObject:path]) continue;
            [seenPaths addObject:path];
            [stores addObject:@{@"path": path, @"bundle": owner ?: @""}];
        }
    };

    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        SEL bundleSelector = NSSelectorFromString(@"bundleIdentifier");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSelector]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSelector])(workspaceClass, defaultSelector);
            if (workspace && [workspace respondsToSelector:listSelector]) {
                NSArray *proxies = ((id (*)(id, SEL))[workspace methodForSelector:listSelector])(workspace, listSelector);
                if (![proxies isKindOfClass:NSArray.class]) proxies = nil;
                for (id proxy in proxies) {
                    SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
                    if (![proxy respondsToSelector:containerSelector]) continue;
                    id containerURL = ((id (*)(id, SEL))[proxy methodForSelector:containerSelector])(proxy, containerSelector);
                    if (![containerURL isKindOfClass:NSURL.class]) continue;
                    NSString *bundleID = nil;
                    if ([proxy respondsToSelector:bundleSelector]) {
                        id value = ((id (*)(id, SEL))[proxy methodForSelector:bundleSelector])(proxy, bundleSelector);
                        if ([value isKindOfClass:NSString.class]) bundleID = value;
                    }
                    addContainer([(NSURL *)containerURL path], bundleID);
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
            addContainer([root stringByAppendingPathComponent:child], nil);
        }
    }
    gFLEXingNetCachedContainerStores = [stores copy];
    gFLEXingNetCachedContainerStoresAt = CFAbsoluteTimeGetCurrent();
    return gFLEXingNetCachedContainerStores;
}
#endif

+ (NSUInteger)importPendingRulesFromContainers {
#ifdef FLEXING_MANAGER_APP
    FLEXingNetworkRuleStore *store = [self sharedStore];
    NSFileManager *fm = [NSFileManager defaultManager];

    [store.lock lock];
    gFLEXingNetImportInProgress = YES;
    [store reloadFromDisk];
    // 共享文件快照时间取所有候选里最新的一个（按文件内 savedAt，旧文件回退 mtime）。
    // 必须在持锁并重读之后计算：否则和另一轮导入 / 写盘交错时基准时间会过期。
    NSTimeInterval sharedModified = 0;
    for (NSString *candidate in [self storePathCandidates]) {
        NSTimeInterval t = FLEXingNetStoreFileTimestamp(candidate);
        if (t > sharedModified) sharedModified = t;
    }
    NSUInteger imported = 0;
    NSDictionary *snapshot = [store _fullStateSnapshotLocked];
    BOOL anyChange = NO;

    // 先收集所有容器镜像。每个镜像都是注入侧写出的完整快照：
    //   · 每个属主 App 只认它自己最新的那份镜像 —— 它的 enabled / 覆盖表才是该 App 的最新视角；
    //   · 判断镜像是否「待导入」不再只看它是否比共享文件新，而是看它是否比该属主 App 已导入过的
    //     水位（mirrorImports[bundle]）更新：管理端某次写盘可能把共享文件 savedAt 刷得比镜像还新
    //     （例如订阅到期刷新 / 竞态下的写盘），若仍按「比共享旧就整份丢弃」，FLEX 面板刚改的覆盖表 /
    //     专属规则启停会被当成 stale 删掉并永久丢失 —— 表现为重启后该规则又变回关闭；
    //   · 比水位旧（或等于水位）的镜像是已合并过的历史快照：整份忽略并清理。
    BOOL tableKnown = store.mirrorImportsKnown;
    NSMutableArray<NSDictionary *> *mirrors = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *staleMirrors = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *watermarkUpdates = [NSMutableDictionary dictionary];
    for (NSDictionary *containerStore in [self pendingContainerStores]) {
        NSString *path = containerStore[@"path"];
        NSString *owner = containerStore[@"bundle"] ?: @"";
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length == 0) continue;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *dict = json;
        // 容器属主取不到时（LSApplicationWorkspace / 容器元数据都失败）用镜像快照自带的 ownerBundle 兜底：
        // 属主为空会让该 App 的覆盖表替换与专属规则启停合并被整段跳过，管理端落盘时仍沿用共享文件里的
        // 旧状态（如旧的停用覆盖），表现为重启后规则又变回关闭。
        if (owner.length == 0) {
            id ob = dict[@"ownerBundle"];
            if ([ob isKindOfClass:NSString.class] && ((NSString *)ob).length > 0) owner = ob;
        }
        NSTimeInterval mirrorSavedAt = FLEXingNetSnapshotTimestamp(dict, path);
        if (mirrorSavedAt <= 0) {
            NSDate *mirrorModified = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate];
            if (mirrorModified) mirrorSavedAt = [mirrorModified timeIntervalSince1970];
        }
        NSString *ownerKey = owner.length > 0 ? owner : @"<unknown>";
        NSTimeInterval watermark = 0;
        NSNumber *storedWatermark = store.mirrorImportStorage[ownerKey];
        if (storedWatermark) watermark = storedWatermark.doubleValue;
        BOOL pending = mirrorSavedAt > watermark + 0.0005;
        if (pending && !tableKnown) {
            // 旧版本快照还没有 mirrorImports 水位表：首次升级只把「比共享新」或「与共享快照时间接近
            // （10 分钟内）」的镜像当成待导入改动，避免升级前遗留的陈旧镜像把当前状态回滚。
            pending = mirrorSavedAt > sharedModified + 0.0005 || mirrorSavedAt + 600 >= sharedModified;
        }
        if (!pending) {
            [staleMirrors addObject:@{@"path": path, @"modified": @(mirrorSavedAt)}];
            continue;
        }
        NSArray *rawRules = [dict[@"networkRules"] isKindOfClass:NSArray.class]
            ? dict[@"networkRules"]
            : ([dict[@"localRules"] isKindOfClass:NSArray.class] ? dict[@"localRules"] : @[]);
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
        BOOL hasOverrides = dict[@"appOverrides"] != nil;
        // 即使镜像里既没有规则也没有覆盖表也要收进来：导入后照样推进该属主水位并清理镜像文件，
        // 否则它会一直留在容器里被反复扫描。
        id overridesValue = hasOverrides ? dict[@"appOverrides"] : (id)[NSNull null];
        [mirrors addObject:@{
            @"path": path,
            @"bundle": owner,
            @"ownerKey": ownerKey,
            @"rules": rules,
            @"overrides": overridesValue,
            @"hasOverrides": @(hasOverrides),
            @"modified": @(mirrorSavedAt),
            @"newer": @(YES),
        }];
        NSNumber *existingUpdate = watermarkUpdates[ownerKey];
        if (!existingUpdate || mirrorSavedAt > existingUpdate.doubleValue) {
            watermarkUpdates[ownerKey] = @(mirrorSavedAt);
        }
    }

    // 按快照时间从新到旧排序：每个属主 App 只取它自己最新的那份镜像（规则 enabled / 覆盖表都以它为准）。
    // 不能拿其它 App 或更旧镜像里的副本覆盖：每个镜像都是完整快照，其它 App 的条目只是它上次读到共享
    // 文件时的旧副本，之前按扫描顺序取「权威镜像」会让一个 App 的旧副本把用户刚在别处改好的本地规则
    // （如自己加的 taobao.com）打回关闭，而订阅规则不参与镜像合并所以看起来正常。
    NSArray<NSDictionary *> *ordered = [mirrors sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = [a[@"modified"] doubleValue];
        double tb = [b[@"modified"] doubleValue];
        if (ta == tb) return NSOrderedSame;
        return ta > tb ? NSOrderedAscending : NSOrderedDescending;
    }];
    // 合并本地规则：
    //   · 新规则（任意镜像里第一次出现）按镜像内容新增，enabled 采用镜像值；
    //   · 已存在的专属规则（appScope == 属主 bundle）只认属主自己最新镜像里的 enabled
    //     （FLEX 面板里的专属规则开关直接改规则自身 enabled）；
    //   · 已存在的全局规则（appScope 为空）的 enabled 只由管理端 / 共享文件决定 ——
    //     FLEX 面板对全局规则只写「仅当前 App」覆盖，镜像里的 enabled 只是它上次读到的旧副本，
    //     拿它覆盖会把管理端 / 其它 App 面板刚改好的全局本地规则打回关闭。
    NSMutableSet<NSString *> *seenOwners = [NSMutableSet set];
    for (NSDictionary *mirror in ordered) {
        NSArray<FLEXingNetworkRule *> *rules = mirror[@"rules"];
        if (rules.count == 0) continue;
        NSString *owner = mirror[@"bundle"] ?: @"";
        NSString *ownerKey = owner.length > 0 ? owner : @"<unknown>";
        BOOL ownerNewest = ![seenOwners containsObject:ownerKey];
        [seenOwners addObject:ownerKey];
        BOOL preferIncomingEnabled = [mirror[@"newer"] boolValue] && ownerNewest;
        NSDictionary<NSString *, NSNumber *> *result =
            [store _mergeLocalRulesLocked:rules
                   preferIncomingEnabled:preferIncomingEnabled
                              ownerBundle:owner];
        imported += [result[@"added"] unsignedIntegerValue];
        if ([result[@"added"] unsignedIntegerValue] + [result[@"updated"] unsignedIntegerValue] > 0) {
            anyChange = YES;
        }
    }
    // 「仅此 App 启停」覆盖表按属主 App 分别替换，绝不整表替换：
    // 每个 App 的镜像里只有它自己那份覆盖是最新且可信的，其它 App 的条目只是它上次读到共享文件时的旧副本。
    // 之前整表替换会让某个 App 的旧镜像把别的 App 刚切换好的开关覆盖回关闭（表现为打开后自动关闭、
    // 删规则重加也没用），而且只有部分 App 命中，取决于谁的镜像恰好更新。
    NSMutableSet<NSString *> *replacedBundles = [NSMutableSet set];
    for (NSDictionary *mirror in ordered) {
        if (![mirror[@"newer"] boolValue]) continue;
        if (![mirror[@"hasOverrides"] boolValue]) continue;
        NSString *owner = mirror[@"bundle"];
        if (owner.length == 0 || [replacedBundles containsObject:owner]) continue;
        [replacedBundles addObject:owner];
        // mirror[@"overrides"] 是完整的 appOverrides 表（bundle -> {ruleKey: bool}），
        // 这里只取属主 App 自己的那一份；之前把整表传进去，value 全是字典，
        // _replaceOverridesLockedForBundle: 识别不出 bool 会当成空表，把该 App 的覆盖整份清掉。
        id overridesTable = mirror[@"overrides"];
        id ownerMap = [overridesTable isKindOfClass:NSDictionary.class] ? overridesTable[owner] : nil;
        if ([store _replaceOverridesLockedForBundle:owner map:ownerMap]) anyChange = YES;
    }

    // 推进每个属主的镜像导入水位：随快照落盘，之后同属主更旧的镜像都视为已合并过的历史快照。
    // 水位变化本身也要落盘（即使规则 / 覆盖表没有变化），否则同一份镜像会被反复当成待导入。
    for (NSString *ownerKey in watermarkUpdates) {
        NSNumber *old = store.mirrorImportStorage[ownerKey];
        NSNumber *nowStamp = watermarkUpdates[ownerKey];
        if (!old || nowStamp.doubleValue > old.doubleValue) {
            store.mirrorImportStorage[ownerKey] = nowStamp;
            anyChange = YES;
        }
    }
    if (watermarkUpdates.count > 0 && !store.mirrorImportsKnown) {
        // 首次写出水位表：让下一次导入改用精确水位判定（不再走升级兼容窗口）。
        store.mirrorImportsKnown = YES;
        anyChange = YES;
    }

    // 所有镜像在内存里合并完只落盘一次、广播一次，避免 N 个镜像触发 N 轮写盘 + Darwin 通知风暴。
    // 写盘前再核对一次共享文件：如果导入期间另一个进程（管理端 / 注入侧）刚写了更新的共享文件，
    // 本次合并结果已经过期，放弃写盘并保留镜像，等下一次同步重新导入，避免用旧快照把新状态盖掉。
    NSTimeInterval sharedNow = 0;
    for (NSString *candidate in [self storePathCandidates]) {
        NSTimeInterval t = FLEXingNetStoreFileTimestamp(candidate);
        if (t > sharedNow) sharedNow = t;
    }
    if (anyChange && sharedNow > sharedModified + 0.0005) {
        [store _restoreFullStateLocked:snapshot];
        gFLEXingNetImportInProgress = NO;
        [store.lock unlock];
        return 0;
    }
    // 关键：落盘沿用「参与合并的最新快照时间」，不能用当前时间 now 当新 savedAt。
    // 注入侧刚写入的容器镜像时间戳一定比共享文件新；若管理端导入时把 savedAt 刷成 now（比镜像还新），
    // 注入侧下一次 reload 就会把共享文件当成更新的一份，用旧状态把刚打开的开关压回去，
    // 而它的新镜像又因为比共享旧而被永久忽略 → 表现为「怎么点都自动关闭」。
    NSTimeInterval persistSavedAt = sharedModified;
    for (NSDictionary *mirror in mirrors) {
        NSTimeInterval t = [mirror[@"modified"] doubleValue];
        if (t > persistSavedAt) persistSavedAt = t;
    }
    BOOL ok = YES;
    if (anyChange) ok = [store _persistLocked:YES savedAt:persistSavedAt error:nil];
    if (!ok) {
        [store _restoreFullStateLocked:snapshot];
        gFLEXingNetImportInProgress = NO;
        [store.lock unlock];
        return 0;
    }
    FLEXingTraceLaunch(@"netrules.import",
        [NSString stringWithFormat:@"mirrors=%lu stale=%lu changed=%d savedAt=%.3f owners=%@",
            (unsigned long)mirrors.count,
            (unsigned long)staleMirrors.count,
            anyChange ? 1 : 0,
            persistSavedAt,
            [replacedBundles.allObjects componentsJoinedByString:@","]]);
    gFLEXingNetImportInProgress = NO;
    [store.lock unlock];
    // 只删除本次实际读到的那个版本；如果导入期间该 App 又写了更新的镜像，保留给下一轮导入。
    NSMutableArray<NSDictionary *> *cleanup = [NSMutableArray arrayWithArray:mirrors];
    [cleanup addObjectsFromArray:staleMirrors];
    for (NSDictionary *mirror in cleanup) {
        NSString *path = mirror[@"path"];
        NSTimeInterval importedStamp = [mirror[@"modified"] doubleValue];
        NSTimeInterval currentStamp = FLEXingNetStoreFileTimestamp(path);
        if (importedStamp <= 0 || fabs(currentStamp - importedStamp) < 0.0005) {
            [fm removeItemAtPath:path error:nil];
        }
    }
    return imported;
#else
    return 0;
#endif
}

#ifdef FLEXING_MANAGER_APP
/// 共享文件当前最新快照时间（各候选路径取最大）。
+ (NSTimeInterval)_newestSharedSnapshotTimestamp {
    NSTimeInterval newest = 0;
    for (NSString *candidate in [self storePathCandidates]) {
        NSTimeInterval t = FLEXingNetStoreFileTimestamp(candidate);
        if (t > newest) newest = t;
    }
    return newest;
}

/// 是否存在尚未导入的容器镜像（管理端写盘前快速判断用）。
/// 以每个属主 App 的镜像导入水位为准：只要镜像比水位新就算待导入（即使它已经比共享文件旧 ——
/// 那是管理端某次写盘把共享 savedAt 刷到镜像之后的时间倒挂，不导入就会把 FLEX 面板的改动丢掉）。
/// 属主未知时退回「比共享文件新」的旧判据（导入时还会用镜像自带的 ownerBundle 兜底识别属主）。
+ (BOOL)hasNewerPendingContainerMirror {
    FLEXingNetworkRuleStore *store = [self sharedStore];
    NSTimeInterval sharedModified = [self _newestSharedSnapshotTimestamp];
    for (NSDictionary *containerStore in [self pendingContainerStores]) {
        NSString *path = containerStore[@"path"];
        if (!FLEXingPathExists(path)) continue;
        NSTimeInterval t = FLEXingNetStoreFileTimestamp(path);
        NSString *owner = containerStore[@"bundle"] ?: @"";
        if (owner.length > 0) {
            NSTimeInterval watermark = [store _mirrorWatermarkForOwner:owner];
            if (t > watermark + 0.0005) return YES;
        } else if (t > sharedModified + 0.0005) {
            return YES;
        }
    }
    return NO;
}
#endif

/// 管理端任何写盘动作之前调用：先把比共享文件更新的容器镜像（FLEX 面板刚改的启停 / 覆盖）
/// 导入合并，避免本次写盘用过期内存生成新的 savedAt，把待导入镜像打成「旧快照」而永久丢失改动
/// （表现为 FLEX 面板里刚打开的全局规则重启后又自动关闭，而订阅规则不受影响）。
/// 注入侧为空操作。
+ (void)absorbPendingMirrorsBeforeWrite {
#ifdef FLEXING_MANAGER_APP
    if (gFLEXingNetImportInProgress) return;
    if (![self hasNewerPendingContainerMirror]) return;
    [self importPendingRulesFromContainers];
#endif
}

#pragma mark 磁盘读写

- (NSString *)_newestExistingPath {
    NSString *best = nil;
    NSTimeInterval bestTime = 0;
    for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
        if (!FLEXingPathExists(path)) continue;
        NSTimeInterval t = FLEXingNetStoreFileTimestamp(path);
        if (!best || t > bestTime) {
            best = path;
            bestTime = t;
        }
    }
    return best;
}

/// 解析单个存储文件，把规则 / 订阅 / 仅此 App 启停覆盖追加到传入容器（调用方负责加锁）。
/// savedAt 回传该快照的写入时间（文件内 savedAt 字段，缺省回退到文件 mtime，统一为 Unix 秒）。
- (void)_loadStoreFileAtPath:(NSString *)path
                      locals:(NSMutableArray<FLEXingNetworkRule *> *)locals
               subscriptions:(NSMutableArray<FLEXingNetworkSubscription *> *)subs
                   overrides:(NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *)overrides
               mirrorImports:(NSMutableDictionary<NSString *, NSNumber *> *)mirrorImports
            mirrorImportsFound:(BOOL *)outMirrorImportsFound
                     savedAt:(NSTimeInterval *)outSavedAt {
    if (outSavedAt) *outSavedAt = 0;
    if (outMirrorImportsFound) *outMirrorImportsFound = NO;
    if (path.length == 0) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![json isKindOfClass:NSDictionary.class]) return;
    NSDictionary *dict = json;
    if (outSavedAt) *outSavedAt = FLEXingNetSnapshotTimestamp(dict, path);
    // 每属主镜像导入水位表：只增不减地并入（同一属主取更大值），避免旧快照里的水位把新水位回退。
    if (mirrorImports && [dict[@"mirrorImports"] isKindOfClass:NSDictionary.class]) {
        if (outMirrorImportsFound) *outMirrorImportsFound = YES;
        NSDictionary *rawImports = dict[@"mirrorImports"];
        for (id ownerKey in rawImports) {
            if (![ownerKey isKindOfClass:NSString.class]) continue;
            id value = rawImports[ownerKey];
            if (![value respondsToSelector:@selector(doubleValue)]) continue;
            NSTimeInterval stamp = [value doubleValue];
            if (stamp <= 0) continue;
            NSNumber *existing = mirrorImports[ownerKey];
            if (!existing || stamp > existing.doubleValue) {
                mirrorImports[ownerKey] = @(stamp);
            }
        }
    }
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
    if (overrides && [dict[@"appOverrides"] isKindOfClass:NSDictionary.class]) {
        NSDictionary *rawOverrides = dict[@"appOverrides"];
        for (id bundleKey in rawOverrides) {
            if (![bundleKey isKindOfClass:NSString.class]) continue;
            NSDictionary *map = rawOverrides[bundleKey];
            if (![map isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary<NSString *, NSNumber *> *dst = overrides[bundleKey];
            if (!dst) {
                dst = [NSMutableDictionary dictionary];
                overrides[bundleKey] = dst;
            }
            for (id ruleKey in map) {
                if (![ruleKey isKindOfClass:NSString.class]) continue;
                id value = map[ruleKey];
                if ([value respondsToSelector:@selector(boolValue)]) {
                    dst[ruleKey] = @([value boolValue]);
                }
            }
        }
    }
}

- (void)reloadFromDisk {
    [self.lock lock];
    // 本进程刚成功写盘、且磁盘上没有任何比那次写入更新的快照时，内存就是最新状态，直接用内存。
    // 这一步是「开关打开后立刻被弹回关闭」的兜底：管理端导入 / 另一个 App 的镜像 / 原子写的中间态
    // 都可能在毫秒级内出现一份内容更旧但时间戳相同的文件，重读会把刚写入的启停状态覆盖回去。
    if (self.loadedOnce && self.lastWriteStamp > 0) {
        NSTimeInterval newest = 0;
        for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
            NSTimeInterval t = FLEXingNetStoreFileTimestamp(path);
            if (t > newest) newest = t;
        }
        if (newest <= self.lastWriteStamp + 0.0005) {
            [self.lock unlock];
            return;
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *localPath = [FLEXingNetworkRuleStore processLocalStorePath];
    NSMutableArray<FLEXingNetworkRule *> *locals = [NSMutableArray array];
    NSMutableArray<FLEXingNetworkSubscription *> *subs = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *overrides = [NSMutableDictionary dictionary];

    if (localPath.length == 0) {
        // 管理 App：只有共享文件一份数据源，取最新的候选路径（兼容 rootless / roothide 挂载点）。
        NSString *path = [self _newestExistingPath];
        NSTimeInterval sharedSaved = 0;
        BOOL importsFound = NO;
        if (path.length > 0) {
            [self _loadStoreFileAtPath:path
                                locals:locals
                         subscriptions:subs
                             overrides:overrides
                         mirrorImports:self.mirrorImportStorage
                  mirrorImportsFound:&importsFound
                               savedAt:&sharedSaved];
        }
        if (importsFound) self.mirrorImportsKnown = YES;
        self.lastSharedPath = path ?: @"";
        self.lastSharedSavedAt = sharedSaved;
        self.lastMirrorSavedAt = 0;
        self.lastReloadUsedMirror = NO;
        if (sharedSaved > self.lastPersistStamp) self.lastPersistStamp = sharedSaved;
    } else {
        // 注入进程：共享文件（管理端下发）与容器镜像（FLEX 面板写入）各是一份完整快照。
        // 规则按 dedupeKey 合并（镜像里 FLEX 面板新增的规则要保留），但：
        //   · 同一条规则的 enabled 以更新的那份快照为准（按文件内 savedAt 比较，不看 mtime，
        //     避免不同挂载点 / 原子写 / 同秒写入导致时间倒挂）；
        //   · 「仅此 App 启停」覆盖表整表以更新的那份为准，绝不做叠加合并 —— 否则在 FLEX 面板里
        //     把规则打开（= 删掉该 App 的停用 override）后，共享文件里旧的 override 会被镜像
        //     叠回来，表现就是「开关一打开立刻自动关闭、怎么点都没效果」。
        NSString *sharedPath = nil;
        NSTimeInterval sharedDate = 0;
        for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
            if ([path isEqualToString:localPath]) continue;
            if (!FLEXingPathExists(path)) continue;
            NSTimeInterval date = FLEXingNetStoreFileTimestamp(path);
            if (!sharedPath || date > sharedDate) {
                sharedPath = path;
                sharedDate = date;
            }
        }
        NSMutableArray<FLEXingNetworkRule *> *sharedLocals = [NSMutableArray array];
        NSMutableArray<FLEXingNetworkSubscription *> *sharedSubs = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *sharedOverrides = [NSMutableDictionary dictionary];
        BOOL sharedImportsFound = NO;
        BOOL mirrorImportsFound = NO;
        if (sharedPath) [self _loadStoreFileAtPath:sharedPath locals:sharedLocals subscriptions:sharedSubs overrides:sharedOverrides mirrorImports:self.mirrorImportStorage mirrorImportsFound:&sharedImportsFound savedAt:&sharedDate];
        BOOL sharedHasData = sharedLocals.count > 0 || sharedSubs.count > 0 || sharedOverrides.count > 0;

        NSMutableArray<FLEXingNetworkRule *> *mirrorLocals = [NSMutableArray array];
        NSMutableArray<FLEXingNetworkSubscription *> *mirrorSubs = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *mirrorOverrides = [NSMutableDictionary dictionary];
        NSTimeInterval mirrorDate = 0;
        if (FLEXingPathExists(localPath)) {
            [self _loadStoreFileAtPath:localPath locals:mirrorLocals subscriptions:mirrorSubs overrides:mirrorOverrides mirrorImports:self.mirrorImportStorage mirrorImportsFound:&mirrorImportsFound savedAt:&mirrorDate];
        }
        if (sharedImportsFound || mirrorImportsFound) self.mirrorImportsKnown = YES;
        BOOL mirrorHasData = mirrorLocals.count > 0 || mirrorSubs.count > 0 || mirrorOverrides.count > 0;
        BOOL mirrorNewer = mirrorHasData && (!sharedHasData || mirrorDate > sharedDate);
        self.lastSharedPath = sharedPath ?: @"";
        self.lastSharedSavedAt = sharedDate;
        self.lastMirrorSavedAt = mirrorDate;
        self.lastReloadUsedMirror = mirrorNewer;
        NSTimeInterval maxSeenStamp = MAX(sharedDate, mirrorDate);
        if (maxSeenStamp > self.lastPersistStamp) self.lastPersistStamp = maxSeenStamp;

        if (mirrorNewer) {
            // 镜像更新：以镜像快照为准（含 enabled 与覆盖表），共享文件只补镜像没有的规则
            locals = [mirrorLocals mutableCopy];
            subs = mirrorSubs.count > 0 ? mirrorSubs : sharedSubs;
            overrides = mirrorOverrides;
            for (FLEXingNetworkRule *rule in sharedLocals) {
                NSString *key = [rule dedupeKey];
                BOOL exists = NO;
                for (FLEXingNetworkRule *existing in locals) {
                    if ([[existing dedupeKey] isEqualToString:key]) { exists = YES; break; }
                }
                if (!exists) [locals addObject:rule];
            }
        } else {
            // 共享文件更新（或镜像为空）：以共享文件快照为准，同键规则保留共享文件的 enabled 与覆盖表。
            // 只有镜像不比共享旧（同一时刻写入，例如注入进程同时写了共享文件与镜像）时才补它独有的规则；
            // 旧镜像不能把管理端已删除的规则补回来。
            locals = sharedLocals;
            subs = sharedSubs.count > 0 ? sharedSubs : mirrorSubs;
            overrides = sharedOverrides;
            if (mirrorHasData && mirrorDate + 0.0005 >= sharedDate) {
                for (FLEXingNetworkRule *rule in mirrorLocals) {
                    NSString *key = [rule dedupeKey];
                    BOOL exists = NO;
                    for (FLEXingNetworkRule *existing in locals) {
                        if ([[existing dedupeKey] isEqualToString:key]) { exists = YES; break; }
                    }
                    if (!exists) [locals addObject:rule];
                }
            }
        }
    }

    // 同一去重键的重复规则合并成一条（旧版本 / 管理端重复新建可能留下多份）。
    locals = [FLEXingNetMergedRules(locals) mutableCopy];
    for (FLEXingNetworkSubscription *sub in subs) {
        if (sub.rules.count > 1) sub.rules = FLEXingNetMergedRules(sub.rules);
    }
    self.localStorage = locals;
    self.subscriptionStorage = subs;
    self.appOverrideStorage = overrides;
    self.loadedOnce = YES;
    _revision += 1;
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
    return [self _snapshotDictionaryLockedWithSavedAt:0];
}

/// forcedSavedAt > 0 时用指定时间作为 savedAt（管理端导入镜像时沿用参与合并的最新快照时间，
/// 不把「落盘时的当前时间」写成新快照时间，避免把注入侧刚写入的更新镜像判成旧快照）。
- (NSDictionary *)_snapshotDictionaryLockedWithSavedAt:(NSTimeInterval)forcedSavedAt {
    NSMutableArray *rules = [NSMutableArray arrayWithCapacity:self.localStorage.count];
    NSMutableDictionary<NSString *, FLEXingNetworkRule *> *ruleByKey = [NSMutableDictionary dictionary];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        [rules addObject:[rule toDictionary]];
        NSString *key = [rule dedupeKey];
        if (key.length > 0 && !ruleByKey[key]) ruleByKey[key] = rule;
    }
    NSMutableArray *subs = [NSMutableArray arrayWithCapacity:self.subscriptionStorage.count];
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        [subs addObject:[sub toDictionary]];
        for (FLEXingNetworkRule *rule in sub.rules) {
            NSString *key = [rule dedupeKey];
            if (key.length > 0 && !ruleByKey[key]) ruleByKey[key] = rule;
        }
    }
    // 仅此 App 启停覆盖：只保留仍存在、且确实需要覆盖的规则键：
    //   · 删规则后残留的无效覆盖丢掉；
    //   · 专属规则（appScope == 该 bundle）只认自身 enabled，覆盖对它没有意义，顺手清理旧残留。
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *overrides = [NSMutableDictionary dictionary];
    for (NSString *bundleKey in self.appOverrideStorage) {
        NSMutableDictionary<NSString *, NSNumber *> *filtered = [NSMutableDictionary dictionary];
        NSString *normalizedBundle = FLEXingNetStoreTrim(bundleKey);
        for (NSString *ruleKey in self.appOverrideStorage[bundleKey]) {
            FLEXingNetworkRule *rule = ruleByKey[ruleKey];
            if (!rule) continue;
            NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
            if (scope.length > 0 && [scope isEqualToString:normalizedBundle]) continue;
            filtered[ruleKey] = self.appOverrideStorage[bundleKey][ruleKey];
        }
        if (filtered.count > 0) overrides[bundleKey] = [filtered copy];
    }
    // savedAt 严格递增：大于已见过的任何快照时间，确保本次写入在后续仲裁（注入侧 reload /
    // 管理端导入）里一定是最新的一份，不会刚改完就被另一份同秒快照压回去。
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval savedAt;
    if (forcedSavedAt > 0) {
        savedAt = forcedSavedAt;
        if (savedAt > self.lastPersistStamp) self.lastPersistStamp = savedAt;
    } else {
        if (now <= self.lastPersistStamp) now = self.lastPersistStamp + 0.001;
        self.lastPersistStamp = now;
        savedAt = now;
    }
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithDictionary:@{
        @"version": @1,
        @"updatedAt": @(now),
        @"savedAt": @(savedAt),
        @"networkRules": rules,
        @"subscriptions": subs,
        @"appOverrides": overrides,
    }];
    // 每属主镜像导入水位表：随快照一起落盘，管理端下次导入据此判断某个容器镜像是「待合并的新改动」
    // 还是「已合并过的历史旧快照」，避免共享文件 savedAt 被写新后把待导入镜像当成 stale 丢弃。
    if (self.mirrorImportStorage.count > 0 || self.mirrorImportsKnown) {
        dict[@"mirrorImports"] = [self.mirrorImportStorage copy];
    }
#ifndef FLEXING_MANAGER_APP
    // 容器镜像的属主标识兜底：管理端扫描容器拿不到属主 bundle 时（LSApplicationWorkspace /
    // 容器元数据都取不到），用镜像内自带的 ownerBundle 判断该镜像属于哪个 App，
    // 否则该 App 的「仅此 App 启停」覆盖表 / 专属规则启停会因属主未知而被跳过。
    NSString *ownerBundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (ownerBundle.length > 0) dict[@"ownerBundle"] = ownerBundle;
#endif
    return [dict copy];
}

/// 调用方必须持有 lock。写入成功返回 YES；post=YES 时广播本地 + Darwin 通知。
- (BOOL)_persistLocked:(BOOL)post error:(NSError **)outError {
    return [self _persistLocked:post savedAt:0 error:outError];
}

/// savedAt > 0 时用指定时间作为快照 savedAt（管理端导入镜像专用，见 importPendingRulesFromContainers）。
- (BOOL)_persistLocked:(BOOL)post savedAt:(NSTimeInterval)forcedSavedAt error:(NSError **)outError {
    NSDictionary *dict = [self _snapshotDictionaryLockedWithSavedAt:forcedSavedAt];
    NSError *jsonError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&jsonError];
    if (!data) {
        if (outError) *outError = jsonError;
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL wroteShared = NO;
    BOOL wroteToProcessLocal = NO;
    NSError *lastError = nil;
    NSString *localPath = [FLEXingNetworkRuleStore processLocalStorePath];

    for (NSString *path in [FLEXingNetworkRuleStore storePathCandidates]) {
        if (localPath.length > 0 && [path isEqualToString:localPath]) continue;
        NSString *dir = [path stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *writeError = nil;
        if ([data writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
            chmod(path.fileSystemRepresentation, 0666);
            wroteShared = YES;
            // 不 break：roothide / rootless 下同一份共享文件可能有多个候选挂载路径
            // （jbroot 前缀路径与 /var/mobile/... 真实路径），全部写一遍，
            // 避免管理端写 A 路径、注入进程读 B 路径导致两边状态不一致。
        } else {
            lastError = writeError;
        }
    }

#ifndef FLEXING_MANAGER_APP
    // 注入进程：无论共享目录写没写成功，都在本进程沙盒留一份完整镜像。
    // 管理 App 依赖扫描各 App 容器导入 FLEX 面板里新增的规则（绕开 jbroot 前缀差异），
    // 只写共享文件时容器里没有文件，管理端可能永远读不到新规则。
    // 镜像在共享文件之后写，修改时间不早于共享文件，管理端据此判断哪边的启停更新。
    if (localPath.length > 0) {
        NSString *dir = [localPath stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *mirrorError = nil;
        if ([data writeToFile:localPath options:NSDataWritingAtomic error:&mirrorError]) {
            chmod(localPath.fileSystemRepresentation, 0666);
            // 容器镜像要允许管理 App（mobile uid）读取并在导入后清理，目录也要可遍历。
            chmod(dir.fileSystemRepresentation, 0777);
            wroteToProcessLocal = YES;
        } else {
            NSLog(@"[FlexPatch] 网络规则写入容器镜像失败（%@）：%@",
                  localPath, mirrorError.localizedDescription ?: @"未知错误");
        }
    }
#endif

    BOOL wrote = wroteShared;
#ifndef FLEXING_MANAGER_APP
    // 注入进程写不了共享目录时，容器镜像已经写好，规则在本 App 内仍会生效。
    if (!wrote && wroteToProcessLocal) wrote = YES;
#endif
    if (!wrote) {
        if (outError) *outError = lastError ?: [NSError errorWithDomain:@"FLEXingNetworkStore"
                                                                  code:1
                                                              userInfo:@{NSLocalizedDescriptionKey: @"无法写入网络规则文件"}];
        return NO;
    }
    gFLEXingNetLastLocalWriteTime = CFAbsoluteTimeGetCurrent();
    // 记下本次落盘的快照时间：后续 reloadFromDisk 只有在磁盘上出现更新的快照时才重读，
    // 否则沿用内存，保证「本进程刚切换的启停」不会被旧快照回读覆盖。
    id savedAtValue = dict[@"savedAt"];
    if ([savedAtValue respondsToSelector:@selector(doubleValue)]) {
        NSTimeInterval stamp = [savedAtValue doubleValue];
        if (stamp > self.lastWriteStamp) self.lastWriteStamp = stamp;
    }
    _revision += 1;
    if (post) [self _postRulesChangeWithMirror:wroteToProcessLocal];
    return YES;
}

- (void)_postRulesChangeWithMirror:(BOOL)wroteToProcessLocal {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                         NULL, NULL, YES);
    if (wroteToProcessLocal) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingNetworkRulesPendingNotification,
                                             NULL, NULL, YES);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingNetworkRuleStoreDidChangeNotification
                                                            object:nil];
    });
}

#pragma mark 写盘失败回滚辅助（调用方必须持有 lock）

- (NSArray<FLEXingNetworkRule *> *)_deepCopiedRules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSMutableArray<FLEXingNetworkRule *> *copies = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingNetworkRule *r in rules) [copies addObject:[r copy]];
    return [copies copy];
}

- (FLEXingNetworkSubscription *)_deepCopiedSubscription:(FLEXingNetworkSubscription *)sub {
    FLEXingNetworkSubscription *c = [sub copy];
    c.rules = [self _deepCopiedRules:sub.rules];
    return c;
}

- (NSDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *)_deepCopiedOverrides {
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *overrides =
        [NSMutableDictionary dictionaryWithCapacity:self.appOverrideStorage.count];
    for (NSString *bundle in self.appOverrideStorage) {
        overrides[bundle] = [self.appOverrideStorage[bundle] mutableCopy];
    }
    return overrides;
}

/// 记录与启停相关的全部内存状态（规则 enabled 与「仅此 App」覆盖表），写盘失败时回滚。
- (NSDictionary *)_enabledStateSnapshotLocked {
    NSMutableArray<NSNumber *> *local = [NSMutableArray arrayWithCapacity:self.localStorage.count];
    for (FLEXingNetworkRule *r in self.localStorage) [local addObject:@(r.enabled)];
    NSMutableArray<NSArray<NSNumber *> *> *subs = [NSMutableArray arrayWithCapacity:self.subscriptionStorage.count];
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        NSMutableArray<NSNumber *> *arr = [NSMutableArray arrayWithCapacity:sub.rules.count];
        for (FLEXingNetworkRule *r in sub.rules) [arr addObject:@(r.enabled)];
        [subs addObject:[arr copy]];
    }
    return @{@"local": [local copy], @"subs": [subs copy], @"overrides": [self _deepCopiedOverrides]};
}

- (void)_restoreEnabledStateLocked:(NSDictionary *)snapshot {
    NSArray<NSNumber *> *local = snapshot[@"local"];
    for (NSUInteger i = 0; i < self.localStorage.count && i < local.count; i++) {
        self.localStorage[i].enabled = local[i].boolValue;
    }
    NSArray<NSArray<NSNumber *> *> *subs = snapshot[@"subs"];
    for (NSUInteger i = 0; i < self.subscriptionStorage.count && i < subs.count; i++) {
        FLEXingNetworkSubscription *sub = self.subscriptionStorage[i];
        NSArray<NSNumber *> *arr = subs[i];
        for (NSUInteger j = 0; j < sub.rules.count && j < arr.count; j++) {
            sub.rules[j].enabled = arr[j].boolValue;
        }
    }
    [self.appOverrideStorage removeAllObjects];
    NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *overrides = snapshot[@"overrides"];
    for (NSString *bundle in overrides) {
        self.appOverrideStorage[bundle] = [overrides[bundle] mutableCopy];
    }
}

/// 完整内存快照（本地规则 / 订阅 / 覆盖表），合并类批量写盘失败时整体回滚。
- (NSDictionary *)_fullStateSnapshotLocked {
    NSMutableArray<FLEXingNetworkSubscription *> *subs =
        [NSMutableArray arrayWithCapacity:self.subscriptionStorage.count];
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        [subs addObject:[self _deepCopiedSubscription:sub]];
    }
    return @{
        @"local": [self _deepCopiedRules:self.localStorage],
        @"subs": [subs copy],
        @"overrides": [self _deepCopiedOverrides],
        @"mirrorImports": [self.mirrorImportStorage mutableCopy] ?: @{},
        @"mirrorImportsKnown": @(self.mirrorImportsKnown),
    };
}

- (void)_restoreFullStateLocked:(NSDictionary *)snapshot {
    NSArray<FLEXingNetworkRule *> *locals = snapshot[@"local"];
    if (locals) [self.localStorage setArray:locals];
    NSArray<FLEXingNetworkSubscription *> *subs = snapshot[@"subs"];
    if (subs) [self.subscriptionStorage setArray:subs];
    [self.appOverrideStorage removeAllObjects];
    NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *overrides = snapshot[@"overrides"];
    for (NSString *bundle in overrides) {
        self.appOverrideStorage[bundle] = [overrides[bundle] mutableCopy];
    }
    NSDictionary<NSString *, NSNumber *> *imports = snapshot[@"mirrorImports"];
    [self.mirrorImportStorage removeAllObjects];
    if ([imports isKindOfClass:NSDictionary.class]) {
        for (NSString *owner in imports) {
            id value = imports[owner];
            if ([value respondsToSelector:@selector(doubleValue)]) {
                self.mirrorImportStorage[owner] = @([value doubleValue]);
            }
        }
    }
    id known = snapshot[@"mirrorImportsKnown"];
    if ([known respondsToSelector:@selector(boolValue)]) self.mirrorImportsKnown = [known boolValue];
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

/// 调用方必须持有 lock。解析某条规则对指定 App 的实际生效状态：
/// 专属规则只认规则自身 enabled；全局 / 订阅规则才看「仅此 App 启停」覆盖。
- (BOOL)_effectiveEnabledLocked:(FLEXingNetworkRule *)rule bundle:(NSString *)bundleID {
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    if (bundle.length > 0) {
        NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
        if (scope.length > 0 && [scope isEqualToString:bundle]) return rule.enabled;
        NSNumber *override = self.appOverrideStorage[bundle][[rule dedupeKey]];
        if (override) return override.boolValue;
    }
    return rule.enabled;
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
        copy.enabled = [self _effectiveEnabledLocked:rule bundle:bundleID];
        NSString *localKey = [copy dedupeKey];
        if ([seen containsObject:localKey]) continue;
        [seen addObject:localKey];
        [result addObject:copy];
    }
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if (!sub.enabled) continue;
        for (FLEXingNetworkRule *rule in sub.rules) {
            if (![rule appliesToBundle:bundleID]) continue;
            FLEXingNetworkRule *copy = [rule copy];
            copy.source = @"subscription";
            copy.subscriptionID = sub.subscriptionID;
            copy.subscriptionName = sub.name;
            copy.enabled = [self _effectiveEnabledLocked:rule bundle:bundleID];
            NSString *key = [copy dedupeKey];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [result addObject:copy];
        }
    }
    [self.lock unlock];
    return [result copy];
}

- (NSArray<FLEXingNetworkRule *> *)displayRulesForBundle:(NSString *)bundleID {
    // 展示口径与生效口径完全一致（本地规则 + 已启用订阅，含停用项与按 App 覆盖后的 enabled）。
    return [self effectiveRulesForBundle:bundleID];
}

- (NSArray<NSString *> *)allScopedBundleIdentifiers {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^collect)(FLEXingNetworkRule *) = ^(FLEXingNetworkRule *rule) {
        NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
        if (scope.length == 0 || [seen containsObject:scope]) return;
        [seen addObject:scope];
        [result addObject:scope];
    };
    for (FLEXingNetworkRule *rule in self.localStorage) collect(rule);
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        for (FLEXingNetworkRule *rule in sub.rules) collect(rule);
    }
    [self.lock unlock];
    return [result copy];
}

- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)effectiveRuleCountsForBundles:(NSArray<NSString *> *)bundleIDs {
    if (bundleIDs.count == 0) return @{};
    [self.lock lock];
    [self _ensureLoadedLocked];

    NSMutableArray<NSString *> *bundles = [NSMutableArray array];
    NSMutableArray<NSString *> *trimmedBundles = [NSMutableArray array];
    NSMutableSet<NSString *> *seenBundles = [NSMutableSet set];
    for (id raw in bundleIDs) {
        if (![raw isKindOfClass:NSString.class]) continue;
        NSString *bundle = (NSString *)raw;
        if ([seenBundles containsObject:bundle]) continue;
        [seenBundles addObject:bundle];
        [bundles addObject:bundle];
        [trimmedBundles addObject:FLEXingNetStoreTrim(bundle)];
    }
    NSUInteger count = bundles.count;
    if (count == 0) {
        [self.lock unlock];
        return @{};
    }

    NSMutableArray<NSNumber *> *totals = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *enableds = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSMutableSet<NSString *> *> *seenKeys = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        [totals addObject:@0];
        [enableds addObject:@0];
        [seenKeys addObject:[NSMutableSet set]];
    }

    // 与 effectiveRulesForBundle: 同口径：本地规则先入 seen（同键覆盖订阅，即使本地已停用），
    // 只统计已启用订阅；启用状态按规则自身 / 该 App 的覆盖表解析。
    void (^accumulate)(FLEXingNetworkRule *) = ^(FLEXingNetworkRule *rule) {
        NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
        NSString *key = [rule dedupeKey];
        BOOL ownEnabled = rule.enabled;
        for (NSUInteger i = 0; i < count; i++) {
            NSString *bundle = bundles[i];
            if (scope.length > 0 && (bundle.length == 0 || ![scope isEqualToString:bundle])) continue;
            NSMutableSet<NSString *> *keys = seenKeys[i];
            if ([keys containsObject:key]) continue;
            [keys addObject:key];
            totals[i] = @(totals[i].unsignedIntegerValue + 1);
            BOOL effective = ownEnabled;
            NSString *trimmed = trimmedBundles[i];
            if (scope.length > 0 && [scope isEqualToString:trimmed]) {
                effective = ownEnabled;
            } else if (trimmed.length > 0) {
                NSNumber *override = self.appOverrideStorage[trimmed][key];
                if (override) effective = override.boolValue;
            }
            if (effective) enableds[i] = @(enableds[i].unsignedIntegerValue + 1);
        }
    };
    for (FLEXingNetworkRule *rule in self.localStorage) accumulate(rule);
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if (!sub.enabled) continue;
        for (FLEXingNetworkRule *rule in sub.rules) accumulate(rule);
    }

    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *result =
        [NSMutableDictionary dictionaryWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        result[bundles[i]] = @{ @"total": totals[i], @"enabled": enableds[i] };
    }
    [self.lock unlock];
    return [result copy];
}

- (NSString *)diagnosticsSummaryForBundle:(NSString *)bundleID ruleKey:(NSString *)ruleKey {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    FLEXingNetworkRule *match = nil;
    NSString *where = @"nil";
    if (ruleKey.length > 0) {
        for (FLEXingNetworkRule *r in self.localStorage) {
            if ([[r dedupeKey] isEqualToString:ruleKey]) { match = r; where = @"local"; break; }
        }
        if (!match) {
            for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
                for (FLEXingNetworkRule *r in sub.rules) {
                    if ([[r dedupeKey] isEqualToString:ruleKey]) { match = r; where = @"sub"; break; }
                }
                if (match) break;
            }
        }
    }
    NSNumber *override = (bundle.length > 0 && ruleKey.length > 0)
        ? self.appOverrideStorage[bundle][ruleKey] : nil;
    NSString *summary = [NSString stringWithFormat:
        @"where=%@ enabled=%d scope=%@ override=%@ local=%lu subs=%lu sharedAt=%.3f mirrorAt=%.3f usedMirror=%d sharedPath=%@",
        where,
        match ? (match.enabled ? 1 : 0) : -1,
        match.appScope ?: @"-",
        override ? (override.boolValue ? @"YES" : @"NO") : @"-",
        (unsigned long)self.localStorage.count,
        (unsigned long)self.subscriptionStorage.count,
        self.lastSharedSavedAt,
        self.lastMirrorSavedAt,
        self.lastReloadUsedMirror ? 1 : 0,
        self.lastSharedPath ?: @"-"];
    [self.lock unlock];
    return summary;
}

- (NSTimeInterval)_mirrorWatermarkForOwner:(NSString *)owner {
    if (owner.length == 0) return 0;
    [self.lock lock];
    NSNumber *value = self.mirrorImportStorage[owner];
    NSTimeInterval stamp = value ? value.doubleValue : 0;
    [self.lock unlock];
    return stamp;
}

/// 启动 / 重载时写入 trace 的网络规则状态摘要（一行，定位「某条规则重启后变回关闭」用）：
/// 本地规则数 / 生效数、订阅数 / 订阅规则数、当前 App 的覆盖条数、共享与镜像快照时间、是否用了镜像、
/// 水位表是否已知与当前 App 的水位，以及本地规则明细（key|enabled|scope|override）。
- (NSString *)diagnosticsTraceSummaryForBundle:(NSString *)bundleID {
    [self.lock lock];
    [self _ensureLoadedLocked];
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    NSUInteger localOn = 0;
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    NSUInteger detailLimit = 8;
    NSDictionary<NSString *, NSNumber *> *bundleOverrides =
        bundle.length > 0 ? self.appOverrideStorage[bundle] : nil;
    for (FLEXingNetworkRule *rule in self.localStorage) {
        BOOL effective = bundle.length > 0
            ? [self _effectiveEnabledLocked:rule bundle:bundle]
            : rule.enabled;
        if (effective) localOn++;
        if (details.count < detailLimit) {
            NSString *key = [rule dedupeKey] ?: @"";
            if (key.length > 40) key = [[key substringToIndex:40] stringByAppendingString:@"…"];
            NSNumber *ov = bundleOverrides[[rule dedupeKey]];
            [details addObject:[NSString stringWithFormat:@"%@|%d|%@|%@",
                key,
                effective ? 1 : 0,
                FLEXingNetStoreNormalizedScope(rule.appScope),
                ov ? (ov.boolValue ? @"YES" : @"NO") : @"-"]];
        }
    }
    NSUInteger subRuleCount = 0;
    NSUInteger enabledSubs = 0;
    for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
        if (sub.enabled) enabledSubs++;
        subRuleCount += sub.rules.count;
    }
    NSNumber *watermark = bundle.length > 0 ? self.mirrorImportStorage[bundle] : nil;
    NSString *summary = [NSString stringWithFormat:
        @"bundle=%@ local=%lu localOn=%lu subs=%lu enabledSubs=%lu subRules=%lu overrides=%lu sharedAt=%.3f mirrorAt=%.3f usedMirror=%d watermark=%.3f importsKnown=%d localDetail=[%@]",
        bundle.length > 0 ? bundle : @"-",
        (unsigned long)self.localStorage.count,
        (unsigned long)localOn,
        (unsigned long)self.subscriptionStorage.count,
        (unsigned long)enabledSubs,
        (unsigned long)subRuleCount,
        (unsigned long)bundleOverrides.count,
        self.lastSharedSavedAt,
        self.lastMirrorSavedAt,
        self.lastReloadUsedMirror ? 1 : 0,
        watermark ? watermark.doubleValue : 0,
        self.mirrorImportsKnown ? 1 : 0,
        [details componentsJoinedByString:@";"]];
    [self.lock unlock];
    return summary;
}

/// 调用方必须持有 lock。删掉某个 App 对某条规则的启停覆盖。
- (void)_removeOverrideLockedForBundle:(NSString *)bundle key:(NSString *)key {
    if (bundle.length == 0 || key.length == 0) return;
    NSMutableDictionary<NSString *, NSNumber *> *map = self.appOverrideStorage[bundle];
    if (!map) return;
    [map removeObjectForKey:key];
    if (map.count == 0) [self.appOverrideStorage removeObjectForKey:bundle];
}

/// 调用方必须持有 lock。删掉所有 App 对某条规则的启停覆盖（规则总开关变化时清空旧的分 App 覆盖）。
- (void)_removeOverrideLockedForKey:(NSString *)key {
    if (key.length == 0) return;
    for (NSString *bundle in self.appOverrideStorage.allKeys) {
        NSMutableDictionary<NSString *, NSNumber *> *map = self.appOverrideStorage[bundle];
        [map removeObjectForKey:key];
        if (map.count == 0) [self.appOverrideStorage removeObjectForKey:bundle];
    }
}

/// 调用方必须持有 lock。把单条规则按 App 启停写进内存（不落盘）：
/// 专属规则直接改自身 enabled 并清掉该 App 的残留覆盖；全局规则 / 订阅规则写该 App 的覆盖表。
/// 找不到规则时返回 NO。
- (BOOL)_applyRuleEnabledLocked:(BOOL)enabled
                           rule:(FLEXingNetworkRule *)rule
                          bundle:(NSString *)bundle {
    if (!rule) return NO;
    NSString *key = [rule dedupeKey];
    if (key.length == 0) return NO;
    NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
    BOOL dedicated = bundle.length > 0 && [scope isEqualToString:bundle];
    BOOL isSubscription = rule.subscriptionID.length > 0 && ![rule.source isEqualToString:@"local"];

    // 先在存储里找到对应规则对象：优先 UUID；UUID 对不上（例如镜像合并时换过 UUID、旧数据没写 UUID）
    // 时按去重键兜底，避免「开关一拨就弹回 + 保存失败」。
    FLEXingNetworkRule *stored = nil;
    if (isSubscription) {
        for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
            if (![sub.subscriptionID isEqualToString:rule.subscriptionID]) continue;
            if (rule.ruleUUID.length > 0) {
                for (FLEXingNetworkRule *r in sub.rules) {
                    if ([r.ruleUUID isEqualToString:rule.ruleUUID]) { stored = r; break; }
                }
            }
            if (!stored) {
                for (FLEXingNetworkRule *r in sub.rules) {
                    if ([[r dedupeKey] isEqualToString:key]) { stored = r; break; }
                }
            }
            break;
        }
    } else {
        if (rule.ruleUUID.length > 0) {
            for (FLEXingNetworkRule *r in self.localStorage) {
                if ([r.ruleUUID isEqualToString:rule.ruleUUID]) { stored = r; break; }
            }
        }
        if (!stored) {
            for (FLEXingNetworkRule *r in self.localStorage) {
                if ([[r dedupeKey] isEqualToString:key]) { stored = r; break; }
            }
        }
    }
    if (!stored) return NO;

    if (bundle.length == 0 || dedicated) {
        stored.enabled = enabled;
        // 同键重复规则（若内存里仍有）一并同步，避免只改到其中一份。
        for (FLEXingNetworkRule *r in self.localStorage) {
            if ([[r dedupeKey] isEqualToString:key]) r.enabled = enabled;
        }
        for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
            for (FLEXingNetworkRule *r in sub.rules) {
                if ([[r dedupeKey] isEqualToString:key]) r.enabled = enabled;
            }
        }
        // 专属规则只认自身开关：清掉可能残留的该 App 覆盖，防止旧覆盖把刚打开的开关压回关闭。
        if (bundle.length > 0) [self _removeOverrideLockedForBundle:bundle key:key];
        else [self _removeOverrideLockedForKey:key];
        return YES;
    }

    // 全局规则：只写该 App 的独立覆盖，其它 App 不受影响。
    if (enabled == stored.enabled) {
        [self _removeOverrideLockedForBundle:bundle key:key];
    } else {
        NSMutableDictionary<NSString *, NSNumber *> *map = self.appOverrideStorage[bundle];
        if (!map) {
            map = [NSMutableDictionary dictionary];
            self.appOverrideStorage[bundle] = map;
        }
        map[key] = @(enabled);
    }
    return YES;
}

- (BOOL)setRuleEnabled:(BOOL)enabled
               forRule:(FLEXingNetworkRule *)rule
              bundleID:(NSString *)bundleID
                 error:(NSError **)outError {
    if (!rule) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    [self.lock lock];
    // 改之前先读盘：注入进程内存可能落后于共享文件（管理端刚改过、或镜像刚被导入），
    // 不先重载就会拿旧快照落盘，把管理端的改动（或刚被清掉的 override）又写回去。
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _enabledStateSnapshotLocked];
    BOOL found = [self _applyRuleEnabledLocked:enabled rule:rule bundle:bundle];
    if (!found) {
        [self.lock unlock];
        if (outError) {
            *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:4
                                        userInfo:@{NSLocalizedDescriptionKey: @"规则不存在（可能已被删除或订阅已更新）"}];
        }
        return NO;
    }
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) [self _restoreEnabledStateLocked:snapshot];
    [self.lock unlock];
    return ok;
}

- (BOOL)setRulesEnabled:(BOOL)enabled
               forRules:(NSArray<FLEXingNetworkRule *> *)rules
               bundleID:(NSString *)bundleID
                  error:(NSError **)outError {
    if (rules.count == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    [self.lock lock];
    // 同上：批量启停前先读盘，避免用过期内存覆盖管理端 / 镜像的最新状态。
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _enabledStateSnapshotLocked];
    NSUInteger applied = 0;
    for (FLEXingNetworkRule *rule in rules) {
        if ([self _applyRuleEnabledLocked:enabled rule:rule bundle:bundle]) applied += 1;
    }
    if (applied == 0) {
        [self.lock unlock];
        if (outError) {
            *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:4
                                        userInfo:@{NSLocalizedDescriptionKey: @"规则不存在（可能已被删除或订阅已更新）"}];
        }
        return NO;
    }
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) [self _restoreEnabledStateLocked:snapshot];
    [self.lock unlock];
    return ok;
}

/// 调用方必须持有 lock。只替换某个 App 自己的覆盖项，其它 App 的覆盖保持不变，返回是否有变化（不落盘）。
- (BOOL)_replaceOverridesLockedForBundle:(NSString *)bundleID map:(id)json {
    NSString *bundle = FLEXingNetStoreTrim(bundleID ?: @"");
    if (bundle.length == 0) return NO;
    NSMutableDictionary<NSString *, NSNumber *> *rebuilt = [NSMutableDictionary dictionary];
    // 兼容调用方传完整 appOverrides 表（bundle -> {ruleKey: bool}）或只传该 App 的 map。
    if ([json isKindOfClass:NSDictionary.class] && ((NSDictionary *)json)[bundle] &&
        [((NSDictionary *)json)[bundle] isKindOfClass:NSDictionary.class]) {
        json = ((NSDictionary *)json)[bundle];
    }
    if ([json isKindOfClass:NSDictionary.class]) {
        for (id ruleKey in (NSDictionary *)json) {
            if (![ruleKey isKindOfClass:NSString.class]) continue;
            id value = ((NSDictionary *)json)[ruleKey];
            if (![value respondsToSelector:@selector(boolValue)]) continue;
            rebuilt[ruleKey] = @([value boolValue]);
        }
    }
    NSDictionary<NSString *, NSNumber *> *current = self.appOverrideStorage[bundle] ?: @{};
    if ([current isEqualToDictionary:rebuilt]) return NO;
    if (rebuilt.count == 0) {
        [self.appOverrideStorage removeObjectForKey:bundle];
    } else {
        self.appOverrideStorage[bundle] = rebuilt;
    }
    return YES;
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
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkRule *stored = [rule copy];
    stored.source = @"local";
    stored.subscriptionID = nil;
    stored.subscriptionName = nil;
    stored.updatedAt = [[NSDate date] timeIntervalSince1970];
    if (stored.ruleUUID.length == 0) stored.ruleUUID = [NSUUID UUID].UUIDString;
    BOOL replaced = NO;
    NSUInteger replacedIndex = NSNotFound;
    FLEXingNetworkRule *previousRule = nil;
    for (NSUInteger i = 0; i < self.localStorage.count; i++) {
        if ([self.localStorage[i].ruleUUID isEqualToString:stored.ruleUUID]) {
            previousRule = self.localStorage[i];
            replacedIndex = i;
            self.localStorage[i] = stored;
            replaced = YES;
            break;
        }
    }
    if (!replaced) {
        // 同一条规则（相同去重键）已存在但 UUID 不同：复用已有 UUID 覆盖它，
        // 不再新增一条重复规则（否则列表里会出现两条同内容规则、一条开一条关）。
        NSString *storedKey = [stored dedupeKey];
        if (storedKey.length > 0) {
            for (NSUInteger i = 0; i < self.localStorage.count; i++) {
                if ([[self.localStorage[i] dedupeKey] isEqualToString:storedKey]) {
                    previousRule = self.localStorage[i];
                    replacedIndex = i;
                    stored.ruleUUID = previousRule.ruleUUID;
                    self.localStorage[i] = stored;
                    replaced = YES;
                    break;
                }
            }
        }
    }
    if (!replaced) [self.localStorage addObject:stored];
    // 规则自身总开关被改过，或新建了一条开启的规则：清掉各 App 残留的旧覆盖，
    // 避免「管理端已开启 / 重新添加后仍被 App 里旧的停用覆盖关着」。
    if (stored.enabled && (!replaced || (previousRule && previousRule.enabled != stored.enabled))) {
        [self _removeOverrideLockedForKey:[stored dedupeKey]];
    }
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) {
        if (!replaced) {
            [self.localStorage removeLastObject];
        } else if (previousRule && replacedIndex < self.localStorage.count) {
            self.localStorage[replacedIndex] = previousRule;
        }
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError **)outError {
    if (uuid.length == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSUInteger removedIndex = NSNotFound;
    FLEXingNetworkRule *removedRule = nil;
    for (NSUInteger i = 0; i < self.localStorage.count; i++) {
        if ([self.localStorage[i].ruleUUID isEqualToString:uuid]) {
            removedIndex = i;
            removedRule = self.localStorage[i];
            break;
        }
    }
    if (removedIndex == NSNotFound) {
        [self.lock unlock];
        return NO;
    }
    [self.localStorage removeObjectAtIndex:removedIndex];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && removedRule) {
        [self.localStorage insertObject:removedRule
                                atIndex:MIN(removedIndex, self.localStorage.count)];
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)setRuleEnabled:(BOOL)enabled
                  uuid:(NSString *)uuid
        subscriptionID:(NSString *)subscriptionID
                 error:(NSError **)outError {
    if (uuid.length == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    // 改之前先读盘：管理端内存可能落后于共享文件（注入侧镜像刚导入 / 另一页面刚改过），
    // 不先重载就会用旧快照覆盖刚写入的启停状态。
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _enabledStateSnapshotLocked];
    BOOL found = NO;
    BOOL changed = NO;
    NSString *changedKey = nil;
    if (subscriptionID.length == 0) {
        for (FLEXingNetworkRule *rule in self.localStorage) {
            if ([rule.ruleUUID isEqualToString:uuid]) {
                if (rule.enabled != enabled) { changed = YES; changedKey = [rule dedupeKey]; }
                rule.enabled = enabled;
                found = YES;
                break;
            }
        }
    } else {
        for (FLEXingNetworkSubscription *sub in self.subscriptionStorage) {
            if (![sub.subscriptionID isEqualToString:subscriptionID]) continue;
            for (FLEXingNetworkRule *rule in sub.rules) {
                if ([rule.ruleUUID isEqualToString:uuid]) {
                    if (rule.enabled != enabled) { changed = YES; changedKey = [rule dedupeKey]; }
                    rule.enabled = enabled;
                    found = YES;
                    break;
                }
            }
            break;
        }
    }
    // 管理端规则总开关变化：同步清掉各 App 的旧覆盖，保证总开关就是最终生效状态
    // （否则总开关显示已开启，App 的 FLEX 面板仍被旧的停用覆盖关着）。
    if (changed && changedKey.length > 0) [self _removeOverrideLockedForKey:changedKey];
    BOOL ok = found ? [self _persistLocked:YES error:outError] : NO;
    if (found && !ok) [self _restoreEnabledStateLocked:snapshot];
    [self.lock unlock];
    return ok;
}

- (BOOL)deleteSubscriptionRuleWithUUID:(NSString *)uuid
                        subscriptionID:(NSString *)subscriptionID
                                 error:(NSError **)outError {
    if (uuid.length == 0) return NO;
    return [self deleteSubscriptionRulesWithUUIDs:@[uuid] subscriptionID:subscriptionID error:outError];
}

- (BOOL)deleteSubscriptionRulesWithUUIDs:(NSArray<NSString *> *)uuids
                          subscriptionID:(NSString *)subscriptionID
                                   error:(NSError **)outError {
    if (subscriptionID.length == 0 || uuids.count == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    NSSet<NSString *> *targetUUIDs = [NSSet setWithArray:uuids];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkSubscription *target = nil;
    NSUInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            target = self.subscriptionStorage[i];
            targetIndex = i;
            break;
        }
    }
    if (!target) { [self.lock unlock]; return NO; }
    FLEXingNetworkSubscription *snapshot = [self _deepCopiedSubscription:target];
    NSMutableArray<FLEXingNetworkRule *> *kept = [NSMutableArray arrayWithCapacity:target.rules.count];
    NSMutableArray<NSString *> *deleted = [NSMutableArray arrayWithArray:target.deletedRuleKeys ?: @[]];
    NSMutableSet<NSString *> *deletedSet = [NSMutableSet setWithArray:deleted];
    NSUInteger removed = 0;
    for (FLEXingNetworkRule *rule in target.rules) {
        if (![targetUUIDs containsObject:rule.ruleUUID]) {
            [kept addObject:rule];
            continue;
        }
        removed++;
        NSString *key = [rule dedupeKey];
        if (key.length > 0 && ![deletedSet containsObject:key]) {
            [deletedSet addObject:key];
            [deleted addObject:key];
        }
    }
    if (removed == 0) { [self.lock unlock]; return NO; }
    target.rules = [kept copy];
    target.deletedRuleKeys = [deleted copy];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && targetIndex < self.subscriptionStorage.count) {
        self.subscriptionStorage[targetIndex] = snapshot;
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)restoreDeletedRulesForSubscriptionID:(NSString *)subscriptionID
                                       error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkSubscription *target = nil;
    NSUInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            target = self.subscriptionStorage[i];
            targetIndex = i;
            break;
        }
    }
    if (!target) { [self.lock unlock]; return NO; }
    if (target.deletedRuleKeys.count == 0 && target.deletedMethodRuleKeys.count == 0) {
        [self.lock unlock];
        return YES;
    }
    FLEXingNetworkSubscription *snapshot = [self _deepCopiedSubscription:target];
    target.deletedRuleKeys = @[];
    target.deletedMethodRuleKeys = @[];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && targetIndex < self.subscriptionStorage.count) {
        self.subscriptionStorage[targetIndex] = snapshot;
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)addDeletedMethodRuleKeys:(NSArray<NSString *> *)keys
                  subscriptionID:(NSString *)subscriptionID
                           error:(NSError **)outError {
    if (subscriptionID.length == 0 || keys.count == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkSubscription *target = nil;
    NSUInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            target = self.subscriptionStorage[i];
            targetIndex = i;
            break;
        }
    }
    if (!target) { [self.lock unlock]; return NO; }
    NSMutableArray<NSString *> *deleted = [NSMutableArray arrayWithArray:target.deletedMethodRuleKeys ?: @[]];
    NSMutableSet<NSString *> *deletedSet = [NSMutableSet setWithArray:deleted];
    BOOL changed = NO;
    for (id item in keys) {
        if (![item isKindOfClass:NSString.class] || [(NSString *)item length] == 0) continue;
        if ([deletedSet containsObject:item]) continue;
        [deletedSet addObject:item];
        [deleted addObject:item];
        changed = YES;
    }
    if (!changed) { [self.lock unlock]; return YES; }
    FLEXingNetworkSubscription *snapshot = [self _deepCopiedSubscription:target];
    target.deletedMethodRuleKeys = [deleted copy];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok && targetIndex < self.subscriptionStorage.count) {
        self.subscriptionStorage[targetIndex] = snapshot;
    }
    [self.lock unlock];
    return ok;
}

- (NSDictionary<NSString *, NSNumber *> *)mergeLocalRules:(NSArray<FLEXingNetworkRule *> *)rules {
    return [self mergeLocalRules:rules preferIncomingEnabled:NO];
}

/// preferIncomingEnabled=YES 时，已存在的规则也采用导入方带来的 enabled
/// （容器镜像比共享文件新，说明启停是刚在 FLEX 面板里改的）。
- (NSDictionary<NSString *, NSNumber *> *)mergeLocalRules:(NSArray<FLEXingNetworkRule *> *)rules
                                   preferIncomingEnabled:(BOOL)preferIncomingEnabled {
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _fullStateSnapshotLocked];
    NSDictionary<NSString *, NSNumber *> *result =
        [self _mergeLocalRulesLocked:rules preferIncomingEnabled:preferIncomingEnabled ownerBundle:nil];
    BOOL changed = [result[@"added"] unsignedIntegerValue] + [result[@"updated"] unsignedIntegerValue] > 0;
    BOOL ok = changed ? [self _persistLocked:YES error:nil] : YES;
    if (!ok) [self _restoreFullStateLocked:snapshot];
    [self.lock unlock];
    NSMutableDictionary<NSString *, NSNumber *> *out = [result mutableCopy];
    out[@"ok"] = @(ok);
    return [out copy];
}

/// 调用方必须持有 lock。把导入规则按 dedupeKey 并入 localStorage，返回 added / updated / skipped（不落盘）。
/// preferIncomingEnabled 只对「已存在且专属（appScope 非空）」的规则生效，并且要求镜像属主与规则作用域一致：
///   · 专属规则的启停直接写在规则自身 enabled 上，属主镜像是最新可信来源；
///   · 全局本地规则的启停只由管理端 / 共享文件决定（FLEX 面板对全局规则只写「仅当前 App」覆盖），
///     镜像里的 enabled 只是该 App 上次读到的旧副本，采用它会把刚改好的状态打回旧值。
/// 新规则一律按导入方内容新增（enabled 采用镜像值）。
- (NSDictionary<NSString *, NSNumber *> *)_mergeLocalRulesLocked:(NSArray<FLEXingNetworkRule *> *)rules
                                         preferIncomingEnabled:(BOOL)preferIncomingEnabled
                                                    ownerBundle:(NSString *)ownerBundle {
    NSUInteger added = 0, updated = 0, skipped = 0;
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
            NSString *scope = FLEXingNetStoreNormalizedScope(incoming.appScope);
            BOOL dedicatedToOwner = scope.length > 0 && ownerBundle.length > 0 &&
                [scope isEqualToString:ownerBundle];
            if (preferIncomingEnabled && dedicatedToOwner) existing.enabled = incoming.enabled;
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
    return @{@"added": @(added), @"updated": @(updated), @"skipped": @(skipped)};
}

- (NSDictionary *)applyPackRules:(NSArray<FLEXingNetworkRule *> *)rules
                     ownedUUIDs:(NSArray<NSString *> *)ownedUUIDs
                    removedUUIDs:(NSArray<NSString *> *)removedUUIDs
            preferIncomingEnabled:(BOOL)preferIncomingEnabled
                           error:(NSError **)outError {
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _fullStateSnapshotLocked];

    NSMutableSet<NSString *> *ownedSet = [NSMutableSet setWithArray:ownedUUIDs ?: @[]];
    NSMutableSet<NSString *> *removedSet = [NSMutableSet setWithArray:removedUUIDs ?: @[]];
    [removedSet intersectSet:ownedSet]; // 只允许删账本确认属于本包的 UUID。

    NSMutableArray<FLEXingNetworkRule *> *remaining = [NSMutableArray arrayWithCapacity:self.localStorage.count];
    NSMutableArray<NSString *> *removedKeys = [NSMutableArray array];
    NSUInteger removedCount = 0;
    for (FLEXingNetworkRule *rule in self.localStorage) {
        if (rule.ruleUUID.length > 0 && [removedSet containsObject:rule.ruleUUID]) {
            [removedKeys addObject:[rule dedupeKey]];
            removedCount++;
        } else {
            [remaining addObject:rule];
        }
    }
    self.localStorage = remaining;

    NSMutableDictionary<NSString *, FLEXingNetworkRule *> *byKey = [NSMutableDictionary dictionary];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        if (!byKey[[rule dedupeKey]]) byKey[[rule dedupeKey]] = rule;
    }

    NSUInteger added = 0, updated = 0, skipped = 0;
    for (FLEXingNetworkRule *incoming in rules ?: @[]) {
        if (![incoming isKindOfClass:FLEXingNetworkRule.class] || [incoming validationError] != nil) {
            skipped++;
            continue;
        }
        NSString *key = [incoming dedupeKey];
        FLEXingNetworkRule *existing = byKey[key];
        if (existing) {
            if (![ownedSet containsObject:existing.ruleUUID] || [removedSet containsObject:existing.ruleUUID]) {
                // 撞上用户自己的本地规则（或本次已明确移除的键）：跳过，绝不覆盖。
                skipped++;
                continue;
            }
            existing.type = incoming.type;
            existing.action = incoming.action;
            existing.pattern = incoming.pattern;
            existing.hostsIP = incoming.hostsIP;
            existing.priority = incoming.priority;
            existing.appScope = incoming.appScope ?: @"";
            if (incoming.note.length > 0) existing.note = incoming.note;
            if (preferIncomingEnabled) existing.enabled = incoming.enabled;
            existing.source = @"local";
            existing.subscriptionID = nil;
            existing.subscriptionName = nil;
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
            [ownedSet addObject:copy.ruleUUID];
            added++;
        }
    }

    // 清理本次移除规则残留的「仅此 App」覆盖（前提是没有其它同键规则仍在用该键）。
    for (NSString *key in [NSSet setWithArray:removedKeys]) {
        BOOL stillUsed = NO;
        for (FLEXingNetworkRule *rule in self.localStorage) {
            if ([[rule dedupeKey] isEqualToString:key]) { stillUsed = YES; break; }
        }
        if (!stillUsed) [self _removeOverrideLockedForKey:key];
    }

    NSMutableSet<NSString *> *liveOwned = [NSMutableSet set];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        if (rule.ruleUUID.length > 0 && [ownedSet containsObject:rule.ruleUUID]) {
            [liveOwned addObject:rule.ruleUUID];
        }
    }
    NSArray<NSString *> *activeUUIDs = [liveOwned allObjects];

    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) [self _restoreFullStateLocked:snapshot];
    [self.lock unlock];

    return @{
        @"ok": @(ok),
        @"added": @(added),
        @"updated": @(updated),
        @"skipped": @(skipped),
        @"removed": @(removedCount),
        @"activeUUIDs": activeUUIDs ?: @[],
    };
}

- (BOOL)applyPackEnabledByBundle:(NSDictionary<NSString *, NSNumber *> *)enabledByBundle
                   globalEnabled:(BOOL)globalEnabled
                     ownedUUIDs:(NSArray<NSString *> *)ownedUUIDs
                          error:(NSError **)outError {
    if (ownedUUIDs.count == 0) return YES;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _fullStateSnapshotLocked];
    NSSet<NSString *> *ownedSet = [NSSet setWithArray:ownedUUIDs];
    for (FLEXingNetworkRule *rule in self.localStorage) {
        if (rule.ruleUUID.length == 0 || ![ownedSet containsObject:rule.ruleUUID]) continue;
        NSString *scope = FLEXingNetStoreNormalizedScope(rule.appScope);
        NSNumber *overrideValue = scope.length > 0 ? enabledByBundle[scope] : nil;
        BOOL desired = overrideValue ? overrideValue.boolValue : globalEnabled;
        if (rule.enabled != desired) {
            rule.enabled = desired;
            rule.updatedAt = [[NSDate date] timeIntervalSince1970];
            [self _removeOverrideLockedForKey:[rule dedupeKey]];
        }
    }
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) [self _restoreFullStateLocked:snapshot];
    [self.lock unlock];
    return ok;
}

#pragma mark 订阅 CRUD

- (BOOL)saveSubscription:(FLEXingNetworkSubscription *)subscription error:(NSError **)outError {
    if (!subscription || subscription.urlString.length == 0) {
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:3
                                                 userInfo:@{NSLocalizedDescriptionKey: @"订阅地址不能为空"}];
        return NO;
    }
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkSubscription *stored = [subscription copy];
    if (stored.subscriptionID.length == 0) stored.subscriptionID = [NSUUID UUID].UUIDString;
    if (stored.updateInterval <= 0) stored.updateInterval = FLEXingNetworkDefaultUpdateInterval;
    for (FLEXingNetworkRule *rule in stored.rules) {
        rule.source = @"subscription";
        rule.subscriptionID = stored.subscriptionID;
        rule.subscriptionName = stored.name;
    }
    BOOL replaced = NO;
    NSUInteger replacedIndex = NSNotFound;
    FLEXingNetworkSubscription *previousSub = nil;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:stored.subscriptionID]) {
            previousSub = self.subscriptionStorage[i];
            replacedIndex = i;
            self.subscriptionStorage[i] = stored;
            replaced = YES;
            break;
        }
    }
    if (!replaced) [self.subscriptionStorage addObject:stored];
    BOOL ok = [self _persistLocked:YES error:outError];
    if (!ok) {
        if (!replaced) {
            [self.subscriptionStorage removeLastObject];
        } else if (previousSub && replacedIndex < self.subscriptionStorage.count) {
            self.subscriptionStorage[replacedIndex] = previousSub;
        }
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)deleteSubscriptionWithID:(NSString *)subscriptionID
               deleteMethodRules:(BOOL (^)(NSError **))deleteMethodRules
                           error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSUInteger removedIndex = NSNotFound;
    FLEXingNetworkSubscription *removedSub = nil;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            removedIndex = i;
            removedSub = self.subscriptionStorage[i];
            break;
        }
    }
    if (removedIndex == NSNotFound) {
        [self.lock unlock];
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:2
                                                 userInfo:@{NSLocalizedDescriptionKey: @"订阅已删除"}];
        return NO;
    }
    [self.subscriptionStorage removeObjectAtIndex:removedIndex];
    NSError *methodError = nil;
    BOOL ok = [self _persistLocked:NO error:outError];
    if (!ok) {
        [self.subscriptionStorage insertObject:removedSub atIndex:removedIndex];
    } else if (deleteMethodRules(&methodError)) {
        [self _postRulesChangeWithMirror:NO];
    } else {
        ok = NO;
        [self.subscriptionStorage insertObject:removedSub atIndex:removedIndex];
        NSError *rollbackError = nil;
        if (![self _persistLocked:NO error:&rollbackError]) {
            [self.subscriptionStorage removeObjectAtIndex:removedIndex];
            [self _postRulesChangeWithMirror:NO];
            NSString *message = [NSString stringWithFormat:@"方法规则删除失败：%@；恢复订阅也失败：%@",
                methodError.localizedDescription, rollbackError.localizedDescription];
            methodError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:3
                                         userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        if (outError) *outError = methodError;
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)setSubscriptionEnabled:(BOOL)enabled
                subscriptionID:(NSString *)subscriptionID
                         error:(NSError **)outError {
    return [self setSubscriptionEnabled:enabled subscriptionID:subscriptionID commitMethodRules:nil error:outError];
}

- (BOOL)setSubscriptionEnabled:(BOOL)enabled
                subscriptionID:(NSString *)subscriptionID
            commitMethodRules:(BOOL (^)(FLEXingNetworkSubscription *, NSError **))commitMethodRules
                         error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSUInteger targetIndex = NSNotFound;
    FLEXingNetworkSubscription *target = nil;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        FLEXingNetworkSubscription *sub = self.subscriptionStorage[i];
        if ([sub.subscriptionID isEqualToString:subscriptionID]) { targetIndex = i; target = sub; break; }
    }
    if (!target) {
        [self.lock unlock];
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:2
                                                 userInfo:@{NSLocalizedDescriptionKey: @"订阅已删除"}];
        return NO;
    }
    FLEXingNetworkSubscription *snapshot = [self _deepCopiedSubscription:target];
    target.enabled = enabled;
    NSError *networkError = nil;
    BOOL ok = commitMethodRules ? [self _persistLocked:NO error:&networkError]
                                : [self _persistLocked:YES error:&networkError];
    if (!ok) {
        self.subscriptionStorage[targetIndex] = snapshot;
        if (outError) *outError = networkError;
    } else if (commitMethodRules) {
        NSError *methodError = nil;
        if (commitMethodRules(target, &methodError)) {
            [self _postRulesChangeWithMirror:NO];
        } else {
            ok = NO;
            self.subscriptionStorage[targetIndex] = snapshot;
            NSError *rollbackError = nil;
            if (![self _persistLocked:NO error:&rollbackError]) {
                self.subscriptionStorage[targetIndex] = target;
                [self _postRulesChangeWithMirror:NO];
                NSString *message = [NSString stringWithFormat:@"%@；恢复旧订阅状态失败：%@",
                    methodError.localizedDescription, rollbackError.localizedDescription];
                methodError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:3
                                             userInfo:@{NSLocalizedDescriptionKey: message}];
            }
            if (outError) *outError = methodError;
        }
    }
    [self.lock unlock];
    return ok;
}

- (BOOL)finishUpdateForSubscriptionID:(NSString *)subscriptionID
                                rules:(NSArray<FLEXingNetworkRule *> *)newRules
                         errorMessage:(NSString *)errorMessage
                               atDate:(NSDate *)date
                                error:(NSError **)outError {
    return [self commitSubscriptionUpdateWithID:subscriptionID rules:newRules errorMessage:errorMessage
                                         atDate:date commitMethodRules:nil error:outError];
}

- (BOOL)commitSubscriptionUpdateWithID:(NSString *)subscriptionID
                                 rules:(NSArray<FLEXingNetworkRule *> *)newRules
                          errorMessage:(NSString *)errorMessage
                                atDate:(NSDate *)date
                     commitMethodRules:(BOOL (^)(FLEXingNetworkSubscription *, NSError **))commitMethodRules
                                 error:(NSError **)outError {
    if (subscriptionID.length == 0) return NO;
    NSTimeInterval now = date ? [date timeIntervalSince1970] : [[NSDate date] timeIntervalSince1970];
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    FLEXingNetworkSubscription *target = nil;
    NSUInteger targetIndex = NSNotFound;
    for (NSUInteger i = 0; i < self.subscriptionStorage.count; i++) {
        if ([self.subscriptionStorage[i].subscriptionID isEqualToString:subscriptionID]) {
            target = self.subscriptionStorage[i];
            targetIndex = i;
            break;
        }
    }
    if (!target) {
        [self.lock unlock];
        if (outError) *outError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:2
                                                 userInfo:@{NSLocalizedDescriptionKey: @"订阅已删除"}];
        return NO;
    }
    FLEXingNetworkSubscription *snapshot = [self _deepCopiedSubscription:target];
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
        NSSet<NSString *> *deletedKeys = [NSSet setWithArray:target.deletedRuleKeys ?: @[]];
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
            // 用户主动删除过的订阅规则：后续更新即使源里还有也继续隐藏。
            if ([deletedKeys containsObject:key]) continue;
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
    NSError *networkError = nil;
    BOOL ok = commitMethodRules ? [self _persistLocked:NO error:&networkError]
                               : [self _persistLocked:YES error:&networkError];
    if (!ok) {
        self.subscriptionStorage[targetIndex] = snapshot;
        if (outError) *outError = networkError;
    } else if (commitMethodRules) {
        NSError *methodError = nil;
        if (commitMethodRules(target, &methodError)) {
            [self _postRulesChangeWithMirror:NO];
        } else {
            ok = NO;
            self.subscriptionStorage[targetIndex] = snapshot;
            NSError *rollbackError = nil;
            if (![self _persistLocked:NO error:&rollbackError]) {
                self.subscriptionStorage[targetIndex] = target;
                [self _postRulesChangeWithMirror:NO];
                NSString *message = [NSString stringWithFormat:@"%@；恢复旧网络规则失败：%@",
                    methodError.localizedDescription, rollbackError.localizedDescription];
                methodError = [NSError errorWithDomain:@"FLEXingNetworkStore" code:3
                                             userInfo:@{NSLocalizedDescriptionKey: message}];
            }
            if (outError) *outError = methodError;
        }
    }
    [self.lock unlock];
    return ok;
}

- (NSDictionary<NSString *, NSNumber *> *)mergeSubscriptions:(NSArray<FLEXingNetworkSubscription *> *)subscriptions {
    NSUInteger added = 0, updated = 0, skipped = 0;
    [FLEXingNetworkRuleStore absorbPendingMirrorsBeforeWrite];
    [self.lock lock];
    [self reloadFromDisk];
    NSDictionary *snapshot = [self _fullStateSnapshotLocked];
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
            NSMutableSet<NSString *> *deletedSet = [NSMutableSet setWithArray:existing.deletedRuleKeys ?: @[]];
            for (NSString *key in incoming.deletedRuleKeys ?: @[]) {
                if (key.length > 0) [deletedSet addObject:key];
            }
            existing.deletedRuleKeys = [deletedSet.allObjects copy];
            NSMutableSet<NSString *> *deletedMethodSet = [NSMutableSet setWithArray:existing.deletedMethodRuleKeys ?: @[]];
            for (NSString *key in incoming.deletedMethodRuleKeys ?: @[]) {
                if (key.length > 0) [deletedMethodSet addObject:key];
            }
            existing.deletedMethodRuleKeys = [deletedMethodSet.allObjects copy];
            NSMutableArray<FLEXingNetworkRule *> *merged = [existing.rules mutableCopy] ?: [NSMutableArray array];
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (FLEXingNetworkRule *r in merged) [seen addObject:[r dedupeKey]];
            for (FLEXingNetworkRule *r in incoming.rules) {
                NSString *key = [r dedupeKey];
                if ([deletedSet containsObject:key]) continue;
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
            NSSet<NSString *> *deletedKeys = [NSSet setWithArray:copy.deletedRuleKeys ?: @[]];
            NSMutableArray<FLEXingNetworkRule *> *keptRules = [NSMutableArray arrayWithCapacity:copy.rules.count];
            for (FLEXingNetworkRule *r in copy.rules) {
                if ([deletedKeys containsObject:[r dedupeKey]]) continue;
                r.source = @"subscription";
                r.subscriptionID = copy.subscriptionID;
                r.subscriptionName = copy.name;
                [keptRules addObject:r];
            }
            copy.rules = [keptRules copy];
            [self.subscriptionStorage addObject:copy];
            byURL[url] = copy;
            added++;
        }
    }
    BOOL ok = (added + updated) > 0 ? [self _persistLocked:YES error:nil] : YES;
    if (!ok) [self _restoreFullStateLocked:snapshot];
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
