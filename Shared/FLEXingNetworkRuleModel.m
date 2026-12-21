//
//  FLEXingNetworkRuleModel.m
//  FlexPatch — 网络规则模型 / 匹配引擎 / 文本解析
//

#import "FLEXingNetworkRuleModel.h"
#import <arpa/inet.h>
#import <sys/socket.h>

#pragma mark - 基础工具

static NSString *FLEXingNetTrim(NSString *s) {
    if (![s isKindOfClass:NSString.class]) return @"";
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

NSString *FLEXingNetworkRuleTypeIdentifier(FLEXingNetworkRuleType type) {
    switch (type) {
        case FLEXingNetworkRuleTypeDomain: return @"domain";
        case FLEXingNetworkRuleTypeDomainSuffix: return @"domainSuffix";
        case FLEXingNetworkRuleTypeKeyword: return @"keyword";
        case FLEXingNetworkRuleTypeIPCIDR: return @"ipCIDR";
        case FLEXingNetworkRuleTypeURLRegex: return @"urlRegex";
        case FLEXingNetworkRuleTypeHosts: return @"hosts";
    }
    return @"domain";
}

NSString *FLEXingNetworkRuleTypeDisplayName(FLEXingNetworkRuleType type) {
    switch (type) {
        case FLEXingNetworkRuleTypeDomain: return @"域名";
        case FLEXingNetworkRuleTypeDomainSuffix: return @"域名后缀";
        case FLEXingNetworkRuleTypeKeyword: return @"关键词";
        case FLEXingNetworkRuleTypeIPCIDR: return @"IP/CIDR";
        case FLEXingNetworkRuleTypeURLRegex: return @"URL 正则";
        case FLEXingNetworkRuleTypeHosts: return @"Hosts";
    }
    return @"域名";
}

BOOL FLEXingNetworkRuleTypeFromIdentifier(NSString *identifier, FLEXingNetworkRuleType *outType) {
    NSString *s = FLEXingNetTrim(identifier).lowercaseString;
    if (s.length == 0) return NO;
    FLEXingNetworkRuleType t;
    if ([s isEqualToString:@"domain"] || [s isEqualToString:@"host"]) t = FLEXingNetworkRuleTypeDomain;
    else if ([s isEqualToString:@"domainsuffix"] || [s isEqualToString:@"domain-suffix"] ||
             [s isEqualToString:@"host-suffix"]) t = FLEXingNetworkRuleTypeDomainSuffix;
    else if ([s isEqualToString:@"keyword"] || [s isEqualToString:@"domainkeyword"] ||
             [s isEqualToString:@"domain-keyword"]) t = FLEXingNetworkRuleTypeKeyword;
    else if ([s isEqualToString:@"ipcidr"] || [s isEqualToString:@"ip-cidr"] ||
             [s isEqualToString:@"ip-cidr6"]) t = FLEXingNetworkRuleTypeIPCIDR;
    else if ([s isEqualToString:@"urlregex"] || [s isEqualToString:@"url-regex"] ||
             [s isEqualToString:@"regex"]) t = FLEXingNetworkRuleTypeURLRegex;
    else if ([s isEqualToString:@"hosts"] || [s isEqualToString:@"hostsfile"]) t = FLEXingNetworkRuleTypeHosts;
    else return NO;
    if (outType) *outType = t;
    return YES;
}

NSString *FLEXingNetworkRuleActionIdentifier(FLEXingNetworkRuleAction action) {
    return action == FLEXingNetworkRuleActionAllow ? @"allow" : @"block";
}

NSString *FLEXingNetworkRuleActionDisplayName(FLEXingNetworkRuleAction action) {
    return action == FLEXingNetworkRuleActionAllow ? @"允许" : @"拦截";
}

static BOOL FLEXingNetIsIPv4(NSString *s) {
    struct in_addr a;
    return s.length > 0 && inet_pton(AF_INET, s.UTF8String, &a) == 1;
}

static BOOL FLEXingNetIsIPv6(NSString *s) {
    NSString *t = s;
    if ([t hasPrefix:@"["] && [t hasSuffix:@"]"] && t.length > 2) {
        t = [t substringWithRange:NSMakeRange(1, t.length - 2)];
    }
    struct in6_addr a;
    return t.length > 0 && inet_pton(AF_INET6, t.UTF8String, &a) == 1;
}

static BOOL FLEXingNetIsIPAddress(NSString *s) {
    return FLEXingNetIsIPv4(s) || FLEXingNetIsIPv6(s);
}

static BOOL FLEXingNetIsNullRouteIP(NSString *s) {
    return [s isEqualToString:@"0.0.0.0"] || [s isEqualToString:@"127.0.0.1"] ||
           [s isEqualToString:@"::"] || [s isEqualToString:@"::1"] ||
           [s isEqualToString:@"0:0:0:0:0:0:0:0"] || [s isEqualToString:@"0:0:0:0:0:0:0:1"];
}

/// 比较 IP 与 CIDR（支持 IPv4 / IPv6），非法输入返回 NO。
static BOOL FLEXingNetIPMatchesCIDR(NSString *ip, NSString *cidrPattern) {
    if (ip.length == 0 || cidrPattern.length == 0) return NO;
    NSArray<NSString *> *segments = [cidrPattern componentsSeparatedByString:@"/"];
    NSString *base = FLEXingNetTrim(segments.firstObject);
    NSInteger prefix = -1;
    if (segments.count > 1) {
        NSString *p = FLEXingNetTrim(segments[1]);
        if (p.length == 0) return NO;
        for (NSUInteger i = 0; i < p.length; i++) {
            unichar c = [p characterAtIndex:i];
            if (c < '0' || c > '9') return NO;
        }
        prefix = p.integerValue;
    }

    unsigned char ip4[4], base4[4], ip6[16], base6Bytes[16];
    if (inet_pton(AF_INET, base.UTF8String, base4) == 1) {
        if (inet_pton(AF_INET, ip.UTF8String, ip4) != 1) return NO;
        if (segments.count == 1) prefix = 32;
        if (prefix < 0 || prefix > 32) return NO;
        NSInteger fullBytes = prefix / 8;
        NSInteger remBits = prefix % 8;
        for (NSInteger i = 0; i < fullBytes; i++) {
            if (ip4[i] != base4[i]) return NO;
        }
        if (remBits > 0) {
            unsigned char mask = (unsigned char)(0xFF << (8 - remBits));
            if ((ip4[fullBytes] & mask) != (base4[fullBytes] & mask)) return NO;
        }
        return YES;
    }
    NSString *base6Text = base;
    if ([base6Text hasPrefix:@"["] && [base6Text hasSuffix:@"]"] && base6Text.length > 2) {
        base6Text = [base6Text substringWithRange:NSMakeRange(1, base6Text.length - 2)];
    }
    if (inet_pton(AF_INET6, base6Text.UTF8String, base6Bytes) == 1) {
        if (inet_pton(AF_INET6, ip.UTF8String, ip6) != 1) return NO;
        if (segments.count == 1) prefix = 128;
        if (prefix < 0 || prefix > 128) return NO;
        NSInteger fullBytes = prefix / 8;
        NSInteger remBits = prefix % 8;
        for (NSInteger i = 0; i < fullBytes; i++) {
            if (ip6[i] != base6Bytes[i]) return NO;
        }
        if (remBits > 0) {
            unsigned char mask = (unsigned char)(0xFF << (8 - remBits));
            if ((ip6[fullBytes] & mask) != (base6Bytes[fullBytes] & mask)) return NO;
        }
        return YES;
    }
    return NO;
}

NSString * _Nullable FLEXingNetworkNormalizeHost(NSString * _Nullable raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *s = FLEXingNetTrim(raw).lowercaseString;
    if (s.length == 0) return nil;
    NSRange scheme = [s rangeOfString:@"://"];
    if (scheme.location != NSNotFound) {
        s = [s substringFromIndex:scheme.location + scheme.length];
    }
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    NSCharacterSet *stop = [NSCharacterSet characterSetWithCharactersInString:@"/?#"];
    NSRange stopRange = [s rangeOfCharacterFromSet:stop];
    if (stopRange.location != NSNotFound) s = [s substringToIndex:stopRange.location];
    NSRange atRange = [s rangeOfString:@"@"];
    if (atRange.location != NSNotFound) {
        s = [s substringFromIndex:atRange.location + 1];
    }
    if ([s hasPrefix:@"["]) {
        NSRange close = [s rangeOfString:@"]"];
        if (close.location != NSNotFound) {
            s = [s substringWithRange:NSMakeRange(1, close.location - 1)];
        }
    } else {
        NSRange colon = [s rangeOfString:@":"];
        if (colon.location != NSNotFound) {
            // 仅一个冒号时按 host:port 处理；IPv6 字面量应带方括号
            if ([s rangeOfString:@":" options:0 range:NSMakeRange(colon.location + 1, s.length - colon.location - 1)].location == NSNotFound) {
                s = [s substringToIndex:colon.location];
            }
        }
    }
    while ([s hasSuffix:@"."]) s = [s substringToIndex:s.length - 1];
    return s.length > 0 ? s : nil;
}

/// 常见的二级公共后缀标签（com.cn / co.uk / com.hk 等）：当最后两段形如
/// `com.xx` / `co.xx` 时，后缀本身占两段，基域名要多保留一段。
static NSSet<NSString *> *FLEXingNetCompoundSecondLevelLabels(void) {
    static NSSet<NSString *> *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[@"com", @"net", @"org", @"gov", @"edu", @"ac", @"co",
                                    @"ne", @"or", @"mil", @"sch", @"go", @"gob", @"gouv",
                                    @"nic", @"res", @"idv", @"muni", @"ed", @"lg"]];
    });
    return set;
}

