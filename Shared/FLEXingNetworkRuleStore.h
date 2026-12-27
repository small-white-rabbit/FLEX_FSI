//
//  FLEXingNetworkRuleStore.h
//  FlexPatch — 网络规则 / 订阅源持久化
//
//  独立文件：com.roothide.flexpatch.networkrules.json（与方法规则完全分离）
//  结构：{ version, updatedAt, networkRules: [本地规则], subscriptions: [{..., rules:[...]}] }
//

#import <Foundation/Foundation.h>
#import "FLEXingNetworkRuleModel.h"

NS_ASSUME_NONNULL_BEGIN

/// 网络规则 / 订阅发生变化时的 Darwin 通知名（跨进程：管理 App ↔ 注入进程）
FOUNDATION_EXPORT NSString * const FLEXingNetworkRulesChangedNotification;
/// 注入侧（FLEX 面板）在目标 App 沙盒里写不了共享文件，退写到自己的容器镜像后广播此通知；
/// 管理 App 收到后从各 App 容器导入并合并回共享文件，完成「FLEX 侧添加 → 管理端可见」。
FOUNDATION_EXPORT NSString * const FLEXingNetworkRulesPendingNotification;
/// 本进程内存储已变更（NSNotificationCenter，管理 App 各页面刷新用）
FOUNDATION_EXPORT NSString * const FLEXingNetworkRuleStoreDidChangeNotification;

/// 默认订阅刷新间隔：24 小时
FOUNDATION_EXPORT const NSTimeInterval FLEXingNetworkDefaultUpdateInterval;

@interface FLEXingNetworkSubscription : NSObject <NSCopying>

@property (nonatomic, copy) NSString *subscriptionID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *urlString;
@property (nonatomic, assign) BOOL enabled;
/// 秒；默认 24h，允许 6h / 12h / 24h / 72h
@property (nonatomic, assign) NSTimeInterval updateInterval;
@property (nonatomic, assign) NSTimeInterval lastUpdatedAt;
@property (nonatomic, assign) NSTimeInterval nextUpdateAt;
@property (nonatomic, assign) NSTimeInterval lastAttemptAt;
/// "idle" / "ok" / "error"
@property (nonatomic, copy) NSString *lastStatus;
@property (nonatomic, copy, nullable) NSString *lastError;
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *rules;
/// 已被用户删除的订阅规则去重键（dedupeKey）。订阅更新时跳过这些键，
/// 避免用户删掉的规则在下次更新时又被带回来；清空后下次更新恢复。
@property (nonatomic, copy) NSArray<NSString *> *deletedRuleKeys;
/// 已被用户删除的订阅方法规则去重键（FLEXingRule.deduplicationKey）。
/// 与 deletedRuleKeys 分开记录（两套去重键格式不同），订阅更新时跳过；
/// 清空后下次更新恢复。
@property (nonatomic, copy) NSArray<NSString *> *deletedMethodRuleKeys;

+ (instancetype)subscriptionWithName:(NSString *)name
                           urlString:(NSString *)urlString
                      updateInterval:(NSTimeInterval)updateInterval;
- (NSUInteger)ruleCount;
- (NSUInteger)enabledRuleCount;
- (NSString *)statusDisplayText;
- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;

@end

@interface FLEXingNetworkRuleStore : NSObject

+ (instancetype)sharedStore;
+ (NSString *)storePath;
/// 注入进程容器内的网络规则镜像路径；管理 App 返回空串（它必须写共享目录）。
+ (NSString *)processLocalStorePath;
/// 本进程最近一次成功写盘的时间（CFAbsoluteTimeGetCurrent），用于忽略自身写入的 Darwin 回声。
+ (CFAbsoluteTime)lastLocalWriteTime;
/// 管理 App 专用：扫描各 App 容器里的网络规则镜像并合并进共享文件（成功后清理镜像）。
/// 注入侧调用恒返回 0。
+ (NSUInteger)importPendingRulesFromContainers;

/// 从磁盘重新加载（只更新内存，不发通知）
- (void)reloadFromDisk;
/// 内存数据版本号：每次成功写盘或 reloadFromDisk 自增。UI 可据此判断是否需要重新拷贝规则 / 重建匹配器。
- (NSUInteger)revision;

