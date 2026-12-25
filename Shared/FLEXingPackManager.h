//
//  FLEXingPackManager.h
//  FlexPatch — 可扩展安装的智能扩展包（.fxpack）核心
//
//  包格式：FLEXing.Pack/v1（单 JSON 文档，标准 gzip 压缩为 .fxpack；也兼容明文 .json / .json.gz）。
//  定位：为 ADS 全局广告探索与智能识别中心输送「识别与推理情报」（intelligence：选择器实战先验、
//        方法签名模式、参数类型线索、按 App 的已验证方法地图 + knowledge 画像），由运行时推理引擎
//        智能推导关键元素与关键方法；也支持按需物化标准 L1/L2/L3 规则与网络规则。
//        不内嵌任意第三方 dylib，不执行自由 JS，不生成 VIP / 会员破解规则。
//
//  归属与安全约定：
//  · 方法规则写入 RuleStore 的 source=Subscription、subscriptionID = `pack:<packID>`（不进入订阅页、不联网更新）；
//  · 网络规则写入本地网络规则表 source=local，用安装账本里的 UUID 归属，卸载/停用只动本包拥有的 UUID；
//  · 与用户本地同 dedupeKey 冲突的网络规则跳过，绝不覆盖用户规则；方法规则只整体替换本 `pack:` 归属下的条目；
//  · 带 intelligence 的识别推理包安装即推荐开启（含混合整合包，开启只增强推理，规则仍按 App 作用域启停）；
//    不含推理模型的纯规则包新安装默认 enabled=NO（可在导入确认框显式选择「安装并启用」）；schemaVersion 恒为 1。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const FLEXingPackFormatIdentifier;          // FLEXing.Pack/v1
extern NSString * const FLEXingPacksChangedNotification;      // Darwin 跨进程通知
extern NSString * const FLEXingPackManagerDidChangeNotification; // 本进程 NSNotification

#ifdef __cplusplus
extern "C" {
#endif

/// gzip 压缩 / 自动按魔数解压（注入侧与管理端共用；解压上限 64MB）。
NSData * _Nullable FLEXingPackGzipCompress(NSData *data);
NSData * _Nullable FLEXingPackGunzipIfNeeded(NSData *data, NSError * _Nullable * _Nullable outError);

/// 方法规则归属 subscriptionID：`pack:<packID>`。
NSString *FLEXingPackMethodSubscriptionID(NSString *packID);

// ─── 运行时识别画像查询（只读，纯 Foundation，异常内部吞掉）───────────────────
// 仅对「当前 App 生效（包总开关开且无关闭覆盖，或按 App 覆盖为开）」的扩展包生效。

NSArray<NSString *> *FLEXingPackAdClassesForBundle(NSString * _Nullable bundleID);
BOOL FLEXingPackIsKnownAdClass(NSString * _Nullable bundleID, NSString * _Nullable className);

/// 返回归一化 SDK 分组：@{ sdkKey, displayName, classPrefixes, exactClasses, frameworkHints }。
NSArray<NSDictionary<NSString *, id> *> *FLEXingPackSDKGroupsForBundle(NSString * _Nullable bundleID);
NSString * _Nullable FLEXingPackSDKNameForClassName(NSString * _Nullable className,
                                                    NSString * _Nullable bundleID);

NSArray<NSString *> *FLEXingPackLaunchClassesForBundle(NSString * _Nullable bundleID);
BOOL FLEXingPackIsLaunchClass(NSString * _Nullable bundleID, NSString * _Nullable className);

/// 当前 App 生效扩展包合并后的「广告识别推理模型」（只读、已预解析，按 bundle 缓存）：
/// @{
///   hasIntelligence: @YES,
///   priorBySelector: { selector: @{ score, action, valueType, value, support } },
///   patterns: [ @{ id, label, strategy, tokensAny, tokensAll, substringsAny, paramTypeTokens,
///                  paramIndex, returnChars, maxParams, needAdContext, excludeUIView, score } ],
///   hintMethodsByClass: { className: [ @{ className, selector, isClassMethod, action, valueType, value, weight, source } ] },
///   hintClassTypes: { className: adTypeInt },
///   sourceTitles: [ NSString ]   // 提供情报的包名（用于 UI 标注）
/// }
/// 未安装或未启用任何含 intelligence 的包时返回空字典 @{}。
NSDictionary<NSString *, id> *FLEXingPackIntelligenceForBundle(NSString * _Nullable bundleID);

/// 当前 App 生效扩展包合并后的启动广告「流程级跳过」模型（intelligence.launchFlow）：
/// @{
///   hasLaunchFlow: @YES,
///   hasBundleProfile: BOOL,        // 是否存在当前 bundle 的精确方法画像（仅含 classes 不算）
///   windowSeconds: NSNumber,       // 冷启动流程接管窗口（4~30 秒，默认 12）
///   maxStageSkips: NSNumber,       // 窗口内阶段跳过预算（1~20，默认 8）
///   patterns: [ @{ id, label, role, score, tokensAny, tokensAll, tokensNot, substringsAny, returnChars, maxParams } ],
///   stages / gates / homes / completions: [ @{ className, selector, isClassMethod, weight, source } ],
///   classes: [ NSString ]          // 精确画像补充的强开屏广告类名
/// }
/// 未安装或未启用任何带 launchFlow 的包时返回空字典 @{}。
NSDictionary<NSString *, id> *FLEXingPackLaunchFlowForBundle(NSString * _Nullable bundleID);
/// 是否存在当前 bundle 的可执行精确 bundleProfiles 方法条目。
BOOL FLEXingPackHasLaunchFlowProfileForBundle(NSString * _Nullable bundleID);

#ifdef __cplusplus
}
#endif