NSString * _Nullable FLEXingNetworkSuffixPatternForHost(NSString * _Nullable raw) {
    NSString *host = FLEXingNetworkNormalizeHost(raw);
    if (host.length == 0) return nil;
    // IP 字面量没有「子域名」概念，原样返回。
    if (FLEXingNetIsIPAddress(host)) return host;
    NSArray<NSString *> *labels = [host componentsSeparatedByString:@"."];
    if (labels.count <= 2) return host;
    for (NSString *label in labels) {
        if (label.length == 0) return host;
    }
    NSString *last = labels.lastObject;
    NSString *secondLast = labels[labels.count - 2];
    NSUInteger suffixLabels = 1;
    if (last.length == 2 && [FLEXingNetCompoundSecondLevelLabels() containsObject:secondLast]) {
        suffixLabels = 2;
    }
    NSUInteger keep = suffixLabels + 1;
    if (labels.count <= keep) return host;
    return [[labels subarrayWithRange:NSMakeRange(labels.count - keep, keep)]
        componentsJoinedByString:@"."];
}

static BOOL FLEXingNetLooksLikeHostname(NSString *s) {
    if (s.length == 0 || s.length > 253) return NO;
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n/:?#@*,;\"'<>\\|"];
    if ([s rangeOfCharacterFromSet:bad].location != NSNotFound) return NO;
    if ([s isEqualToString:@"."]) return NO;
    return YES;
}

static NSString *FLEXingNetNormalizePattern(NSString *pattern, FLEXingNetworkRuleType type) {
    NSString *t = FLEXingNetTrim(pattern);
    if (type == FLEXingNetworkRuleTypeURLRegex) return t;
    if (type == FLEXingNetworkRuleTypeIPCIDR) {
        return [[t stringByReplacingOccurrencesOfString:@" " withString:@""] lowercaseString];
    }
    NSString *lower = t.lowercaseString;
    while ([lower hasSuffix:@"."]) lower = [lower substringToIndex:lower.length - 1];
    if (type == FLEXingNetworkRuleTypeDomainSuffix) {
        while ([lower hasPrefix:@"*."]) lower = [lower substringFromIndex:2];
        while ([lower hasPrefix:@"."]) lower = [lower substringFromIndex:1];
    }
    return lower;
}

#pragma mark - FLEXingNetworkMatchResult

@interface FLEXingNetworkMatchResult ()
@property (nonatomic, assign, readwrite) BOOL matched;
@property (nonatomic, assign, readwrite) FLEXingNetworkRuleAction action;
@property (nonatomic, strong, readwrite, nullable) FLEXingNetworkRule *rule;
@end

@implementation FLEXingNetworkMatchResult
@end

#pragma mark - FLEXingNetworkRule

@implementation FLEXingNetworkRule

+ (instancetype)ruleWithType:(FLEXingNetworkRuleType)type
                      action:(FLEXingNetworkRuleAction)action
                     pattern:(NSString *)pattern {
    FLEXingNetworkRule *rule = [FLEXingNetworkRule new];
    rule.ruleUUID = [NSUUID UUID].UUIDString;
    rule.type = type;
    rule.action = action;
    rule.pattern = pattern ?: @"";
    rule.priority = 100;
    rule.appScope = @"";
    rule.enabled = YES;
    rule.source = @"local";
    rule.updatedAt = [[NSDate date] timeIntervalSince1970];
    return rule;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _ruleUUID = [NSUUID UUID].UUIDString;
        _priority = 100;
        _appScope = @"";
        _enabled = YES;
        _source = @"local";
        _updatedAt = [[NSDate date] timeIntervalSince1970];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    FLEXingNetworkRule *c = [[FLEXingNetworkRule alloc] init];
    c.ruleUUID = self.ruleUUID;
    c.type = self.type;
    c.action = self.action;
    c.pattern = self.pattern;
    c.hostsIP = self.hostsIP;
    c.priority = self.priority;
    c.appScope = self.appScope;
    c.enabled = self.enabled;
    c.note = self.note;
    c.source = self.source;
    c.subscriptionID = self.subscriptionID;
    c.subscriptionName = self.subscriptionName;
    c.updatedAt = self.updatedAt;
    return c;
}

- (NSString *)normalizedAppScope {
    NSString *scope = FLEXingNetTrim(self.appScope ?: @"");
    if ([scope isEqualToString:@"*"] || [scope isEqualToString:@"all"]) return @"";
    return scope;
}

- (BOOL)appliesToBundle:(NSString *)bundleID {
    NSString *scope = [self normalizedAppScope];
    if (scope.length == 0) return YES;
    if (bundleID.length == 0) return NO;
    return [scope isEqualToString:bundleID];
}

- (NSString *)dedupeKey {
    NSString *scope = [self normalizedAppScope].lowercaseString;
    NSString *pattern = self.pattern ?: @"";
    switch (self.type) {
        case FLEXingNetworkRuleTypeURLRegex:
            break;
        default:
            pattern = FLEXingNetNormalizePattern(pattern, self.type);
            break;
    }
    NSString *hostsIP = FLEXingNetTrim(self.hostsIP ?: @"").lowercaseString;
    return [NSString stringWithFormat:@"%@|%ld|%@|%@", scope ?: @"",
            (long)self.type, pattern, hostsIP];
}

- (NSString *)normalizedPattern {
    return FLEXingNetNormalizePattern(self.pattern ?: @"", self.type);
}

- (NSString *)validationError {
    NSString *pattern = FLEXingNetTrim(self.pattern ?: @"");
    if (pattern.length == 0) return @"匹配内容不能为空";
    switch (self.type) {
        case FLEXingNetworkRuleTypeDomain:
        case FLEXingNetworkRuleTypeHosts:
        case FLEXingNetworkRuleTypeDomainSuffix: {
            NSString *p = FLEXingNetNormalizePattern(pattern, self.type);
            if (!FLEXingNetLooksLikeHostname(p)) return @"域名格式不合法（不能包含协议、路径、空格或端口）";
            return nil;
        }
        case FLEXingNetworkRuleTypeKeyword:
            return nil;
        case FLEXingNetworkRuleTypeIPCIDR: {
            NSString *p = FLEXingNetNormalizePattern(pattern, self.type);
            NSArray<NSString *> *seg = [p componentsSeparatedByString:@"/"];
            NSString *base = FLEXingNetTrim(seg.firstObject);
            if (!FLEXingNetIsIPAddress(base)) return @"IP 地址格式不合法";
            if (seg.count > 2) return @"CIDR 格式应为 IP/前缀长度";
            if (seg.count == 2) {
                NSString *prefixText = FLEXingNetTrim(seg[1]);
                if (prefixText.length == 0) return @"CIDR 前缀长度不能为空";
                for (NSUInteger i = 0; i < prefixText.length; i++) {
                    unichar c = [prefixText characterAtIndex:i];
                    if (c < '0' || c > '9') return @"CIDR 前缀长度必须为数字";
                }
                NSInteger value = prefixText.integerValue;
                if (FLEXingNetIsIPv4(base) && (value < 0 || value > 32)) return @"IPv4 前缀长度应为 0~32";
                if (FLEXingNetIsIPv6(base) && (value < 0 || value > 128)) return @"IPv6 前缀长度应为 0~128";
            }
            return nil;
        }
        case FLEXingNetworkRuleTypeURLRegex: {
            NSError *err = nil;
            NSRegularExpression *regex = [NSRegularExpression
                regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:&err];
            if (!regex) return @"正则表达式无效";
            return nil;
        }
    }
    return nil;
}

- (NSDictionary *)toDictionary {
    NSString *type = FLEXingNetworkRuleTypeIdentifier(self.type);
    NSString *action = FLEXingNetworkRuleActionIdentifier(self.action);
    return @{
        @"uuid": self.ruleUUID ?: @"",
        @"type": type ?: @"domain",
        @"action": action ?: @"block",
        @"pattern": self.pattern ?: @"",
        @"hostsIP": self.hostsIP ?: @"",
        @"priority": @(self.priority),
        @"appScope": [self normalizedAppScope],
        @"enabled": @(self.enabled),
        @"note": self.note ?: @"",
        @"source": self.source ?: @"local",
        @"subscriptionID": self.subscriptionID ?: @"",
        @"subscriptionName": self.subscriptionName ?: @"",
        @"updatedAt": @(self.updatedAt),
    };
}

