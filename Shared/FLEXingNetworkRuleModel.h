//
//  FLEXingNetworkRuleModel.h
//  FlexPatch — 网络规则模型 / 匹配引擎 / 文本解析
//
//  与「方法 Hook 规则」(FLEXingRule) 完全独立：单独一套模型、单独一份存储文件、
//  单独的执行引擎（DNS + URL Loading + WKContentRuleList）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, FLEXingNetworkRuleType) {
    FLEXingNetworkRuleTypeDomain = 0,        // 精确域名
    FLEXingNetworkRuleTypeDomainSuffix = 1,  // 域名后缀（含子域名）
    FLEXingNetworkRuleTypeKeyword = 2,       // 域名 / URL 关键词
    FLEXingNetworkRuleTypeIPCIDR = 3,        // IPv4 / IPv6 CIDR
    FLEXingNetworkRuleTypeURLRegex = 4,      // URL 正则（仅 URL 加载层 / WebView）
    FLEXingNetworkRuleTypeHosts = 5,         // hosts 格式（域名 → IP）
};

typedef NS_ENUM(NSInteger, FLEXingNetworkRuleAction) {
    FLEXingNetworkRuleActionBlock = 0,       // 拦截
    FLEXingNetworkRuleActionAllow = 1,       // 放行（高优先级白名单）
};

FOUNDATION_EXPORT NSString *FLEXingNetworkRuleTypeDisplayName(FLEXingNetworkRuleType type);
FOUNDATION_EXPORT NSString *FLEXingNetworkRuleTypeIdentifier(FLEXingNetworkRuleType type);
FOUNDATION_EXPORT BOOL FLEXingNetworkRuleTypeFromIdentifier(NSString *identifier,
                                                            FLEXingNetworkRuleType *outType);
FOUNDATION_EXPORT NSString *FLEXingNetworkRuleActionDisplayName(FLEXingNetworkRuleAction action);
FOUNDATION_EXPORT NSString *FLEXingNetworkRuleActionIdentifier(FLEXingNetworkRuleAction action);

@class FLEXingNetworkRule;

/// 匹配结果：matched=YES 时 action/rule 表示命中的规则。
@interface FLEXingNetworkMatchResult : NSObject
@property (nonatomic, assign, readonly) BOOL matched;
@property (nonatomic, assign, readonly) FLEXingNetworkRuleAction action;
@property (nonatomic, strong, readonly, nullable) FLEXingNetworkRule *rule;
@end

@interface FLEXingNetworkRule : NSObject <NSCopying>

@property (nonatomic, copy) NSString *ruleUUID;
@property (nonatomic, assign) FLEXingNetworkRuleType type;
@property (nonatomic, assign) FLEXingNetworkRuleAction action;
/// 域名 / 后缀 / 关键词 / CIDR / 正则 / hosts 主机名
@property (nonatomic, copy) NSString *pattern;
/// 仅 Hosts 类型使用：映射到的 IP（仅作记录，不改变 DNS 解析结果）
@property (nonatomic, copy, nullable) NSString *hostsIP;
/// 数值越大越优先，默认 100
@property (nonatomic, assign) NSInteger priority;
/// 空串或 "*" 表示全部 App；否则为精确 Bundle ID
@property (nonatomic, copy) NSString *appScope;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy, nullable) NSString *note;
/// "local" / "subscription"
@property (nonatomic, copy) NSString *source;
@property (nonatomic, copy, nullable) NSString *subscriptionID;
@property (nonatomic, copy, nullable) NSString *subscriptionName;
@property (nonatomic, assign) NSTimeInterval updatedAt;

+ (instancetype)ruleWithType:(FLEXingNetworkRuleType)type
                      action:(FLEXingNetworkRuleAction)action
                     pattern:(NSString *)pattern;

- (BOOL)appliesToBundle:(nullable NSString *)bundleID;
/// 去重键：appScope|type|pattern|hostsIP（不含 action，允许本地 Allow 覆盖订阅 Block）
- (NSString *)dedupeKey;
/// nil = 合法；否则返回中文校验错误
- (nullable NSString *)validationError;

- (NSDictionary *)toDictionary;
+ (nullable instancetype)fromDictionary:(NSDictionary *)dict;

@end

/// 把这些规则编译成匹配器。无效规则（校验失败或未启用由调用方决定）会被跳过。
@interface FLEXingNetworkMatcher : NSObject
- (instancetype)initWithRules:(NSArray<FLEXingNetworkRule *> *)rules;
@property (nonatomic, readonly) NSUInteger ruleCount;
@property (nonatomic, readonly) BOOL hasBlockRules;
/// includeURLRules=NO 时只做 DNS 层可覆盖的匹配（域名 / 后缀 / 关键词 / IP / hosts）。
/// bundleID 为 nil 时只应用「全部 App」规则。
- (FLEXingNetworkMatchResult *)matchHost:(nullable NSString *)host
                               URLString:(nullable NSString *)urlString
                              resolvedIP:(nullable NSString *)resolvedIP
                        includeURLRules:(BOOL)includeURLRules
                                bundleID:(nullable NSString *)bundleID;
@end

/// 统一主机名规范化：去空格 / scheme / path / port / 末尾点，转小写。
FOUNDATION_EXPORT NSString * _Nullable FLEXingNetworkNormalizeHost(NSString * _Nullable raw);

/// 从主机名推导「域名后缀」规则应使用的基域名（eTLD+1）：
/// 123456.ad.example.com → example.com；a.b.example.com.cn → example.com.cn；
/// IP / 单标签主机 / 非法输入原样返回。用于「拦截此域名后缀」一键添加时覆盖该域名全部子域名。
FOUNDATION_EXPORT NSString * _Nullable FLEXingNetworkSuffixPatternForHost(NSString * _Nullable host);

/// 解析文本：JSON（规则数组 / {"networkRules":[]} / sing-box 规则集 / 统一导出包）、
/// Loon / Surge / Shadowrocket 模块与规则集、Quantumult X、Clash YAML、AdGuard、
/// hosts（含 RouterOS AdList）、Dnsmasq / SmartDNS / mosDNS / geosite 文本。
/// 失败返回空数组并写 outError。
FOUNDATION_EXPORT NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromText(
    NSString * _Nullable text, NSString * _Nullable * _Nullable outError);

/// 从 JSON 对象中提取规则（数组 / {"rules":...} / {"networkRules":...} / {"localRules":...}）。
FOUNDATION_EXPORT NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromJSONObject(id _Nullable json);

/// 生成 WKContentRuleList 可用的 JSON 字符串：拦截规则在前，允许规则以
/// ignore-previous-rules 置于后覆盖。只写入 WebKit url-filter 受限语法（ASCII、无分支 /
/// 内置字符类 / 环视等）能接受的规则，其余规则跳过（由 DNS / NSURLProtocol 层兜底），
/// 避免单条不支持的正则导致整份规则列表编译失败（WKErrorDomain 6）。
/// 无线程安全的全局状态，调用方缓存即可。
FOUNDATION_EXPORT NSString * _Nullable FLEXingNetworkContentBlockerJSON(
    NSArray<FLEXingNetworkRule *> *rules);

NS_ASSUME_NONNULL_END