// ─── 读取 ─────────────────────────────────────────────────────────────────────
- (NSArray<FLEXingNetworkRule *> *)localRules;
- (NSArray<FLEXingNetworkSubscription *> *)subscriptions;
- (nullable FLEXingNetworkSubscription *)subscriptionWithID:(NSString *)subscriptionID;
/// 本地规则 + 所有订阅的规则（用于展示，带 source / subscriptionName）
- (NSArray<FLEXingNetworkRule *> *)allDisplayRules;
/// 实际生效规则：本地规则 + 已启用订阅的规则。本地同去重键永远覆盖订阅（即使本地已停用）。
/// 返回副本的 enabled 已解析为该 App 的实际生效状态（含「仅此 App 启停」覆盖）。
- (NSArray<FLEXingNetworkRule *> *)effectiveRulesForBundle:(nullable NSString *)bundleID;
/// 测试台 / App 详情展示用：与 effectiveRulesForBundle: 同口径（别名，保留调用点语义）。
- (NSArray<FLEXingNetworkRule *> *)displayRulesForBundle:(nullable NSString *)bundleID;
/// 所有规则（本地 + 全部订阅）里非空作用域的 App bundleID（去重，不拷贝规则对象）。
/// 测试台网络规则搜索用它补齐候选 App，避免每次按键都 allDisplayRules 全量拷贝。
- (NSArray<NSString *> *)allScopedBundleIdentifiers;
/// 轻量统计多个 App 各自实际生效的网络规则数（不拷贝规则对象，每条规则的 dedupeKey 只算一次）。
/// 返回 bundleID -> @{ @"total": NSNumber, @"enabled": NSNumber }；口径与 effectiveRulesForBundle: 一致。
- (NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)effectiveRuleCountsForBundles:(NSArray<NSString *> *)bundleIDs;
/// 诊断：返回某 App 某去重键规则的存储位置 / enabled / 覆盖 / 快照时间摘要（写入注入诊断日志用）。
- (NSString *)diagnosticsSummaryForBundle:(nullable NSString *)bundleID ruleKey:(nullable NSString *)ruleKey;
/// 诊断：返回某 App 的网络规则整体状态摘要（本地规则明细 / 覆盖条数 / 快照时间 / 镜像导入水位），
/// 启动重载时写入 trace（netrules.store），用于定位「某条规则重启后变回关闭」。
- (NSString *)diagnosticsTraceSummaryForBundle:(nullable NSString *)bundleID;
/// 按 App 启停网络规则：
///   · 规则本身只作用于该 App（appScope == bundleID）或 bundleID 为空 → 直接改规则自身 enabled；
///   · 全局规则（appScope 为空 / *）→ 记录该 App 的独立覆盖，不影响其它 App；
/// 持久化并广播通知。调用方需自行让注入进程热重载（Darwin 通知会触发）。
- (BOOL)setRuleEnabled:(BOOL)enabled
               forRule:(FLEXingNetworkRule *)rule
              bundleID:(nullable NSString *)bundleID
                 error:(NSError *__autoreleasing _Nullable *)error;
/// 批量按 App 启停（规则语义同上，一次落盘、一次通知）。
- (BOOL)setRulesEnabled:(BOOL)enabled
               forRules:(NSArray<FLEXingNetworkRule *> *)rules
               bundleID:(nullable NSString *)bundleID
                  error:(NSError *__autoreleasing _Nullable *)error;
- (NSUInteger)totalRuleCount;

// ─── 本地规则 CRUD ────────────────────────────────────────────────────────────
- (BOOL)saveLocalRule:(FLEXingNetworkRule *)rule error:(NSError *__autoreleasing _Nullable *)error;
- (BOOL)deleteLocalRuleWithUUID:(NSString *)uuid error:(NSError *__autoreleasing _Nullable *)error;
/// subscriptionID 为 nil 表示本地规则；否则在对应订阅内查找
- (BOOL)setRuleEnabled:(BOOL)enabled
                  uuid:(NSString *)uuid
        subscriptionID:(nullable NSString *)subscriptionID
                 error:(NSError *__autoreleasing _Nullable *)error;
/// 删除一条订阅规则：从订阅的规则列表移除，并把去重键记入 deletedRuleKeys，
/// 后续订阅更新不会再把这条规则带回来（直到清除删除记录或删除整个订阅）。
- (BOOL)deleteSubscriptionRuleWithUUID:(NSString *)uuid
                        subscriptionID:(NSString *)subscriptionID
                                 error:(NSError *__autoreleasing _Nullable *)error;
/// 批量删除同一订阅下的多条规则（一次落盘）。
- (BOOL)deleteSubscriptionRulesWithUUIDs:(NSArray<NSString *> *)uuids
                          subscriptionID:(NSString *)subscriptionID
                                   error:(NSError *__autoreleasing _Nullable *)error;
/// 清除某订阅的已删除规则记录（网络规则 + 方法规则）：下次订阅更新时这些规则会重新加入。
- (BOOL)restoreDeletedRulesForSubscriptionID:(NSString *)subscriptionID
                                       error:(NSError *__autoreleasing _Nullable *)error;
/// 记录用户删除的订阅方法规则去重键：后续订阅更新跳过这些键，直到清除删除记录。
- (BOOL)addDeletedMethodRuleKeys:(NSArray<NSString *> *)keys
                  subscriptionID:(NSString *)subscriptionID
                           error:(NSError *__autoreleasing _Nullable *)error;