+ (instancetype)fromDictionary:(NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    FLEXingNetworkRule *rule = [[FLEXingNetworkRule alloc] init];
    NSString *pattern = @"";
    id rawPattern = dict[@"pattern"];
    if ([rawPattern isKindOfClass:NSString.class]) pattern = rawPattern;
    else if ([rawPattern isKindOfClass:NSNumber.class]) pattern = [rawPattern description];

    FLEXingNetworkRuleType type = FLEXingNetworkRuleTypeDomain;
    id rawType = dict[@"type"];
    if ([rawType isKindOfClass:NSNumber.class]) {
        NSInteger v = [rawType integerValue];
        if (v >= 0 && v <= FLEXingNetworkRuleTypeHosts) type = (FLEXingNetworkRuleType)v;
    } else if ([rawType isKindOfClass:NSString.class]) {
        if (!FLEXingNetworkRuleTypeFromIdentifier(rawType, &type)) {
            NSString *lower = FLEXingNetTrim(rawType).lowercaseString;
            if ([lower isEqualToString:@"domain-suffix"]) type = FLEXingNetworkRuleTypeDomainSuffix;
            else if ([lower isEqualToString:@"domain-keyword"]) type = FLEXingNetworkRuleTypeKeyword;
            else type = FLEXingNetworkRuleTypeDomain;
        }
    }
    // 允许 "*." 前缀的域名自动归类为后缀规则
    if (type == FLEXingNetworkRuleTypeDomain && [FLEXingNetTrim(pattern) hasPrefix:@"*."]) {
        type = FLEXingNetworkRuleTypeDomainSuffix;
    }
    rule.type = type;
    rule.pattern = FLEXingNetTrim(pattern);

    FLEXingNetworkRuleAction action = FLEXingNetworkRuleActionBlock;
    id rawAction = dict[@"action"];
    if ([rawAction isKindOfClass:NSNumber.class]) {
        action = [rawAction integerValue] == FLEXingNetworkRuleActionAllow
            ? FLEXingNetworkRuleActionAllow : FLEXingNetworkRuleActionBlock;
    } else if ([rawAction isKindOfClass:NSString.class]) {
        NSString *a = FLEXingNetTrim(rawAction).lowercaseString;
        if ([a isEqualToString:@"allow"] || [a isEqualToString:@"direct"] || [a isEqualToString:@"proxy"]) {
            action = FLEXingNetworkRuleActionAllow;
        }
    }
    rule.action = action;

    id uuid = dict[@"uuid"] ?: dict[@"ruleUUID"];
    if ([uuid isKindOfClass:NSString.class] && ((NSString *)uuid).length > 0) {
        rule.ruleUUID = uuid;
    }
    id hostsIP = dict[@"hostsIP"] ?: dict[@"ip"];
    if ([hostsIP isKindOfClass:NSString.class]) {
        NSString *h = FLEXingNetTrim(hostsIP).lowercaseString;
        rule.hostsIP = h.length > 0 ? h : nil;
    }
    id priority = dict[@"priority"];
    rule.priority = [priority respondsToSelector:@selector(integerValue)] ? [priority integerValue] : 100;
    id scope = dict[@"appScope"] ?: dict[@"scope"];
    rule.appScope = [scope isKindOfClass:NSString.class] ? FLEXingNetTrim(scope) : @"";
    if ([rule.appScope isEqualToString:@"*"]) rule.appScope = @"";
    id enabled = dict[@"enabled"];
    rule.enabled = [enabled respondsToSelector:@selector(boolValue)] ? [enabled boolValue] : YES;
    id note = dict[@"note"];
    rule.note = [note isKindOfClass:NSString.class] ? note : nil;
    id sid = dict[@"subscriptionID"];
    id sname = dict[@"subscriptionName"];
    rule.subscriptionID = [sid isKindOfClass:NSString.class] && ((NSString *)sid).length ? sid : nil;
    rule.subscriptionName = [sname isKindOfClass:NSString.class] && ((NSString *)sname).length ? sname : nil;
    id source = dict[@"source"];
    if ([source isKindOfClass:NSString.class] && ((NSString *)source).length > 0) {
        rule.source = source;
    } else {
        rule.source = rule.subscriptionID.length > 0 ? @"subscription" : @"local";
    }
    id updatedAt = dict[@"updatedAt"];
    rule.updatedAt = [updatedAt respondsToSelector:@selector(doubleValue)]
        ? [updatedAt doubleValue] : [[NSDate date] timeIntervalSince1970];
    return rule;
}

@end

#pragma mark - FLEXingNetworkMatcher

@interface FLEXingNetworkCompiledRegex : NSObject
@property (nonatomic, strong) FLEXingNetworkRule *rule;
@property (nonatomic, strong) NSRegularExpression *regex;
@end
@implementation FLEXingNetworkCompiledRegex
@end

@interface FLEXingNetworkMatcher () {
    NSArray<FLEXingNetworkRule *> *_sortedRules;
    NSDictionary<NSString *, NSArray<FLEXingNetworkRule *> *> *_exactMap;
    NSDictionary<NSString *, NSArray<FLEXingNetworkRule *> *> *_suffixMap;
    NSArray<FLEXingNetworkRule *> *_keywordRules;
    NSArray<FLEXingNetworkRule *> *_ipRules;
    NSArray<FLEXingNetworkCompiledRegex *> *_regexRules;
    NSMapTable<FLEXingNetworkRule *, NSNumber *> *_rankTable;
    NSUInteger _ruleCount;
    BOOL _hasBlockRules;
}
@end

static NSInteger FLEXingNetworkTypeSpecificity(FLEXingNetworkRuleType type) {
    switch (type) {
        case FLEXingNetworkRuleTypeDomain: return 0;
        case FLEXingNetworkRuleTypeHosts: return 1;
        case FLEXingNetworkRuleTypeURLRegex: return 2;
        case FLEXingNetworkRuleTypeDomainSuffix: return 3;
        case FLEXingNetworkRuleTypeKeyword: return 4;
        case FLEXingNetworkRuleTypeIPCIDR: return 5;
    }
    return 6;
}

@implementation FLEXingNetworkMatcher

- (instancetype)initWithRules:(NSArray<FLEXingNetworkRule *> *)rules {
    self = [super init];
    if (!self) return nil;

    NSMutableArray<FLEXingNetworkRule *> *valid = [NSMutableArray array];
    for (FLEXingNetworkRule *rule in rules ?: @[]) {
        if (![rule isKindOfClass:FLEXingNetworkRule.class]) continue;
        if ([rule validationError] != nil) continue;
        [valid addObject:rule];
    }
    // 稳定排序：优先级高者先；同优先级 Allow 先于 Block；同动作按类型精确度。
    NSArray<FLEXingNetworkRule *> *original = [valid copy];
    NSMapTable<FLEXingNetworkRule *, NSNumber *> *originalIndex =
        [NSMapTable strongToStrongObjectsMapTable];
    [original enumerateObjectsUsingBlock:^(FLEXingNetworkRule *rule, NSUInteger idx, BOOL *stop) {
        [originalIndex setObject:@(idx) forKey:rule];
    }];
    _sortedRules = [original sortedArrayUsingComparator:^NSComparisonResult(FLEXingNetworkRule *a, FLEXingNetworkRule *b) {
        if (a.priority != b.priority) return a.priority > b.priority ? NSOrderedAscending : NSOrderedDescending;
        if (a.action != b.action) {
            return a.action == FLEXingNetworkRuleActionAllow ? NSOrderedAscending : NSOrderedDescending;
        }
        NSInteger sa = FLEXingNetworkTypeSpecificity(a.type);
        NSInteger sb = FLEXingNetworkTypeSpecificity(b.type);
        if (sa != sb) return sa < sb ? NSOrderedAscending : NSOrderedDescending;
        NSUInteger ia = [[originalIndex objectForKey:a] unsignedIntegerValue];
        NSUInteger ib = [[originalIndex objectForKey:b] unsignedIntegerValue];
        if (ia == ib) return NSOrderedSame;
        return ia < ib ? NSOrderedAscending : NSOrderedDescending;
    }];
    _ruleCount = _sortedRules.count;

    _rankTable = [NSMapTable strongToStrongObjectsMapTable];
    NSMutableDictionary<NSString *, NSMutableArray<FLEXingNetworkRule *> *> *exact =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<FLEXingNetworkRule *> *> *suffix =
        [NSMutableDictionary dictionary];
    NSMutableArray<FLEXingNetworkRule *> *keywords = [NSMutableArray array];
    NSMutableArray<FLEXingNetworkRule *> *ipRules = [NSMutableArray array];
    NSMutableArray<FLEXingNetworkCompiledRegex *> *regexRules = [NSMutableArray array];
    __block BOOL hasBlock = NO;

    [_sortedRules enumerateObjectsUsingBlock:^(FLEXingNetworkRule *rule, NSUInteger idx, BOOL *stop) {
        [_rankTable setObject:@(idx) forKey:rule];
        if (!rule.enabled) return;
        if (rule.action == FLEXingNetworkRuleActionBlock) hasBlock = YES;
        NSString *pattern = [rule normalizedPattern];
        switch (rule.type) {
            case FLEXingNetworkRuleTypeDomain:
            case FLEXingNetworkRuleTypeHosts: {
                NSMutableArray *list = exact[pattern];
                if (!list) { list = [NSMutableArray array]; exact[pattern] = list; }
                [list addObject:rule];
                break;
            }
            case FLEXingNetworkRuleTypeDomainSuffix: {
                NSMutableArray *list = suffix[pattern];
                if (!list) { list = [NSMutableArray array]; suffix[pattern] = list; }
                [list addObject:rule];
                break;
            }
            case FLEXingNetworkRuleTypeKeyword:
                [keywords addObject:rule];
                break;
            case FLEXingNetworkRuleTypeIPCIDR:
                [ipRules addObject:rule];
                break;
            case FLEXingNetworkRuleTypeURLRegex: {
                NSError *err = nil;
                NSRegularExpression *regex = [NSRegularExpression
                    regularExpressionWithPattern:pattern
                                         options:NSRegularExpressionCaseInsensitive
                                           error:&err];
                if (regex) {
                    FLEXingNetworkCompiledRegex *c = [FLEXingNetworkCompiledRegex new];
                    c.rule = rule;
                    c.regex = regex;
                    [regexRules addObject:c];
                }
                break;
            }
        }
    }];

    NSMutableDictionary *exactCopy = [NSMutableDictionary dictionaryWithCapacity:exact.count];
    for (NSString *key in exact) exactCopy[key] = [exact[key] copy];
    NSMutableDictionary *suffixCopy = [NSMutableDictionary dictionaryWithCapacity:suffix.count];
    for (NSString *key in suffix) suffixCopy[key] = [suffix[key] copy];
    _exactMap = [exactCopy copy];
    _suffixMap = [suffixCopy copy];
    _keywordRules = [keywords copy];
    _ipRules = [ipRules copy];
    _regexRules = [regexRules copy];
    _hasBlockRules = hasBlock;
    return self;
}