// ─── 越狱 C 层路径隐藏原语（stat/lstat/access/fopen/opendir + DYLD 环境变量）────
// 仅在被授权 App 且有启用中的越狱扩展包画像时启用过滤；其余时刻原子切为空表直接放行。
// 不碰 RuleStore，不与 UnitEngine 冲突。管理 App 编译集中为空实现。
@interface FLEXingPackRuntime : NSObject
+ (void)startForBundle:(NSString *)bundleID;
+ (void)stop;
+ (void)reload;
+ (BOOL)isCPathFilterActive;
@end

@interface FLEXingPackManager : NSObject

+ (instancetype)sharedManager;

/// 解析并归一化包数据（自动解压 gzip / .fxpack）。校验失败返回 nil 并给中文错误。
/// 归一化后 methodRules / networkRules 只保留通过模型校验的条目（compact 字典），schemaVersion = 1。
+ (nullable NSDictionary *)parsePackData:(NSData *)data
                                   error:(NSError * _Nullable * _Nullable)outError;

/// 已安装扩展包摘要数组（供列表页直接展示，含 id/version/title/summary/category/enabled/各计数/targetBundles 等）。
- (NSArray<NSDictionary<NSString *, id> *> *)installedPackSummaries;

/// 读取已安装包完整归一化内容（含 methodRules / knowledge / jailbreak 等）。
- (nullable NSDictionary *)installedPackWithID:(NSString *)packID;

/// 包在某 App 上是否实际生效：bundleOverrides[bundle] 优先，否则取包总开关 enabled。
- (BOOL)isPackEnabled:(NSString *)packID forBundle:(NSString *)bundleID;

/// 与某包有关的目标 App 全集（方法规则 bundle、网络规则 appScope、画像 bundle、越狱绑定 bundle 的并集）。
- (NSArray<NSString *> *)targetBundlesForPackID:(NSString *)packID;

/// App bundle 内随包分发的内置扩展包（FLEXingManager/Resources/SmartPacks 或 .app 根目录）。
/// 返回元素 @{@"path", @"pack"}（pack 为 parse 结果；解析失败的文件自动跳过）。
- (NSArray<NSDictionary<NSString *, id> *> *)builtInPacks;

/// 安装或升级扩展包。升级时保留已有 enabled 与 bundleOverrides；新安装 enabled = enableImmediately。
/// 成功返回 packID，失败返回 nil。
- (nullable NSString *)installPackData:(NSData *)data
                      enableImmediately:(BOOL)enableImmediately
                                  error:(NSError * _Nullable * _Nullable)outError;

/// 包总开关（切换时清空按 App 覆盖，保证总开关即最终状态，与网络规则总开关口径一致）。
- (BOOL)setPackEnabled:(BOOL)enabled
             forPackID:(NSString *)packID
                 error:(NSError * _Nullable * _Nullable)outError;

/// 单独设置某 App 的生效状态（记录覆盖，不改动包总开关，其它 App 不受影响）。
- (BOOL)setPackEnabled:(BOOL)enabled
         forBundleID:(NSString *)bundleID
               packID:(NSString *)packID
                 error:(NSError * _Nullable * _Nullable)outError;

/// 清除某 App 的覆盖，恢复跟随包总开关。
- (BOOL)clearBundleOverrideForPackID:(NSString *)packID
                             bundleID:(NSString *)bundleID
                                 error:(NSError * _Nullable * _Nullable)outError;

/// 越狱包绑定 App：把 jailbreak.methodTemplates 实例化为该 bundle 的 L1 规则，
/// 并开启该 bundle 的 C 层路径隐藏画像（paths / schemes 来自包 jailbreak 段）。
/// 绑定时会同时把该 bundle 的按 App 覆盖设为启用（用户显式操作，预期立即生效）。
- (BOOL)bindJailbreakPackToBundles:(NSArray<NSString *> *)bundleIDs
                           packID:(NSString *)packID
                             error:(NSError * _Nullable * _Nullable)outError;

- (BOOL)unbindJailbreakPackFromBundles:(NSArray<NSString *> *)bundleIDs
                               packID:(NSString *)packID
                                 error:(NSError * _Nullable * _Nullable)outError;

/// 卸载：只删除 `pack:<id>` 方法规则和账本中本包拥有的网络规则 UUID，不碰用户本地规则。
- (BOOL)uninstallPackWithID:(NSString *)packID
                      error:(NSError * _Nullable * _Nullable)outError;

/// 导出已安装包为 .fxpack（gzip=YES）或 .json（gzip=NO）数据。
- (nullable NSData *)exportDataForPackID:(NSString *)packID
                                    gzip:(BOOL)gzip
                                   error:(NSError * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