/// 合并导入本地规则（按 dedupeKey 去重；已有规则保留 UUID 与启停状态）
- (NSDictionary<NSString *, NSNumber *> *)mergeLocalRules:(NSArray<FLEXingNetworkRule *> *)rules;

/// 智能扩展包网络规则专用接口（写入本地规则表 source=local，但严格按 UUID 账本归属隔离）：
///  · removedUUIDs 只会删除同时出现在 ownedUUIDs 中的规则（绝不误删用户规则）；
///  · incoming 若与「非本包拥有」的本地规则 dedupeKey 冲突，直接跳过，绝不修改用户那条规则；
///  · preferIncomingEnabled=YES 时采用传入规则的 enabled（包总开关 / 按 App 启停同步），否则保留已有启停；
///  · 单次落盘 + 通知，失败回滚；返回 {ok, added, updated, skipped, removed, activeUUIDs}，
///    activeUUIDs 供调用方更新账本（卸载只删这些 UUID）。
- (NSDictionary *)applyPackRules:(NSArray<FLEXingNetworkRule *> *)rules
                     ownedUUIDs:(NSArray<NSString *> *)ownedUUIDs
                    removedUUIDs:(NSArray<NSString *> *)removedUUIDs
            preferIncomingEnabled:(BOOL)preferIncomingEnabled
                           error:(NSError *__autoreleasing _Nullable *)outError;

/// 轻量按 App 启停本包拥有的网络规则（只改 ownedUUIDs 中的本地规则，一次落盘 + 通知）：
/// appScope 专属规则查 enabledByBundle[scope]，未列出的专属规则与全局规则用 globalEnabled。
- (BOOL)applyPackEnabledByBundle:(NSDictionary<NSString *, NSNumber *> *)enabledByBundle
                   globalEnabled:(BOOL)globalEnabled
                     ownedUUIDs:(NSArray<NSString *> *)ownedUUIDs
                          error:(NSError *__autoreleasing _Nullable *)outError;

// ─── 订阅 CRUD ────────────────────────────────────────────────────────────────
- (BOOL)saveSubscription:(FLEXingNetworkSubscription *)subscription
                   error:(NSError *__autoreleasing _Nullable *)error;
/// 调用方先持有方法库 IO 锁；删除回调不得调用网络库。
- (BOOL)deleteSubscriptionWithID:(NSString *)subscriptionID
               deleteMethodRules:(BOOL (^)(NSError **))deleteMethodRules
                           error:(NSError *__autoreleasing _Nullable *)error;
/// 调用方先持有方法库 IO 锁；回调同步执行，不得调用网络库。
- (BOOL)setSubscriptionEnabled:(BOOL)enabled
                subscriptionID:(NSString *)subscriptionID
            commitMethodRules:(BOOL (^)(FLEXingNetworkSubscription *, NSError **))commitMethodRules
                         error:(NSError *__autoreleasing _Nullable *)error;
- (BOOL)setSubscriptionEnabled:(BOOL)enabled
                subscriptionID:(NSString *)subscriptionID
                         error:(NSError *__autoreleasing _Nullable *)error;
/// 更新完成（成功时按订阅源整体替换规则并保留逐条启停；失败保留旧规则并记录错误/重试时间）
- (BOOL)finishUpdateForSubscriptionID:(NSString *)subscriptionID
                                rules:(nullable NSArray<FLEXingNetworkRule *> *)newRules
                         errorMessage:(nullable NSString *)errorMessage
                               atDate:(NSDate *)date
                                error:(NSError *__autoreleasing _Nullable *)error;
/// 调用方先持有方法库 IO 锁；回调同步执行，不得调用网络库。
- (BOOL)commitSubscriptionUpdateWithID:(NSString *)subscriptionID
                                 rules:(nullable NSArray<FLEXingNetworkRule *> *)newRules
                          errorMessage:(nullable NSString *)errorMessage
                                atDate:(NSDate *)date
                     commitMethodRules:(BOOL (^ _Nullable)(FLEXingNetworkSubscription *, NSError **))commitMethodRules
                                 error:(NSError *__autoreleasing _Nullable *)outError;
/// 合并导入订阅（按 URL 去重，保留已有订阅的 ID / 启停状态并合并规则）
- (NSDictionary<NSString *, NSNumber *> *)mergeSubscriptions:(NSArray<FLEXingNetworkSubscription *> *)subscriptions;

// ─── 导入导出 ─────────────────────────────────────────────────────────────────
/// 统一导出包：{version, updatedAt, networkRules, subscriptions}（导入端仍兼容旧字段 localRules）
- (NSDictionary<NSString *, id> *)exportBundleDictionary;
/// 从 JSON 对象里提取订阅源（数组 / {"subscriptions":[...]} / 统一导出包）
+ (NSArray<FLEXingNetworkSubscription *> *)subscriptionsFromJSONObject:(id _Nullable)json;

@end

NS_ASSUME_NONNULL_END