- (FLEXingNetworkMatchResult *)matchHost:(NSString *)host
                               URLString:(NSString *)urlString
                              resolvedIP:(NSString *)resolvedIP
                        includeURLRules:(BOOL)includeURLRules
                                bundleID:(NSString *)bundleID {
    FLEXingNetworkMatchResult *result = [FLEXingNetworkMatchResult new];
    NSString *normalizedHost = FLEXingNetworkNormalizeHost(host);
    NSString *url = [urlString isKindOfClass:NSString.class] ? urlString.lowercaseString : @"";
    if (normalizedHost.length == 0 && url.length == 0) return result;
    if (normalizedHost.length == 0) {
        // 从 URL 里退一步取主机名（调用方只传 URLString 的情况）
        NSURL *parsed = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
        normalizedHost = FLEXingNetworkNormalizeHost(parsed.host);
        if (normalizedHost.length == 0) {
            normalizedHost = FLEXingNetworkNormalizeHost(urlString);
        }
    }

    __block NSUInteger bestRank = NSNotFound;
    __block FLEXingNetworkRule *bestRule = nil;

    void (^consider)(FLEXingNetworkRule *) = ^(FLEXingNetworkRule *rule) {
        if (!rule || !rule.enabled) return;
        if (![rule appliesToBundle:bundleID]) return;
        NSNumber *rankNumber = [self->_rankTable objectForKey:rule];
        NSUInteger rank = rankNumber ? rankNumber.unsignedIntegerValue : NSNotFound;
        if (rank < bestRank) {
            bestRank = rank;
            bestRule = rule;
        }
    };

    // 1. 精确域名 / Hosts
    if (normalizedHost.length > 0) {
        for (FLEXingNetworkRule *rule in self->_exactMap[normalizedHost] ?: @[]) consider(rule);
        // 2. 域名后缀：逐级去掉最左标签查表
        NSString *cursor = normalizedHost;
        while (cursor.length > 0) {
            for (FLEXingNetworkRule *rule in self->_suffixMap[cursor] ?: @[]) consider(rule);
            NSRange dot = [cursor rangeOfString:@"."];
            if (dot.location == NSNotFound) break;
            cursor = [cursor substringFromIndex:dot.location + 1];
        }
        // 3. 关键词
        for (FLEXingNetworkRule *rule in self->_keywordRules) {
            NSString *kw = [rule normalizedPattern];
            if (kw.length == 0) continue;
            if ([normalizedHost containsString:kw] || (includeURLRules && url.length > 0 && [url containsString:kw])) {
                consider(rule);
            }
        }
    } else if (includeURLRules && url.length > 0) {
        for (FLEXingNetworkRule *rule in self->_keywordRules) {
            NSString *kw = [rule normalizedPattern];
            if (kw.length > 0 && [url containsString:kw]) consider(rule);
        }
    }

    // 4. IP / CIDR
    if (self->_ipRules.count > 0) {
        NSString *ipCandidate = nil;
        NSString *resolved = FLEXingNetTrim(resolvedIP ?: @"");
        if (resolved.length > 0 && FLEXingNetIsIPAddress(resolved)) ipCandidate = resolved;
        else if (normalizedHost.length > 0 && FLEXingNetIsIPAddress(normalizedHost)) ipCandidate = normalizedHost;
        if (ipCandidate.length > 0) {
            for (FLEXingNetworkRule *rule in self->_ipRules) {
                if (FLEXingNetIPMatchesCIDR(ipCandidate, [rule normalizedPattern])) consider(rule);
            }
        }
    }

    // 5. URL 正则（仅 URL 加载层 / WebView）
    if (includeURLRules && urlString.length > 0 && self->_regexRules.count > 0) {
        NSRange full = NSMakeRange(0, urlString.length);
        for (FLEXingNetworkCompiledRegex *c in self->_regexRules) {
            if ([c.regex firstMatchInString:urlString options:0 range:full] != nil) consider(c.rule);
        }
    }

    if (bestRule) {
        result.matched = YES;
        result.action = bestRule.action;
        result.rule = bestRule;
    }
    return result;
}

@end

#pragma mark - 文本解析

static BOOL FLEXingNetPolicyKnown(NSString *policy, FLEXingNetworkRuleAction *outAction) {
    NSString *p = FLEXingNetTrim(policy).lowercaseString;
    if (p.length == 0) return NO;
    if ([p isEqualToString:@"allow"] || [p isEqualToString:@"direct"] || [p isEqualToString:@"proxy"] ||
        [p isEqualToString:@"allow-200"] || [p isEqualToString:@"bypass"]) {
        if (outAction) *outAction = FLEXingNetworkRuleActionAllow;
        return YES;
    }
    if ([p isEqualToString:@"reject"] || [p isEqualToString:@"block"] || [p isEqualToString:@"reject-img"] ||
        [p isEqualToString:@"reject-200"] || [p isEqualToString:@"reject-dict"] || [p isEqualToString:@"reject-array"] ||
        [p isEqualToString:@"reject-drop"] || [p isEqualToString:@"reject-no-drop"] || [p isEqualToString:@"reject-tinygif"] ||
        [p hasPrefix:@"reject-"] || [p hasPrefix:@"block"]) {
        if (outAction) *outAction = FLEXingNetworkRuleActionBlock;
        return YES;
    }
    return NO;
}

static NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromQXLine(NSString *line);

static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromSingle(FLEXingNetworkRuleType type,
                                                               FLEXingNetworkRuleAction action,
                                                               NSString *pattern,
                                                               NSString *hostsIP) {
    NSMutableArray<FLEXingNetworkRule *> *out = [NSMutableArray array];
    NSString *normalized = type == FLEXingNetworkRuleTypeURLRegex
        ? FLEXingNetTrim(pattern) : FLEXingNetNormalizePattern(pattern, type);
    if (normalized.length == 0) return out;
    FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:type action:action pattern:normalized];
    rule.hostsIP = hostsIP;
    rule.source = @"local";
    if ([rule validationError] == nil) [out addObject:rule];
    return out;
}

/// Surge DOMAIN-SET / Clash `+.domain` / SmartDNS `-.domain` / `*.domain` / `.domain` 后缀行
static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromSuffixToken(NSString *token,
                                                                     FLEXingNetworkRuleAction action) {
    NSString *s = FLEXingNetTrim(token);
    while ([s hasPrefix:@"+."] || [s hasPrefix:@"*."] || [s hasPrefix:@"-."]) {
        s = [s substringFromIndex:2];
    }
    while ([s hasPrefix:@"."]) s = [s substringFromIndex:1];
    if (!FLEXingNetLooksLikeHostname(s) || [s rangeOfString:@"."].location == NSNotFound) return @[];
    return FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeDomainSuffix, action, s, nil);
}

/// AdGuard / AdGuard Home：`||domain^`、`@@||domain^`、`*keyword*`
static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromAdGuardLine(NSString *line) {
    NSString *s = FLEXingNetTrim(line);
    BOOL allow = NO;
    if ([s hasPrefix:@"@@"]) {
        allow = YES;
        s = [s substringFromIndex:2];
    }
    FLEXingNetworkRuleAction action = allow ? FLEXingNetworkRuleActionAllow : FLEXingNetworkRuleActionBlock;
    if ([s hasPrefix:@"||"]) {
        NSString *rest = [s substringFromIndex:2];
        NSCharacterSet *stop = [NSCharacterSet characterSetWithCharactersInString:@"^/$|"];
        NSRange r = [rest rangeOfCharacterFromSet:stop];
        if (r.location != NSNotFound) rest = [rest substringToIndex:r.location];
        rest = FLEXingNetTrim(rest);
        if (rest.length == 0) return @[];
        // 含通配符的域名规则不精确，跳过
        if ([rest rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"*"]].location != NSNotFound) {
            return @[];
        }
        return FLEXingNetRulesFromSuffixToken(rest, action);
    }
    // `|http://...`、`/regex/` 等 URL 级规则不识别
    if ([s hasPrefix:@"|"] || [s hasPrefix:@"/"]) return @[];
    if (s.length > 2 && [s hasPrefix:@"*"] && [s hasSuffix:@"*"]) {
        NSString *inner = FLEXingNetTrim([s substringWithRange:NSMakeRange(1, s.length - 2)]);
        if (inner.length == 0) return @[];
        if ([inner rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"*|/^$"]].location != NSNotFound) {
            return @[];
        }
        return FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeKeyword, action, inner, nil);
    }
    return @[];
}

/// Dnsmasq `address=/domain/#`、SmartDNS `address /-.domain/#`（含多域名与目标 IP）
static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromAddressLine(NSString *line) {
    NSString *s = FLEXingNetTrim(line);
    NSString *lower = s.lowercaseString;
    if (![lower hasPrefix:@"address="] && ![lower hasPrefix:@"address "]) return @[];
    if (s.length <= 8) return @[];
    NSString *rest = FLEXingNetTrim([s substringFromIndex:8]);
    if (![rest hasPrefix:@"/"]) return @[];
    NSArray<NSString *> *parts = [rest componentsSeparatedByString:@"/"];
    if (parts.count < 3) return @[];
    NSString *target = FLEXingNetTrim(parts.lastObject);
    FLEXingNetworkRuleAction action = FLEXingNetworkRuleActionBlock;
    NSString *hostsIP = nil;
    BOOL hostsRule = NO;
    if (target.length > 0 && ![target isEqualToString:@"#"]) {
        if (!FLEXingNetIsIPAddress(target)) return @[];
        hostsIP = target.lowercaseString;
        if (FLEXingNetIsNullRouteIP(target)) {
            action = FLEXingNetworkRuleActionBlock;
        } else {
            action = FLEXingNetworkRuleActionAllow;
            hostsRule = YES;
        }
    }
    NSMutableArray<FLEXingNetworkRule *> *out = [NSMutableArray array];
    NSArray<NSString *> *domains = [parts subarrayWithRange:NSMakeRange(1, parts.count - 2)];
    for (NSString *d in domains) {
        NSString *dom = FLEXingNetTrim(d);
        if (dom.length == 0 || [dom isEqualToString:@"#"] || [dom isEqualToString:@"."]) continue;
        while ([dom hasPrefix:@"-."] || [dom hasPrefix:@"+."] || [dom hasPrefix:@"*."]) {
            dom = [dom substringFromIndex:2];
        }
        while ([dom hasPrefix:@"."]) dom = [dom substringFromIndex:1];
        if (!FLEXingNetLooksLikeHostname(dom) || [dom rangeOfString:@"."].location == NSNotFound) continue;
        if (hostsRule) {
            [out addObjectsFromArray:FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeHosts, action, dom, hostsIP)];
        } else {
            [out addObjectsFromArray:FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeDomainSuffix, action, dom, nil)];
        }
    }
    return out;
}

/// mosDNS / geosite 前缀规则：`full:`（精确）、`domain:`（后缀）、`keyword:`
static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromDomainListPrefix(NSString *line) {
    NSString *s = FLEXingNetTrim(line);
    NSString *lower = s.lowercaseString;
    FLEXingNetworkRuleType type;
    NSUInteger prefixLength = 0;
    if ([lower hasPrefix:@"full:"]) {
        type = FLEXingNetworkRuleTypeDomain;
        prefixLength = 5;
    } else if ([lower hasPrefix:@"domain:"]) {
        type = FLEXingNetworkRuleTypeDomainSuffix;
        prefixLength = 7;
    } else if ([lower hasPrefix:@"keyword:"]) {
        type = FLEXingNetworkRuleTypeKeyword;
        prefixLength = 8;
    } else {
        return @[];
    }
    if (s.length <= prefixLength) return @[];
    NSString *value = FLEXingNetTrim([s substringFromIndex:prefixLength]);
    if (value.length == 0) return @[];
    if (type == FLEXingNetworkRuleTypeDomainSuffix) {
        while ([value hasPrefix:@"+."] || [value hasPrefix:@"-."] || [value hasPrefix:@"*."]) {
            value = [value substringFromIndex:2];
        }
        while ([value hasPrefix:@"."]) value = [value substringFromIndex:1];
    }
    return FLEXingNetRulesFromSingle(type, FLEXingNetworkRuleActionBlock, value, nil);
}

/// Clash / Mihomo YAML 列表项：`- 'domain'`、`- '+.domain'`、`- DOMAIN-SUFFIX,x`、`- IP-CIDR,...`
static NSArray<FLEXingNetworkRule *> *FLEXingNetRulesFromYAMLItem(NSString *raw) {
    NSString *s = FLEXingNetTrim(raw);
    if ([s hasPrefix:@"-"]) s = FLEXingNetTrim([s substringFromIndex:1]);
    if (s.length >= 2) {
        unichar f = [s characterAtIndex:0];
        unichar l = [s characterAtIndex:s.length - 1];
        if ((f == '\'' && l == '\'') || (f == '"' && l == '"')) {
            s = FLEXingNetTrim([s substringWithRange:NSMakeRange(1, s.length - 2)]);
        }
    }
    if (s.length == 0 || [s hasPrefix:@"#"] || [s hasPrefix:@"//"]) return @[];
    if ([s rangeOfString:@","].location != NSNotFound) {
        return FLEXingNetworkRulesFromQXLine(s);
    }
    if ([s hasPrefix:@"+."] || [s hasPrefix:@"*."] || [s hasPrefix:@"-."] ||
        ([s hasPrefix:@"."] && s.length > 1)) {
        return FLEXingNetRulesFromSuffixToken(s, FLEXingNetworkRuleActionBlock);
    }
    if (FLEXingNetLooksLikeHostname(s) && [s rangeOfString:@"."].location != NSNotFound) {
        // Clash 规则集里裸域名 = DOMAIN（精确匹配）
        return FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeDomain, FLEXingNetworkRuleActionBlock, s, nil);
    }
    return @[];
}

static BOOL FLEXingNetIsKnownModuleSection(NSString *name) {
    static NSSet<NSString *> *sections;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sections = [NSSet setWithArray:@[
            @"rule", @"rules", @"filter",
            @"general", @"url rewrite", @"rewrite", @"map local", @"map remote",
            @"script", @"script filter", @"mitm", @"host", @"hosts",
            @"header rewrite", @"body rewrite", @"panel", @"plugin",
            @"proxy", @"proxies", @"proxy group", @"proxy groups", @"proxy-providers",
            @"server", @"dns", @"vpn", @"remote filter", @"rule-providers",
            @"sniffing", @"experimental", @"tun", @"listeners", @"inbound", @"outbound"
        ]];
    });
    return [sections containsObject:name];
}

static NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromQXLine(NSString *line) {
    NSMutableArray<FLEXingNetworkRule *> *out = [NSMutableArray array];
    NSString *trimmed = FLEXingNetTrim(line);
    if (trimmed.length == 0) return out;
    if ([trimmed hasPrefix:@"#"] || [trimmed hasPrefix:@"//"] || [trimmed hasPrefix:@";"] ||
        [trimmed hasPrefix:@"!"] || [trimmed hasPrefix:@"["]) return out;

    // ① hosts 格式：0.0.0.0 a.com b.com
    NSArray<NSString *> *tokens = [trimmed componentsSeparatedByCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    NSMutableArray<NSString *> *cleanTokens = [NSMutableArray array];
    for (NSString *t in tokens) {
        if (t.length > 0) [cleanTokens addObject:t];
    }
    if (cleanTokens.count >= 2 && FLEXingNetIsIPAddress(cleanTokens[0])) {
        NSString *ip = cleanTokens[0];
        FLEXingNetworkRuleAction action = FLEXingNetIsNullRouteIP(ip)
            ? FLEXingNetworkRuleActionBlock : FLEXingNetworkRuleActionAllow;
        for (NSUInteger i = 1; i < cleanTokens.count; i++) {
            NSString *host = cleanTokens[i];
            if ([host hasPrefix:@"#"]) break;
            if ([host isEqualToString:@"localhost"] || [host isEqualToString:@"localhost.localdomain"] ||
                [host isEqualToString:@"broadcasthost"] || [host isEqualToString:@"ip6-localhost"] ||
                [host isEqualToString:@"ip6-loopback"]) continue;
            NSString *normalized = FLEXingNetworkNormalizeHost(host);
            if (normalized.length == 0) continue;
            FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:FLEXingNetworkRuleTypeHosts
                                                                 action:action pattern:normalized];
            rule.hostsIP = ip.lowercaseString;
            rule.source = @"local";
            [out addObject:rule];
        }
        return out;
    }

    // ② AdGuard / AdGuard Home：||domain^ / @@||domain^ / *keyword*
    if ([trimmed hasPrefix:@"||"] || [trimmed hasPrefix:@"@@"] ||
        ([trimmed hasPrefix:@"*"] && [trimmed hasSuffix:@"*"] && trimmed.length > 2)) {
        NSArray<FLEXingNetworkRule *> *ad = FLEXingNetRulesFromAdGuardLine(trimmed);
        if (ad.count > 0) return ad;
    }
    // ③ Dnsmasq / SmartDNS：address=/domain/#、address /-.domain/#
    NSString *lowerTrimmed = trimmed.lowercaseString;
    if ([lowerTrimmed hasPrefix:@"address="] || [lowerTrimmed hasPrefix:@"address "]) {
        NSArray<FLEXingNetworkRule *> *addr = FLEXingNetRulesFromAddressLine(trimmed);
        if (addr.count > 0) return addr;
    }
    // ④ mosDNS / geosite 前缀：full: / domain: / keyword:
    if ([lowerTrimmed hasPrefix:@"full:"] || [lowerTrimmed hasPrefix:@"domain:"] ||
        [lowerTrimmed hasPrefix:@"keyword:"]) {
        NSArray<FLEXingNetworkRule *> *pre = FLEXingNetRulesFromDomainListPrefix(trimmed);
        if (pre.count > 0) return pre;
    }
    // ⑤ Surge DOMAIN-SET / Clash 后缀行：.domain / +.domain / *.domain
    if ([trimmed hasPrefix:@"+."] || [trimmed hasPrefix:@"*."] || [trimmed hasPrefix:@"-."] ||
        ([trimmed hasPrefix:@"."] && trimmed.length > 1)) {
        return FLEXingNetRulesFromSuffixToken(trimmed, FLEXingNetworkRuleActionBlock);
    }

    // ⑥ Quantumult X / Surge / Loon / Shadowrocket 规则：TYPE,value,policy[,options]
    if ([trimmed rangeOfString:@","].location == NSNotFound) {
        // ⑦ geosite 风格纯域名列表：按域名后缀拦截
        if ([trimmed rangeOfString:@"."].location != NSNotFound &&
            FLEXingNetLooksLikeHostname(trimmed) &&
            ![trimmed hasPrefix:@"-"] && ![trimmed hasPrefix:@"*"]) {
            return FLEXingNetRulesFromSingle(FLEXingNetworkRuleTypeDomainSuffix,
                                             FLEXingNetworkRuleActionBlock, trimmed, nil);
        }
        return out;
    }

    // 从末尾识别策略（URL-REGEX 的正则里可能含逗号，不能直接 componentsSeparatedByString）
    NSString *body = trimmed;
    FLEXingNetworkRuleAction action = FLEXingNetworkRuleActionBlock;
    BOOL policyFound = NO;
    NSRange lastComma = [trimmed rangeOfString:@"," options:NSBackwardsSearch];
    if (lastComma.location != NSNotFound) {
        NSString *tail = FLEXingNetTrim([trimmed substringFromIndex:lastComma.location + 1]);
        FLEXingNetworkRuleAction parsed;
        if (FLEXingNetPolicyKnown(tail, &parsed)) {
            action = parsed;
            policyFound = YES;
            body = FLEXingNetTrim([trimmed substringToIndex:lastComma.location]);
        }
    }

    NSRange firstComma = [body rangeOfString:@","];
    if (firstComma.location == NSNotFound) return out;
    NSString *typeToken = FLEXingNetTrim([body substringToIndex:firstComma.location]).uppercaseString;
    NSString *rest = FLEXingNetTrim([body substringFromIndex:firstComma.location + 1]);
    if (rest.length == 0) return out;

    FLEXingNetworkRuleType type;
    NSString *pattern = rest;
    NSString *hostsIP = nil;

    if ([typeToken isEqualToString:@"DOMAIN"]) {
        type = FLEXingNetworkRuleTypeDomain;
    } else if ([typeToken isEqualToString:@"DOMAIN-SUFFIX"] || [typeToken isEqualToString:@"HOST-SUFFIX"]) {
        type = FLEXingNetworkRuleTypeDomainSuffix;
    } else if ([typeToken isEqualToString:@"DOMAIN-KEYWORD"]) {
        type = FLEXingNetworkRuleTypeKeyword;
    } else if ([typeToken isEqualToString:@"IP-CIDR"] || [typeToken isEqualToString:@"IP-CIDR6"] ||
               [typeToken isEqualToString:@"IP6-CIDR"]) {
        type = FLEXingNetworkRuleTypeIPCIDR;
    } else if ([typeToken isEqualToString:@"URL-REGEX"]) {
        type = FLEXingNetworkRuleTypeURLRegex;
    } else if ([typeToken isEqualToString:@"HOST"] || [typeToken isEqualToString:@"HOSTS"]) {
        NSArray<NSString *> *hostParts = [rest componentsSeparatedByString:@","];
        NSString *first = FLEXingNetTrim(hostParts.firstObject);
        NSString *second = hostParts.count > 1 ? FLEXingNetTrim(hostParts[1]) : @"";
        if (second.length > 0 && FLEXingNetIsIPAddress(second)) {
            type = FLEXingNetworkRuleTypeHosts;
            pattern = first;
            hostsIP = second.lowercaseString;
            action = FLEXingNetIsNullRouteIP(second)
                ? FLEXingNetworkRuleActionBlock : FLEXingNetworkRuleActionAllow;
            policyFound = YES;
        } else {
            type = FLEXingNetworkRuleTypeDomain;
            pattern = first;
        }
    } else {
        return out;
    }

    if (type != FLEXingNetworkRuleTypeURLRegex && type != FLEXingNetworkRuleTypeIPCIDR) {
        // 非正则类型若 rest 里还有逗号（策略 / 选项），取第一段为 pattern
        NSArray<NSString *> *parts = [rest componentsSeparatedByString:@","];
        if (type != FLEXingNetworkRuleTypeHosts) pattern = FLEXingNetTrim(parts.firstObject);
        if (!policyFound && parts.count > 1) {
            FLEXingNetworkRuleAction parsed;
            NSString *candidate = FLEXingNetTrim(parts[1]);
            if (FLEXingNetPolicyKnown(candidate, &parsed)) {
                action = parsed;
                policyFound = YES;
            }
        }
        // 第三段可能是 no-resolve 等选项；忽略
    } else if (type == FLEXingNetworkRuleTypeURLRegex) {
        // URL-REGEX 的 rest 已经去掉尾部策略；去首尾空白即可
        pattern = rest;
    } else {
        // IP-CIDR：去掉 no-resolve 等选项
        NSArray<NSString *> *parts = [rest componentsSeparatedByString:@","];
        pattern = FLEXingNetTrim(parts.firstObject);
        if (!policyFound && parts.count > 1) {
            FLEXingNetworkRuleAction parsed;
            if (FLEXingNetPolicyKnown(FLEXingNetTrim(parts[1]), &parsed)) {
                action = parsed;
                policyFound = YES;
            }
        }
    }
    if (!policyFound) action = FLEXingNetworkRuleActionBlock;

    return FLEXingNetRulesFromSingle(type, action, pattern, hostsIP);
}

static BOOL FLEXingNetIsSingBoxRuleDictionary(NSDictionary *d) {
    if (d[@"domain"] || d[@"domain_suffix"] || d[@"domain_keyword"] || d[@"domain_regex"] || d[@"ip_cidr"]) return YES;
    if ([d[@"rules"] isKindOfClass:NSArray.class]) {
        if ([d[@"type"] isKindOfClass:NSString.class] && [d[@"type"] isEqualToString:@"logical"]) return YES;
        if (d[@"mode"] != nil) return YES;
    }
    return NO;
}

static void FLEXingNetAppendSingBoxRule(NSDictionary *d, NSMutableArray<FLEXingNetworkRule *> *out, NSUInteger depth) {
    if (depth > 4) return;
    if ([d[@"rules"] isKindOfClass:NSArray.class] &&
        (([d[@"type"] isKindOfClass:NSString.class] && [d[@"type"] isEqualToString:@"logical"]) || d[@"mode"] != nil)) {
        for (id sub in (NSArray *)d[@"rules"]) {
            if ([sub isKindOfClass:NSDictionary.class]) {
                FLEXingNetAppendSingBoxRule(sub, out, depth + 1);
            }
        }
    }
    FLEXingNetworkRuleAction action = FLEXingNetworkRuleActionBlock;
    NSString *actionStr = [d[@"action"] isKindOfClass:NSString.class] ? [d[@"action"] lowercaseString] : nil;
    NSString *outbound = [d[@"outbound"] isKindOfClass:NSString.class] ? [d[@"outbound"] lowercaseString] : nil;
    if (actionStr.length > 0) {
        if ([actionStr isEqualToString:@"reject"]) {
            action = FLEXingNetworkRuleActionBlock;
        } else if ([actionStr isEqualToString:@"allow"] || [actionStr isEqualToString:@"direct"]) {
            action = FLEXingNetworkRuleActionAllow;
        } else if ([actionStr isEqualToString:@"route"]) {
            if (outbound.length > 0 && ![outbound isEqualToString:@"direct"] &&
                ![outbound isEqualToString:@"allow"] && ![outbound isEqualToString:@"block"] &&
                ![outbound isEqualToString:@"reject"]) {
                return;
            }
            action = ([outbound isEqualToString:@"direct"] || [outbound isEqualToString:@"allow"])
                ? FLEXingNetworkRuleActionAllow : FLEXingNetworkRuleActionBlock;
        } else {
            // resolve / sniff / route-options 等不产生拦截规则
            return;
        }
    } else if (outbound.length > 0) {
        if ([outbound isEqualToString:@"direct"] || [outbound isEqualToString:@"allow"]) {
            action = FLEXingNetworkRuleActionAllow;
        } else if ([outbound isEqualToString:@"block"] || [outbound isEqualToString:@"reject"]) {
            action = FLEXingNetworkRuleActionBlock;
        } else {
            // 指向代理 / 出站标签的路由规则不是拦截规则
            return;
        }
    }

    void (^appendArray)(NSString *, FLEXingNetworkRuleType) = ^(NSString *key, FLEXingNetworkRuleType type) {
        id arr = d[key];
        if (![arr isKindOfClass:NSArray.class]) return;
        for (id v in (NSArray *)arr) {
            if (![v isKindOfClass:NSString.class]) continue;
            NSString *s = FLEXingNetTrim((NSString *)v);
            if (s.length == 0) continue;
            if (type == FLEXingNetworkRuleTypeDomainSuffix) {
                while ([s hasPrefix:@"+."] || [s hasPrefix:@"*."] || [s hasPrefix:@"-."]) {
                    s = [s substringFromIndex:2];
                }
                while ([s hasPrefix:@"."]) s = [s substringFromIndex:1];
            }
            [out addObjectsFromArray:FLEXingNetRulesFromSingle(type, action, s, nil)];
        }
    };
    appendArray(@"domain", FLEXingNetworkRuleTypeDomain);
    appendArray(@"domain_suffix", FLEXingNetworkRuleTypeDomainSuffix);
    appendArray(@"domain_keyword", FLEXingNetworkRuleTypeKeyword);
    appendArray(@"domain_regex", FLEXingNetworkRuleTypeURLRegex);
    appendArray(@"ip_cidr", FLEXingNetworkRuleTypeIPCIDR);
}

NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromJSONObject(id json) {
    NSMutableArray<FLEXingNetworkRule *> *rules = [NSMutableArray array];
    NSArray *rawRules = nil;
    if ([json isKindOfClass:NSArray.class]) {
        rawRules = json;
    } else if ([json isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = json;
        if ([dict[@"networkRules"] isKindOfClass:NSArray.class]) rawRules = dict[@"networkRules"];
        else if ([dict[@"localRules"] isKindOfClass:NSArray.class]) rawRules = dict[@"localRules"];
        else if ([dict[@"rules"] isKindOfClass:NSArray.class]) rawRules = dict[@"rules"];
        else if (dict[@"pattern"] != nil) rawRules = @[dict];
    }
    for (id item in rawRules ?: @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = item;
        // sing-box / SagerNet 规则集：{"rules":[{"domain":[...],"domain_suffix":[...],"ip_cidr":[...]}]}
        if (FLEXingNetIsSingBoxRuleDictionary(d)) {
            FLEXingNetAppendSingBoxRule(d, rules, 0);
            continue;
        }
        // 订阅对象里的 rules 不在这里展开（由 Store 解析）
        if (d[@"pattern"] == nil && d[@"type"] == nil) continue;
        FLEXingNetworkRule *rule = [FLEXingNetworkRule fromDictionary:d];
        if (rule && rule.pattern.length > 0) [rules addObject:rule];
    }
    return [rules copy];
}

NSArray<FLEXingNetworkRule *> *FLEXingNetworkRulesFromText(NSString *text, NSString **outError) {
    NSString *error = nil;
    NSMutableArray<FLEXingNetworkRule *> *result = [NSMutableArray array];
    if (![text isKindOfClass:NSString.class] || text.length == 0) {
        if (outError) *outError = @"内容为空";
        return @[];
    }
    NSString *trimmed = [text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed hasPrefix:@"\uFEFF"]) trimmed = [trimmed substringFromIndex:1];
    if (trimmed.length == 0) {
        if (outError) *outError = @"内容为空";
        return @[];
    }

    unichar first = [trimmed characterAtIndex:0];
    if (first == '{' || first == '[') {
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        NSError *jsonError = nil;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError] : nil;
        if (json) {
            [result addObjectsFromArray:FLEXingNetworkRulesFromJSONObject(json)];
            // JSON 里也可能同时带订阅源，把订阅内的规则也计入（用于导入预览）
            if ([json isKindOfClass:NSDictionary.class] &&
                [json[@"subscriptions"] isKindOfClass:NSArray.class]) {
                for (id sub in json[@"subscriptions"]) {
                    if (![sub isKindOfClass:NSDictionary.class]) continue;
                    NSArray *subRules = sub[@"rules"];
                    if ([subRules isKindOfClass:NSArray.class]) {
                        [result addObjectsFromArray:FLEXingNetworkRulesFromJSONObject(subRules)];
                    }
                }
            }
            if (result.count == 0 && outError) *outError = @"JSON 中没有可识别的网络规则";
            return [result copy];
        }
        // JSON 解析失败：继续按文本规则解析（可能只是以 [ 开头的无效行）
    }

    // 按格式自动识别：Loon / Surge / Shadowrocket 模块（[Rule] 段）、Surge DOMAIN-SET / RULE-SET、
    // Quantumult X、Clash YAML（payload:/rules:）、AdGuard、Dnsmasq / SmartDNS / mosDNS / geosite、
    // hosts（含 RouterOS AdList）等。模块里的 [URL Rewrite] / [Script] / [MITM] 等段直接跳过。
    NSString *section = nil;
    BOOL sawSection = NO;
    BOOL yamlList = NO;
    for (NSString *rawLine in [trimmed componentsSeparatedByCharactersInSet:
                               [NSCharacterSet newlineCharacterSet]]) {
        NSString *line = FLEXingNetTrim(rawLine);
        if (line.length == 0) continue;
        if ([line hasPrefix:@"#"] || [line hasPrefix:@"//"] || [line hasPrefix:@";"] ||
            [line hasPrefix:@"!"]) continue;
        // YAML 顶层键：payload: / rules: 之后是列表项；其他顶层键结束列表模式
        unichar firstRaw = [rawLine characterAtIndex:0];
        if (firstRaw != ' ' && firstRaw != '\t' && firstRaw != '-') {
            NSString *lowerLine = line.lowercaseString;
            if ([lowerLine isEqualToString:@"payload:"] || [lowerLine isEqualToString:@"rules:"]) {
                yamlList = YES;
                section = nil;
                continue;
            }
            if ([line hasSuffix:@":"]) {
                yamlList = NO;
                section = nil;
                continue;
            }
        }
        if ([line hasPrefix:@"["] && [line hasSuffix:@"]"] && line.length > 2) {
            NSString *name = FLEXingNetTrim([line substringWithRange:NSMakeRange(1, line.length - 2)]).lowercaseString;
            if (FLEXingNetIsKnownModuleSection(name)) {
                section = name;
                sawSection = YES;
                yamlList = NO;
                continue;
            }
        }
        if (sawSection) {
            if (![section isEqualToString:@"rule"] && ![section isEqualToString:@"rules"] &&
                ![section isEqualToString:@"filter"]) continue;
        }
        if (yamlList) {
            if ([line hasPrefix:@"-"]) {
                [result addObjectsFromArray:FLEXingNetRulesFromYAMLItem(line)];
            }
            continue;
        }
        [result addObjectsFromArray:FLEXingNetworkRulesFromQXLine(line)];
    }
    if (result.count == 0) {
        error = @"没有识别到有效规则（支持 Loon / Surge / Shadowrocket 模块与规则集、Quantumult X、Clash YAML、AdGuard、hosts、Dnsmasq / SmartDNS / mosDNS / geosite 与 sing-box JSON）";
        if (outError) *outError = error;
    }
    return [result copy];
}

#pragma mark - WKContentRuleList JSON

static NSString *FLEXingNetRegexEscape(NSString *s) {
    if (s.length == 0) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length + 8];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '.' || c == '\\' || c == '+' || c == '*' || c == '?' || c == '^' ||
            c == '$' || c == '(' || c == ')' || c == '[' || c == ']' || c == '{' ||
            c == '}' || c == '|' || c == '/') {
            [out appendString:@"\\"];
        }
        [out appendFormat:@"%C", c];
    }
    return out;
}

/// WebKit 的 url-filter 由 URLFilterParser 解析成确定自动机，只接受 ASCII 的受限正则子集：
/// 不支持 `|` 分支、`\d \w \s` 等内置字符类、`\b`、反向引用、环视 / 内联修饰符 `(?i)`、
/// `{n,m}` 量词与非 ASCII 字符；`^` 只能出现在最开头、`$` 只能出现在最末尾；且不能匹配空串
/// （MatchesEverything，如 `.*` / `a*` / `(foo)?`）。只要有一条 url-filter 不被接受，整份
/// 规则列表编译就会失败（WKErrorDomain 6 / WKErrorContentRuleListStoreCompileFailed），
/// WebView 层全部失效。这里按同一套语法做保守校验：只放行确定能被 WebKit 接受的 URL 正则，
/// 其余规则仍由 DNS / NSURLProtocol 层兜底，不再拖垮整个 WebView 规则列表。
static BOOL FLEXingNetURLFilterSupportedByWebKit(NSString *pattern) {
    if (pattern.length == 0) return NO;
    if (![pattern canBeConvertedToEncoding:NSASCIIStringEncoding]) return NO;
    NSUInteger len = pattern.length;
    NSUInteger i = 0;
    NSUInteger groupDepth = 0;
    BOOL canQuantify = NO;
    while (i < len) {
        unichar c = [pattern characterAtIndex:i];
        if (c == '\\') {
            if (i + 1 >= len) return NO;
            unichar n = [pattern characterAtIndex:i + 1];
            // 只允许对标点 / 空白的恒等转义（\. \/ \- \[ 等）；字母、数字转义
            // （\d \w \s \b \p \x \u \k \1 等）WebKit 一律不支持
            BOOL alnum = (n >= 'a' && n <= 'z') || (n >= 'A' && n <= 'Z') || (n >= '0' && n <= '9');
            if (alnum || n == '_') return NO;
            i += 2;
            canQuantify = YES;
            continue;
        }
        if (c == '|') return NO; // 分支（Disjunction）不支持
        if (c == '^') { // 只能作为整个 filter 的第一个字符
            if (i != 0) return NO;
            i++;
            canQuantify = NO;
            continue;
        }
        if (c == '$') { // 只能是整个 filter 的最后一个字符
            if (i != len - 1) return NO;
            i++;
            canQuantify = NO;
            continue;
        }
        if (c == '[') {
            i++;
            if (i < len && [pattern characterAtIndex:i] == '^') i++;
            if (i < len && [pattern characterAtIndex:i] == ']') return NO; // 首字符 ] 保守拒绝
            BOOL closed = NO;
            while (i < len) {
                unichar cc = [pattern characterAtIndex:i];
                if (cc == ']') { i++; closed = YES; break; }
                if (cc == '[') return NO; // 嵌套类 / POSIX 类（[:alpha:]）不支持
                if (cc == '\\') {
                    if (i + 1 >= len) return NO;
                    unichar n = [pattern characterAtIndex:i + 1];
                    BOOL alnum = (n >= 'a' && n <= 'z') || (n >= 'A' && n <= 'Z') || (n >= '0' && n <= '9');
                    if (alnum || n == '_') return NO; // [\d] [\w] [\s] 等内置类在字符类里同样不支持
                    i += 2;
                    continue;
                }
                i++;
            }
            if (!closed) return NO;
            canQuantify = YES;
            continue;
        }
        if (c == '(') {
            if (i + 1 < len && [pattern characterAtIndex:i + 1] == '?') {
                // 只放行非捕获组 (?:...)；环视 (?= (?! (?<= (?<!、内联修饰符 (?i)、命名组 (?<name> 一律拒绝
                if (i + 2 < len && [pattern characterAtIndex:i + 2] == ':') {
                    i += 3;
                } else {
                    return NO;
                }
            } else {
                i++;
            }
            groupDepth++;
            canQuantify = NO;
            continue;
        }
        if (c == ')') {
            if (groupDepth == 0) return NO;
            groupDepth--;
            i++;
            canQuantify = YES;
            continue;
        }
        if (c == '?' || c == '*' || c == '+') {
            if (!canQuantify) return NO;
            i++;
            canQuantify = NO; // 连续量词（惰性 *? / +? / ??）保守拒绝
            continue;
        }
        if (c == '{' || c == '}' || c == ']') return NO; // {n} / {n,m} 等任意次数重复不支持；游离 ] 保守拒绝
        if (c < 0x20 || c == 0x7f) return NO;
        // 普通 ASCII 字面量与 `.`
        i++;
        canQuantify = YES;
    }
    if (groupDepth != 0) return NO;
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive error:&error];
    if (!regex) return NO;
    // 能匹配空串的 filter 在 WebKit 里会被判为 MatchesEverything 而编译失败
    if ([regex firstMatchInString:@"" options:0 range:NSMakeRange(0, 0)] != nil) return NO;
    return YES;
}

/// 关键词的 url-filter：WebKit 只接受 ASCII，非 ASCII 字符按 URL 里的 UTF-8 百分号编码形式
/// 写入（中文关键词在 URL 中本就是 %XX 形式，配合大小写不敏感可匹配大小写十六进制）；
/// ASCII 部分与 FLEXingNetRegexEscape 一样转义正则元字符。
static NSString *FLEXingNetKeywordURLFilter(NSString *pattern) {
    if (pattern.length == 0) return nil;
    NSData *utf8 = [pattern dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8) return nil;
    const unsigned char *bytes = utf8.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:utf8.length * 3];
    for (NSUInteger i = 0; i < utf8.length; i++) {
        unsigned char b = bytes[i];
        if (b >= 0x80) {
            [out appendFormat:@"%%%02X", b];
            continue;
        }
        unichar c = (unichar)b;
        if (c == '.' || c == '\\' || c == '+' || c == '*' || c == '?' || c == '^' ||
            c == '$' || c == '(' || c == ')' || c == '[' || c == ']' || c == '{' ||
            c == '}' || c == '|' || c == '/') {
            [out appendString:@"\\"];
        }
        [out appendFormat:@"%C", c];
    }
    return out.copy;
}

NSString * _Nullable FLEXingNetworkContentBlockerJSON(NSArray<FLEXingNetworkRule *> *rules) {
    NSArray<FLEXingNetworkRule *> *sorted = [rules sortedArrayUsingComparator:^NSComparisonResult(FLEXingNetworkRule *a, FLEXingNetworkRule *b) {
        if (a.priority != b.priority) return a.priority > b.priority ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSMutableArray<NSDictionary *> *blockEntries = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *allowEntries = [NSMutableArray array];
    const NSUInteger maxBlock = 2000, maxAllow = 500;

    for (FLEXingNetworkRule *rule in sorted) {
        if (!rule.enabled) continue;
        if ([rule validationError] != nil) continue;
        BOOL isBlock = rule.action == FLEXingNetworkRuleActionBlock;
        NSMutableArray<NSDictionary *> *target = isBlock ? blockEntries : allowEntries;
        if (target.count >= (isBlock ? maxBlock : maxAllow)) continue;

        NSString *filter = nil;
        NSString *pattern = [rule normalizedPattern];
        switch (rule.type) {
            case FLEXingNetworkRuleTypeDomain:
            case FLEXingNetworkRuleTypeHosts: {
                if (pattern.length == 0) continue;
                // 非 ASCII 域名（IDN）无法写入 url-filter（WebKit 只接受 ASCII），交给其它层兜底
                if (![pattern canBeConvertedToEncoding:NSASCIIStringEncoding]) continue;
                // 精确主机：协议 + 主机 + 可选端口/路径/查询/片段直到 URL 结尾。
                // 不能写成 ([:/?#]|$) —— WebKit 的 url-filter 不支持 `|` 分支，
                // 会直接导致整份规则列表编译失败（WKErrorDomain 6）。
                filter = [NSString stringWithFormat:@"^https?://%@([:/?#].*)?$",
                                                    FLEXingNetRegexEscape(pattern)];
                break;
            }
            case FLEXingNetworkRuleTypeDomainSuffix: {
                if (pattern.length == 0) continue;
                if (![pattern canBeConvertedToEncoding:NSASCIIStringEncoding]) continue;
                // 基域名自身及任意子域名（子域名前缀不含 / ? # : 避免跨到路径 / 查询里误匹配）
                filter = [NSString stringWithFormat:@"^https?://([^/?#:]*\\.)?%@([:/?#].*)?$",
                                                    FLEXingNetRegexEscape(pattern)];
                break;
            }
            case FLEXingNetworkRuleTypeKeyword: {
                if (pattern.length == 0) continue;
                filter = FLEXingNetKeywordURLFilter(pattern);
                if (filter.length == 0) continue;
                break;
            }
            case FLEXingNetworkRuleTypeURLRegex: {
                if (pattern.length == 0) continue;
                // 用户写的 ICU 正则可能含 WebKit 不支持的语法（|、\d、\b、环视、{n,m}、
                // 非 ASCII 等），整条跳过而不是让整个 WebView 规则列表编译失败
                if (!FLEXingNetURLFilterSupportedByWebKit(pattern)) continue;
                filter = pattern;
                break;
            }
            case FLEXingNetworkRuleTypeIPCIDR:
                continue;
        }
        if (filter.length == 0) continue;
        NSDictionary *entry = @{
            @"trigger": @{
                @"url-filter": filter,
                @"url-filter-is-case-sensitive": @NO,
            },
            @"action": @{
                @"type": isBlock ? @"block" : @"ignore-previous-rules",
            },
        };
        [target addObject:entry];
    }
    NSMutableArray *all = [NSMutableArray arrayWithArray:blockEntries];
    // 允许规则放在拦截规则之后：ignore-previous-rules 覆盖前面命中的拦截规则
    NSUInteger reserve = MIN(allowEntries.count, (NSUInteger)500);
    for (NSUInteger i = 0; i < reserve; i++) [all addObject:allowEntries[i]];
    if (all.count == 0) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:all options:0 error:nil];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
