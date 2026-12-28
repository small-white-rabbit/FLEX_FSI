//
//  FLEXingAdIntelligenceEngine.m
//  FlexPatch — 扩展包驱动的广告关键元素 / 关键方法多证据推理引擎
//

#import "FLEXingAdIntelligenceEngine.h"
#import "FLEXingAdLoadSpecs.h"
#import "../Shared/FLEXingPackManager.h"
#import "FLEXingRuleModel.h"
#import "FLEXingUnitEngine.h"
#import "FLEXingRuleAudit.h"
#import "FLEXingLaunchAdTerminator.h"

#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <ctype.h>
#import <string.h>

#pragma mark - 基础字符串与类型编码工具（纯 C / Foundation，不向宿主类发消息）

/// camelCase 分词（lowercase 集合）。同时处理连续大写前缀：BDASplashAd -> {bda, splash, ad}。
static NSSet<NSString *> *FLEXingInferTokens(NSString *text) {
    if (![text isKindOfClass:NSString.class] || text.length == 0) return [NSSet set];
    NSMutableSet<NSString *> *tokens = [NSMutableSet setWithCapacity:8];
    NSUInteger n = text.length;
    NSMutableString *cur = [NSMutableString stringWithCapacity:12];
    unichar prev = 0;
    for (NSUInteger i = 0; i < n; i++) {
        unichar ch = [text characterAtIndex:i];
        BOOL isAlphaNum = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch >= 0x80;
        if (!isAlphaNum) {
            if (cur.length > 0) {
                [tokens addObject:cur.lowercaseString];
                [cur setString:@""];
            }
            prev = ch;
            continue;
        }
        BOOL curUpper = (ch >= 'A' && ch <= 'Z');
        BOOL prevLowerOrDigit = (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9');
        BOOL prevUpper = (prev >= 'A' && prev <= 'Z');
        BOOL nextLower = (i + 1 < n) && ([text characterAtIndex:i + 1] >= 'a' && [text characterAtIndex:i + 1] <= 'z');
        if (cur.length > 0 && ((curUpper && prevLowerOrDigit) || (curUpper && prevUpper && nextLower))) {
            [tokens addObject:cur.lowercaseString];
            [cur setString:@""];
        }
        [cur appendFormat:@"%C", ch];
        prev = ch;
    }
    if (cur.length > 0) [tokens addObject:cur.lowercaseString];
    return tokens;
}

static BOOL FLEXingInferTokensContainAdCore(NSSet<NSString *> *tokens) {
    static NSSet<NSString *> *adTokens = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        adTokens = [NSSet setWithArray:@[
            @"ad", @"ads", @"advert", @"adview", @"admodel", @"adinfo", @"addata", @"admanager",
            @"splash", @"splashad", @"interstitial", @"bannerad", @"nativead", @"guanggao", @"kaiping"
        ]];
    });
    for (NSString *t in tokens) {
        if ([adTokens containsObject:t]) return YES;
    }
    return NO;
}

static BOOL FLEXingInferStringContainsAny(NSString *lower, NSArray<NSString *> *needles) {
    if (lower.length == 0) return NO;
    for (NSString *n in needles) {
        if ([lower containsString:n]) return YES;
    }
    return NO;
}

static BOOL FLEXingInferIsScalarTypeChar(char c) {
    switch (c) {
        case 'B': case 'c': case 'q': case 'i': case 'I': case 'Q':
        case 'l': case 'L': case 's': case 'S': case 'f': case 'd': case 'C':
            return YES;
        default:
            return NO;
    }
}

static BOOL FLEXingInferIsIntTypeChar(char c) {
    switch (c) {
        case 'q': case 'i': case 'I': case 'Q': case 'l': case 'L': case 's': case 'S': case 'C':
            return YES;
        default:
            return NO;
    }
}

static const char *FLEXingInferSkipQualifiers(const char *p) {
    while (*p) {
        char c = *p;
        if (c == 'r' || c == 'n' || c == 'N' || c == 'o' || c == 'O' || c == 'R' || c == 'V') { p++; continue; }
        if (c >= '0' && c <= '9') { p++; continue; }
        break;
    }
    return p;
}

static const char *FLEXingInferSkipOneType(const char *raw) {
    const char *p = FLEXingInferSkipQualifiers(raw);
    if (*p == '\0') return p;
    if (*p == '^') return FLEXingInferSkipOneType(p + 1);
    if (*p == '@') {
        p++;
        if (*p == '?') return p + 1;
        if (*p == '"') {
            p++;
            while (*p && *p != '"') p++;
            return *p == '"' ? p + 1 : p;
        }
        return p;
    }
    if (*p == '{' || *p == '(' || *p == '[') {
        char open = *p;
        char close = (open == '{') ? '}' : ((open == '(') ? ')' : ']');
        p++;
        int depth = 1;
        while (*p && depth > 0) {
            if (*p == '"') {
                p++;
                while (*p && *p != '"') p++;
                if (*p) p++;
                continue;
            }
            if (*p == close) depth--;
            else if (*p == open) depth++;
            p++;
        }
        return p;
    }
    if (*p == 'b') { // 位域 b32
        p++;
        while (isdigit((unsigned char)*p)) p++;
        return p;
    }
    return p + 1;
}

/// 解析方法编码：返回是否适合自动规则（非变参、非结构体/联合体返回），输出返回字符与参数类型字符串数组。
static BOOL FLEXingInferParseEncoding(NSString *enc, char *outRet, NSMutableArray<NSString *> **outArgs) {
    if (enc.length == 0) return NO;
    const char *cstr = enc.UTF8String;
    if (!cstr || strstr(cstr, "...") != NULL) return NO;
    const char *p = FLEXingInferSkipQualifiers(cstr);
    char ret = *p;
    *outRet = ret;
    if (ret == '{' || ret == '(' || ret == '[' || ret == 'b' || ret == '\0') return NO;
    p = FLEXingInferSkipOneType(cstr);
    // 跳过 self(@) 与 _cmd(:)
    for (int skip = 0; skip < 2; skip++) {
        p = FLEXingInferSkipOneType(p);
        while (isdigit((unsigned char)*p)) p++;
    }
    NSMutableArray<NSString *> *args = [NSMutableArray array];
    while (*p != '\0' && args.count < 16) {
        const char *start = p;
        const char *end = FLEXingInferSkipOneType(p);
        if (end <= start) break;
        NSString *t = [[NSString alloc] initWithBytes:start length:(NSUInteger)(end - start) encoding:NSUTF8StringEncoding];
        if (t.length > 0) [args addObject:t];
        p = end;
        while (isdigit((unsigned char)*p)) p++;
        if (args.count >= 12) break;
    }
    if (outArgs) *outArgs = args;
    return YES;
}

static char FLEXingInferArgChar(NSString *argType) {
    const char *p = FLEXingInferSkipQualifiers(argType.UTF8String ?: "");
    return *p;
}

/// 返回类型是否为 block（@?）。返回 block 的 getter（successCompletionBlock / callbackAdShowBlock /
/// willGetAdBlock 等）绝不能生成任何动作：ReturnValue 返回 nil/[] 后调用方调用 block() 会直接崩溃
/// （15:18 七猫分析包实测）。与 FLEXingTypeEncoding 的门禁同源，精确线索同样不例外。
static BOOL FLEXingInferReturnIsBlock(NSString *enc) {
    const char *p = FLEXingInferSkipQualifiers(enc.UTF8String ?: "");
    return p[0] == '@' && p[1] == '?';
}

static NSString *FLEXingInferObjectClassNameFromType(NSString *argType) {
    const char *p = FLEXingInferSkipQualifiers(argType.UTF8String ?: "");
    if (p[0] != '@' || p[1] != '"') return nil;
    NSString *s = [NSString stringWithUTF8String:p + 2];
    if (!s) return nil;
    NSRange endQuote = [s rangeOfString:@"\""];
    if (endQuote.location == NSNotFound || endQuote.location == 0) return nil;
    NSString *clsName = [s substringToIndex:endQuote.location];
    NSRange proto = [clsName rangeOfString:@"<"];
    if (proto.location != NSNotFound) clsName = [clsName substringToIndex:proto.location];
    return clsName.length >= 2 ? clsName : nil;
}

static BOOL FLEXingInferClassIsSubclassOf(Class cls, Class base) {
    if (!cls || !base) return NO;
    Class cursor = cls;
    NSInteger guard = 0;
    while (cursor && guard++ < 64) {
        if (cursor == base) return YES;
        cursor = class_getSuperclass(cursor);
    }
    return NO;
}

static BOOL FLEXingInferIsSystemClass(Class cls, NSString *clsName) {
    if (!cls || clsName.length == 0) return YES;
    const char *img = class_getImageName(cls);
    if (img) {
        if (strstr(img, "/System/Library/") || strstr(img, "/usr/lib/") || strstr(img, "/Developer/Library/")) return YES;
        if (strstr(img, "FLEX.framework") || strstr(img, "FLEXing")) return YES;
    }
    if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"_UI"] || [clsName hasPrefix:@"NS"] ||
        [clsName hasPrefix:@"WK"] || [clsName hasPrefix:@"CA"] || [clsName hasPrefix:@"_CA"]) return YES;
    return NO;
}

static BOOL FLEXingInferClassNameLooksFLEX(NSString *name) {
    return [name hasPrefix:@"FLEX"] || [name hasPrefix:@"FHS"] || [name hasPrefix:@"FlexPatch"];
}

#pragma mark - 硬排除（VIP / 支付 / 账号 / 埋点 / 生命周期 / 布局结构 / 危险配置）

static BOOL FLEXingInferHardBlocked(NSString *sel, NSSet<NSString *> *tokens, NSString *clsName) {
    if (sel.length < 3) return YES;
    NSString *lower = sel.lowercaseString;

    // 生命周期 / 视图结构 / 几何 / 布局：绝不能 Hook
    static NSArray<NSString *> *badPrefixes = nil;
    static dispatch_once_t onceP;
    dispatch_once(&onceP, ^{
        badPrefixes = @[
            @"init", @"dealloc", @"setframe", @"setbounds", @"setcenter", @"sethidden", @"setalpha",
            @"settransform", @"setuserinteractionenabled", @"setcontentmode", @"setopaque",
            @"addsubview", @"insertsubview", @"removefromsuperview", @"bringSubviewToFront", @"sendSubviewToBack",
            @"layout", @"drawrect", @"setneeds", @"sizetofit", @"awake", @"encode", @"initwith",
            @"viewdid", @"viewwill", @"willmoveto", @"didmoveto", @"willtransition",
            @"setdelegate", @"setdatasource", @"constraintsvisualformat", @"addconstraint", @"removeconstraint",
            @"observevalue", @"willchangevalue", @"didchangevalue",
            @"methodsignature", @"forwardinvocation", @"resolvesinstance", @"resolveinstance",
            @"setvalueforkey", @"setcustom", @"register", @"unregister", @"addobserver", @"removeobserver",
            @"notificationcenter", @"defaultcenter", @"postnotification",
            // v2.1：生命周期 / 通知 / 旋转 / 状态栏 / WebView / 前后台切换（仅前缀挡不住全部，见下方子串与 token）
            @"application", @"addnotification", @"removenotification", @"shouldautorotate", @"supportedinterface",
            @"sendwin", @"sendloss", @"enterbackground", @"enterforeground", @"becomeactive", @"resignactive",
            @"webview", @"setwebview", @"statusbar", @"memorywarning", @"prefersstatusbar",
            @"viewwilltransition", @"viewwilllayout", @"viewdidlayout"
        ];
        // 前缀统一用小写比较
    });
    for (NSString *b in badPrefixes) {
        if ([lower hasPrefix:b.lowercaseString]) return YES;
    }

    // v2.1 追加：前缀 + 子串 + token 三重拦截（与 inference_mirror.hard_blocked 逐条对齐）
    static NSArray<NSString *> *badContains = nil;
    static NSSet<NSString *> *ctxBlockedTokens = nil;
    static dispatch_once_t onceCtx;
    dispatch_once(&onceCtx, ^{
        badContains = @[
            @"webview", @"notification", @"autorotate", @"interfaceorientation", @"statusbar",
            @"memorywarning", @"terminate", @"enterbackground", @"enterforeground",
            @"becomeactive", @"resignactive", @"keyboard"
        ];
        ctxBlockedTokens = [NSSet setWithArray:@[
            @"notification", @"notifications", @"observer", @"observers", @"terminate",
            @"background", @"foreground", @"becomeactive", @"resignactive",
            @"autorotate", @"orientation", @"orientations", @"statusbar", @"memorywarning",
            @"webview", @"keyboard", @"application"
        ]];
    });
    for (NSString *needle in badContains) {
        if ([lower containsString:needle]) return YES;
    }
    for (NSString *t in tokens) {
        if ([ctxBlockedTokens containsObject:t]) return YES;
    }

    static NSSet<NSString *> *badExact = nil;
    static dispatch_once_t onceE;
    dispatch_once(&onceE, ^{
        badExact = [NSSet setWithArray:@[
            @"hash", @"self", @"class", @"superclass", @"description", @"debugdescription", @"isEqual".lowercaseString,
            @"isKindOfClass".lowercaseString, @"isMemberOfClass".lowercaseString, @"respondsToSelector".lowercaseString,
            @"conformsToProtocol".lowercaseString, @"retain", @"release", @"autorelease", @"retaincount",
            @"lock", @"unlock", @"trylock", @"valueForKey".lowercaseString, @"intrinsiccontentsize",
            @"systemLayoutSizeFittingSize".lowercaseString
        ]];
    });
    if ([badExact containsObject:lower]) return YES;

    // 会员 / VIP / 支付 / 内购 / 订单（严格遵守不碰付费权益边界）
    static NSSet<NSString *> *vipPayTokens = nil;
    static NSSet<NSString *> *riskTokens = nil;
    static NSSet<NSString *> *analyticsTokens = nil;
    static dispatch_once_t onceT;
    dispatch_once(&onceT, ^{
        vipPayTokens = [NSSet setWithArray:@[
            @"vip", @"svip", @"premium", @"member", @"membership", @"subscribe", @"subscription",
            @"purchase", @"iap", @"pay", @"payment", @"receipt", @"trial", @"order", @"recharge",
            @"billing", @"storekit", @"productid", @"sku", @"paid", @"paywall"
        ]];
        riskTokens = [NSSet setWithArray:@[
            @"password", @"passwd", @"credential", @"captcha", @"login", @"logout", @"signin",
            @"token", @"auth", @"account", @"risk", @"securitycheck", @"mute", @"muted"
        ]];
        analyticsTokens = [NSSet setWithArray:@[
            @"track", @"tracking", @"log", @"logger", @"report", @"analytics", @"metric", @"metrics",
            @"telemetry", @"monitor", @"monitoring", @"impression", @"exposure"
        ]];
    });
    for (NSString *t in tokens) {
        if ([vipPayTokens containsObject:t] || [riskTokens containsObject:t] || [analyticsTokens containsObject:t]) return YES;
    }
    if ([lower containsString:@"vip"] || [lower containsString:@"subscription"] || [lower containsString:@"inapppurchase"] ||
        [lower containsString:@"paywall"]) return YES;

    (void)clsName;
    return NO;
}

#pragma mark - 内部预编译模型

@interface FLEXingInferenceModel : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) NSDictionary *priorBySelector;       // sel -> row dict
@property (nonatomic, strong) NSArray<NSDictionary *> *patterns;    // 已按 score 降序
@property (nonatomic, strong) NSDictionary *hintMethodsByClass;     // cls -> @[methodDict]
@property (nonatomic, strong) NSDictionary *hintClassTypes;         // cls -> @int
@property (nonatomic, strong) NSDictionary *summaryDict;
/// 类方法指纹与候选缓存（只缓存已加载类，包变化时整个 model 被替换）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *elementAssessCache;
@property (nonatomic, strong) NSLock *cacheLock;
/// 过滤后的 selector 先验（只含安全非 VIP selector，惰性构建）。
@property (nonatomic, strong) NSDictionary *safePriorBySelector;
@property (nonatomic, strong) NSArray<NSString *> *safeHintClassesSortedByWeight;
/// v2.1：类结构证据缓存（clsName -> @{level, ref}）与规则检查反馈缓存（TTL 30s）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *structuralCache;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *> *auditFeedback;
@property (nonatomic, assign) NSTimeInterval auditFeedbackAt;
@end

@implementation FLEXingInferenceModel
@end

static NSMutableDictionary<NSString *, FLEXingInferenceModel *> *gInferModels = nil;
static NSLock *gInferModelsLock = nil;

static void FLEXingInferEnsureGlobals(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gInferModels = [NSMutableDictionary dictionary];
        gInferModelsLock = [NSLock new];
        [[NSNotificationCenter defaultCenter] addObserverForName:FLEXingPackManagerDidChangeNotification
                                                          object:nil queue:nil
                                                      usingBlock:^(__unused NSNotification *n) {
            [gInferModelsLock lock];
            [gInferModels removeAllObjects];
            [gInferModelsLock unlock];
        }];
    });
}

#pragma mark - 动作 / 值的安全推导与规则预检

typedef struct {
    FLEXingRuleAction action;
    FLEXingRuleValueType valueType;
    NSString *value;          // nil 表示无 value
    NSInteger argumentIndex;  // SetArgument 用
    BOOL ok;
} FLEXingInferPlan;

static NSString *FLEXingInferBoolLiteralForSelector(NSString *sel) {
    NSString *lower = sel.lowercaseString;
    if (FLEXingInferStringContainsAny(lower, @[@"hide", @"hidden", @"block", @"disable", @"close", @"skip", @"forbid", @"disable", @"notallow"])) {
        return @"YES";
    }
    return @"NO";
}

/// 按通用安全策略推导动作：strategy 来自 methodPatterns。
static FLEXingInferPlan FLEXingInferPlanForStrategy(NSString *strategy,
                                                    NSString *sel,
                                                    char ret,
                                                    NSArray<NSString *> *args,
                                                    BOOL isInsertionEligible,
                                                    BOOL isFilterEligible,
                                                    BOOL preferFilterOverEmptyArray) {
    FLEXingInferPlan p;
    memset(&p, 0, sizeof(p));
    p.argumentIndex = 1;
    p.value = nil;

    NSString *lower = sel.lowercaseString;
    NSUInteger argCount = args.count;
    char arg1 = argCount >= 1 ? FLEXingInferArgChar(args[0]) : '\0';

    // FilterAdItems 的严格签名准入：ret=='@'、0~1 个参数且参数为对象
    if ([strategy isEqualToString:@"filterAdItems"]) {
        if (!isFilterEligible) return p;
        p.ok = YES; p.action = FLEXingRuleActionFilterAdItems; p.valueType = FLEXingRuleValueTypeVoid; return p;
    }
    if ([strategy isEqualToString:@"skipAdInsertion"]) {
        if (!isInsertionEligible) return p;
        p.ok = YES; p.action = FLEXingRuleActionSkipAdInsertion; p.valueType = FLEXingRuleValueTypeVoid; return p;
    }
    if ([strategy isEqualToString:@"emptyArrayOrFilter"]) {
        if (ret != '@') return p;
        if (preferFilterOverEmptyArray && isFilterEligible) {
            p.ok = YES; p.action = FLEXingRuleActionFilterAdItems; p.valueType = FLEXingRuleValueTypeVoid; return p;
        }
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeJSON; p.value = @"[]";
        return p;
    }
    if ([strategy isEqualToString:@"returnBoolNo"]) {
        if (ret != 'B' && ret != 'c') return p;
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeBoolean; p.value = @"NO";
        return p;
    }
    if ([strategy isEqualToString:@"returnZero"]) {
        if (!FLEXingInferIsScalarTypeChar(ret)) return p;
        p.ok = YES; p.action = FLEXingRuleActionReturnValue;
        if (ret == 'B' || ret == 'c') { p.valueType = FLEXingRuleValueTypeBoolean; p.value = @"NO"; }
        else if (ret == 'f' || ret == 'd') { p.valueType = FLEXingRuleValueTypeFloating; p.value = @"0"; }
        else { p.valueType = FLEXingRuleValueTypeInteger; p.value = @"0"; }
        return p;
    }
    if ([strategy isEqualToString:@"returnNilObject"]) {
        if (ret != '@') return p;
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeObject; p.value = @"nil";
        return p;
    }
    if ([strategy isEqualToString:@"returnEmptyDict"]) {
        if (ret != '@') return p;
        // 空字典而非 nil：调用方随后做 objectForKey: / count 时与真实空字典行为一致
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeJSON; p.value = @"{}";
        return p;
    }
    if ([strategy isEqualToString:@"setBoolArgSafe"]) {
        if (ret != 'v' || argCount != 1 || (arg1 != 'B' && arg1 != 'c')) return p;
        p.ok = YES; p.action = FLEXingRuleActionSetArgument; p.valueType = FLEXingRuleValueTypeBoolean;
        p.value = FLEXingInferBoolLiteralForSelector(sel);
        return p;
    }
    if ([strategy isEqualToString:@"setNumericArgSafe"]) {
        if (ret != 'v' || argCount != 1 || !FLEXingInferIsScalarTypeChar(arg1) || arg1 == 'B' || arg1 == 'c') return p;
        p.ok = YES; p.action = FLEXingRuleActionSetArgument;
        if (arg1 == 'f' || arg1 == 'd') { p.valueType = FLEXingRuleValueTypeFloating; p.value = @"0"; }
        else { p.valueType = FLEXingRuleValueTypeInteger; p.value = @"0"; }
        return p;
    }
    if ([strategy isEqualToString:@"skipVoid"]) {
        if (ret != 'v') return p;
        p.ok = YES; p.action = FLEXingRuleActionSkip; p.valueType = FLEXingRuleValueTypeVoid;
        return p;
    }
    if ([strategy isEqualToString:@"skipOrBoolNo"]) {
        if (ret == 'v') { p.ok = YES; p.action = FLEXingRuleActionSkip; p.valueType = FLEXingRuleValueTypeVoid; return p; }
        if (ret == 'B' || ret == 'c') {
            p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeBoolean;
            p.value = FLEXingInferBoolLiteralForSelector(lower);
            // 展示/加载语义的方法返回 YES/NO 时通常 YES=允许，统一 NO（禁用/允许类已由 returnBoolNo 覆盖）
            p.value = @"NO";
            return p;
        }
        return p;
    }

    // 默认 safeByReturn：按真实返回类型显式给出安全结果（绝不给非 void 方法裸 Skip）
    if (ret == 'v') {
        p.ok = YES; p.action = FLEXingRuleActionSkip; p.valueType = FLEXingRuleValueTypeVoid; return p;
    }
    if (ret == '@') {
        if (isFilterEligible && preferFilterOverEmptyArray) {
            p.ok = YES; p.action = FLEXingRuleActionFilterAdItems; p.valueType = FLEXingRuleValueTypeVoid; return p;
        }
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeObject; p.value = @"nil"; return p;
    }
    if (ret == 'B' || ret == 'c') {
        p.ok = YES; p.action = FLEXingRuleActionReturnValue; p.valueType = FLEXingRuleValueTypeBoolean;
        p.value = FLEXingInferBoolLiteralForSelector(sel);
        // 广告开关/展示/有效类 getter 默认 NO；明确 hide/disable 类才 YES（上面已处理）
        if (!FLEXingInferStringContainsAny(lower, @[@"hidden", @"hide", @"disabled", @"shouldhide"])) p.value = @"NO";
        return p;
    }
    if (FLEXingInferIsScalarTypeChar(ret)) {
        p.ok = YES; p.action = FLEXingRuleActionReturnValue;
        if (ret == 'f' || ret == 'd') { p.valueType = FLEXingRuleValueTypeFloating; p.value = @"0"; }
        else { p.valueType = FLEXingRuleValueTypeInteger; p.value = @"0"; }
        return p;
    }
    return p;
}

/// 线索（bundleHints）给出的动作在当前运行时真实签名上做兼容性适配；不匹配则退回 safeByReturn。
static FLEXingInferPlan FLEXingInferAdaptHintPlan(NSInteger action, NSInteger valueType, NSString *rawValue,
                                                  NSString *sel, char ret, NSArray<NSString *> *args,
                                                  BOOL isInsertionEligible, BOOL isFilterEligible) {
    FLEXingInferPlan fallback = FLEXingInferPlanForStrategy(@"safeByReturn", sel, ret, args,
                                                           isInsertionEligible, isFilterEligible, NO);
    if (!FLEXingInferIsScalarTypeChar(ret) && ret != 'v' && ret != '@') return fallback;

    if (action == FLEXingRuleActionFilterAdItems) {
        if (isFilterEligible) {
            FLEXingInferPlan p = {FLEXingRuleActionFilterAdItems, FLEXingRuleValueTypeVoid, nil, 0, YES};
            return p;
        }
        // 原来是过滤数组的线索，但当前返回不是数组可过滤签名：若 ret=='@' 则退回 nil / 空数组
        return fallback;
    }
    if (action == FLEXingRuleActionSkipAdInsertion) {
        if (isInsertionEligible) {
            FLEXingInferPlan p = {FLEXingRuleActionSkipAdInsertion, FLEXingRuleValueTypeVoid, nil, 0, YES};
            return p;
        }
        return fallback;
    }
    if (action == FLEXingRuleActionSkip) {
        // 仅对 void 方法沿用 Skip；非 void 用显式返回值更安全
        if (ret == 'v') {
            FLEXingInferPlan p = {FLEXingRuleActionSkip, FLEXingRuleValueTypeVoid, nil, 0, YES};
            return p;
        }
        return fallback;
    }
    if (action == FLEXingRuleActionSetArgument) {
        if (ret != 'v' || args.count == 0) return fallback;
        char a1 = FLEXingInferArgChar(args[0]);
        if (valueType == FLEXingRuleValueTypeBoolean && (a1 == 'B' || a1 == 'c')) {
            NSString *val = rawValue.boolValue ? @"YES" : @"NO";
            FLEXingInferPlan p = {FLEXingRuleActionSetArgument, FLEXingRuleValueTypeBoolean, val, 1, YES};
            return p;
        }
        if (valueType == FLEXingRuleValueTypeInteger && FLEXingInferIsIntTypeChar(a1)) {
            FLEXingInferPlan p = {FLEXingRuleActionSetArgument, FLEXingRuleValueTypeInteger, rawValue.length > 0 ? rawValue : @"0", 1, YES};
            return p;
        }
        if (valueType == FLEXingRuleValueTypeFloating && (a1 == 'f' || a1 == 'd')) {
            FLEXingInferPlan p = {FLEXingRuleActionSetArgument, FLEXingRuleValueTypeFloating, rawValue.length > 0 ? rawValue : @"0", 1, YES};
            return p;
        }
        return fallback;
    }
    if (action == FLEXingRuleActionReturnValue) {
        // 检查 valueType 与当前返回字符匹配
        if (ret == '@') {
            if (valueType == FLEXingRuleValueTypeObject || valueType == FLEXingRuleValueTypeNull) {
                FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeObject, @"nil", 0, YES};
                return p;
            }
            if (valueType == FLEXingRuleValueTypeJSON) {
                NSString *j = (rawValue.length > 0) ? rawValue : @"[]";
                FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeJSON, j, 0, YES};
                return p;
            }
            if (valueType == FLEXingRuleValueTypeString && rawValue.length > 0 && rawValue.length <= 200) {
                FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeString, rawValue, 0, YES};
                return p;
            }
            return fallback;
        }
        if ((ret == 'B' || ret == 'c') && valueType == FLEXingRuleValueTypeBoolean) {
            FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeBoolean, rawValue.boolValue ? @"YES" : @"NO", 0, YES};
            return p;
        }
        if (FLEXingInferIsScalarTypeChar(ret) && ret != 'B' && ret != 'c') {
            if (valueType == FLEXingRuleValueTypeInteger && FLEXingInferIsIntTypeChar(ret)) {
                FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeInteger, rawValue.length > 0 ? rawValue : @"0", 0, YES};
                return p;
            }
            if (valueType == FLEXingRuleValueTypeFloating && (ret == 'f' || ret == 'd')) {
                FLEXingInferPlan p = {FLEXingRuleActionReturnValue, FLEXingRuleValueTypeFloating, rawValue.length > 0 ? rawValue : @"0", 0, YES};
                return p;
            }
        }
        return fallback;
    }
    return fallback;
}

/// 运行时 IMP 级准入规则（对齐 UnitEngine 两个特殊 IMP 工厂与 typed Hook 支持范围）。
static BOOL FLEXingInferPassesSignatureGate(FLEXingInferPlan p, char ret, NSArray<NSString *> *args,
                                            NSString *clsName, NSString *enc) {
    if (!p.ok) return NO;
    if (enc.length == 0) return NO;
    if (FLEXingInferReturnIsBlock(enc)) return NO;
    if (ret != 'v' && ret != '@' && !FLEXingInferIsScalarTypeChar(ret)) return NO;

    if (p.action == FLEXingRuleActionFilterAdItems) {
        if (ret != '@') return NO;
        if (args.count > 1) return NO;
        if (args.count == 1 && FLEXingInferArgChar(args[0]) != '@') return NO;
    } else if (p.action == FLEXingRuleActionSkipAdInsertion) {
        if ([clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"_UI"] || [clsName hasPrefix:@"WK"] || [clsName hasPrefix:@"NS"]) return NO;
        if (ret != 'v' && ret != 'B' && ret != 'c') return NO;
        if (args.count < 1 || args.count > 2) return NO;
        BOOL hasObj = NO;
        for (NSString *at in args) {
            char c = FLEXingInferArgChar(at);
            if (c == '@') hasObj = YES;
            else if (!FLEXingInferIsScalarTypeChar(c)) return NO;
        }
        if (!hasObj) return NO;
    } else if (p.action == FLEXingRuleActionSetArgument) {
        NSInteger idx = p.argumentIndex > 0 ? p.argumentIndex : 1;
        if ((NSUInteger)idx > args.count) return NO;
        char ac = FLEXingInferArgChar(args[(NSUInteger)idx - 1]);
        if (p.valueType == FLEXingRuleValueTypeBoolean) { if (ac != 'B' && ac != 'c') return NO; }
        else if (p.valueType == FLEXingRuleValueTypeInteger) { if (!FLEXingInferIsIntTypeChar(ac)) return NO; }
        else if (p.valueType == FLEXingRuleValueTypeFloating) { if (ac != 'f' && ac != 'd') return NO; }
        else return NO;
    } else if (p.action == FLEXingRuleActionSkip) {
        if (ret != 'v') return NO;
    } else if (p.action == FLEXingRuleActionReturnValue) {
        if (p.valueType == FLEXingRuleValueTypeBoolean && ret != 'B' && ret != 'c') return NO;
        if (p.valueType == FLEXingRuleValueTypeObject && ret != '@') return NO;
        if (p.valueType == FLEXingRuleValueTypeJSON && ret != '@') return NO;
        if (p.valueType == FLEXingRuleValueTypeString && ret != '@') return NO;
        if (p.valueType == FLEXingRuleValueTypeInteger && !FLEXingInferIsIntTypeChar(ret)) return NO;
        if (p.valueType == FLEXingRuleValueTypeFloating && ret != 'f' && ret != 'd') return NO;
    }
    return YES;
}

/// 构造规则并过 validationError + UnitEngine 编码支持检查。
static BOOL FLEXingInferValidatePlan(FLEXingInferPlan p, NSString *bundleID, NSString *clsName, NSString *sel,
                                     BOOL isCM, NSString *enc, char ret, NSArray<NSString *> *args) {
    if (!FLEXingInferPassesSignatureGate(p, ret, args, clsName, enc)) return NO;
    FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:bundleID ?: @""];
    probe.layer = FLEXingRuleLayerL1;
    probe.className = clsName;
    probe.selector = sel;
    probe.isClassMethod = isCM;
    probe.typeEncoding = enc;
    probe.action = p.action;
    probe.valueType = p.valueType;
    probe.value = p.value;
    probe.argumentIndex = p.argumentIndex > 0 ? p.argumentIndex : 1;
    probe.abiValidated = YES;
    if ([probe validationError] != nil) return NO;
    if ([FLEXingUnitEngine unsupportedReasonForTypeEncoding:enc] != nil) return NO;
    return YES;
}

#pragma mark - 类角色 / 广告类型 / 用途桶 / 文案辅助

static FLEXingAdControlRole FLEXingInferRoleForClass(Class cls, NSString *clsName, NSSet<NSString *> *clsTokens) {
    NSString *lower = clsName.lowercaseString;
    if (FLEXingInferClassIsSubclassOf(cls, UIViewController.class)) return FLEXingAdControlRolePage;
    if (cls && FLEXingInferClassIsSubclassOf(cls, UIView.class)) {
        if (FLEXingInferTokensContainAdCore(clsTokens)) return FLEXingAdControlRoleAdView;
        return FLEXingAdControlRoleGenericContainer;
    }
    if (FLEXingInferStringContainsAny(lower, @[@"manager", @"loader", @"requester", @"sdk", @"engine", @"center", @"service"])) {
        return FLEXingAdControlRoleManager;
    }
    if (FLEXingInferStringContainsAny(lower, @[@"model", @"data", @"info", @"entity", @"item", @"source", @"config"])) {
        return FLEXingAdControlRoleDataModel;
    }
    if (FLEXingInferStringContainsAny(lower, @[@"controller", @"vc"])) return FLEXingAdControlRolePage;
    return FLEXingAdControlRoleUnknown;
}

static NSInteger FLEXingInferAdTypeForClass(NSString *clsName, NSSet<NSString *> *clsTokens, NSDictionary *hintClassTypes) {
    NSNumber *t = hintClassTypes[clsName];
    if (t.integerValue >= 1 && t.integerValue <= 6) return t.integerValue;
    NSString *lower = clsName.lowercaseString;
    if (FLEXingInferStringContainsAny(lower, @[@"splash", @"launchad", @"startad", @"openad", @"kaiping", @"coldstart"])) return FLEXingAdTypeLaunch;
    if (FLEXingInferStringContainsAny(lower, @[@"interstitial", @"插屏", @"fullscreenad"])) return FLEXingAdTypeInterstitial;
    if (FLEXingInferStringContainsAny(lower, @[@"banner"])) return FLEXingAdTypeBanner;
    if (FLEXingInferStringContainsAny(lower, @[@"reward", @"激励"])) return FLEXingAdTypeInterstitial;
    if (FLEXingInferStringContainsAny(lower, @[@"float", @"悬浮"])) return FLEXingAdTypeFloating;
    if (FLEXingInferTokensContainAdCore(clsTokens) || [hintClassTypes[clsName] integerValue] > 0) return FLEXingAdTypeFeed;
    return FLEXingAdTypeNone;
}

static NSString *FLEXingInferUsageBucket(NSString *sel, FLEXingRuleAction action) {
    NSString *lower = sel.lowercaseString;
    if (action == FLEXingRuleActionFilterAdItems || action == FLEXingRuleActionSkipAdInsertion ||
        FLEXingInferStringContainsAny(lower, @[@"numberof", @"array", @"list", @"items", @"datasource", @"insert", @"append"])) {
        return @"data";
    }
    if (FLEXingInferStringContainsAny(lower, @[@"countdown", @"remain", @"lefttime", @"duration", @"skiptime"])) return @"time";
    if (FLEXingInferStringContainsAny(lower, @[@"load", @"request", @"fetch", @"preload", @"prepare", @"init"])) return @"load";
    if (FLEXingInferStringContainsAny(lower, @[@"show", @"present", @"display", @"render"])) return @"show";
    if (action == FLEXingRuleActionSetArgument || [lower hasPrefix:@"set"]) return @"config";
    if (FLEXingInferStringContainsAny(lower, @[@"close", @"dismiss", @"skip", @"finish", @"end"])) return @"end";
    return @"other";
}

static NSString *FLEXingInferActionEffectSummary(FLEXingRuleAction action, FLEXingRuleValueType vt, NSString *value) {
    switch (action) {
        case FLEXingRuleActionSkip: return @"跳过原方法执行，广告加载/展示流程直接中断";
        case FLEXingRuleActionFilterAdItems: return @"调用原方法后过滤返回数组里的广告条目（按 isAd/adType 等字段），不留空白行";
        case FLEXingRuleActionSkipAdInsertion: return @"仅当插入对象被判定为广告时跳过插入（F0 条件插入拦截），普通内容照常插入";
        case FLEXingRuleActionSetArgument:
            return [NSString stringWithFormat:@"强制改写第 %ld 个参数为 %@ 后调用原方法", (long)1, value ?: @""];
        case FLEXingRuleActionReturnValue:
            if (vt == FLEXingRuleValueTypeBoolean) return [NSString stringWithFormat:@"直接返回 %@（不执行原逻辑）", value ?: @"NO"];
            if (vt == FLEXingRuleValueTypeJSON) return [NSString stringWithFormat:@"直接返回空 JSON 集合 %@（调用方无需判空）", value ?: @"[]"];
            if (vt == FLEXingRuleValueTypeObject || vt == FLEXingRuleValueTypeNull) return @"直接返回 nil（不生成广告对象/数据）";
            return [NSString stringWithFormat:@"直接返回 %@（数值归零）", value ?: @"0"];
        default: return @"按扩展包线索干预该方法";
    }
}

static NSString *FLEXingInferRiskText(FLEXingRuleAction action, FLEXingAdControlRole role, BOOL fromExactHint) {
    if (action == FLEXingRuleActionFilterAdItems) return @"低：只移除带广告标记的条目，未识别为广告的条目原样保留";
    if (action == FLEXingRuleActionSkipAdInsertion) return @"低：F0 条件跳过，只有参数条目带广告标记才拦截插入";
    if (action == FLEXingRuleActionSetArgument) return @"低：保留原方法流程，只改写参数值";
    if (role == FLEXingAdControlRoleManager) {
        return fromExactHint ? @"中：来自本 App 已验证线索，但作用于全局管理器，建议单条启用验证"
                             : @"中：作用于管理器类，影响范围较大，建议单条启用验证";
    }
    return @"中低：推理候选，建议一次启用 1~2 条观察效果，误判可在规则列表停用";
}

static NSString *FLEXingInferReturnTypeName(char ret) {
    switch (ret) {
        case 'B': case 'c': return @"BOOL";
        case 'v': return @"void";
        case '@': return @"对象";
        case 'f': case 'd': return @"double";
        case 'q': case 'i': case 'I': case 'Q': case 'l': case 'L': case 's': case 'S': return @"NSInteger";
        default: return @"值";
    }
}

#pragma mark - 核心推理实现

@implementation FLEXingAdIntelligenceEngine

+ (FLEXingInferenceModel *)_modelForBundle:(NSString *)bundleID {
    NSString *b = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    if (b.length == 0) return nil;
    FLEXingInferEnsureGlobals();
    [gInferModelsLock lock];
    FLEXingInferenceModel *m = gInferModels[b];
    [gInferModelsLock unlock];
    if (m) return m;

    NSDictionary *raw = FLEXingPackIntelligenceForBundle(b);
    if (![raw isKindOfClass:NSDictionary.class] || raw.count == 0 || ![raw[@"hasIntelligence"] boolValue]) return nil;

    m = [FLEXingInferenceModel new];
    m.bundleID = b;
    m.priorBySelector = [raw[@"priorBySelector"] isKindOfClass:NSDictionary.class] ? raw[@"priorBySelector"] : @{};
    m.patterns = [raw[@"patterns"] isKindOfClass:NSArray.class] ? raw[@"patterns"] : @[];
    m.hintMethodsByClass = [raw[@"hintMethodsByClass"] isKindOfClass:NSDictionary.class] ? raw[@"hintMethodsByClass"] : @{};
    m.hintClassTypes = [raw[@"hintClassTypes"] isKindOfClass:NSDictionary.class] ? raw[@"hintClassTypes"] : @{};
    m.elementAssessCache = [NSMutableDictionary dictionary];
    m.structuralCache = [NSMutableDictionary dictionary];
    m.auditFeedbackAt = 0;
    m.cacheLock = [NSLock new];
    m.summaryDict = @{
        @"active": @YES,
        @"priorCount": @([m.priorBySelector count]),
        @"patternCount": @([m.patterns count]),
        @"hintClassCount": @([m.hintMethodsByClass count]),
        @"hintClassTypeCount": @([m.hintClassTypes count]),
        @"sourceTitles": [raw[@"sourceTitles"] isKindOfClass:NSArray.class] ? raw[@"sourceTitles"] : @[],
    };

    // 预过滤：把安全的选择器先验挑出来（去除硬黑名单 selector，避免裸 show / VIP 先验造成干扰）
    NSMutableDictionary *safePriors = [NSMutableDictionary dictionaryWithCapacity:m.priorBySelector.count];
    for (NSString *sel in m.priorBySelector) {
        NSSet *toks = FLEXingInferTokens(sel);
        if (FLEXingInferHardBlocked(sel, toks, nil)) continue;
        safePriors[sel] = m.priorBySelector[sel];
    }
    m.safePriorBySelector = [safePriors copy];

    [gInferModelsLock lock];
    FLEXingInferenceModel *existing = gInferModels[b];
    if (existing) m = existing; else gInferModels[b] = m;
    [gInferModelsLock unlock];
    return m;
}

+ (BOOL)isActiveForBundle:(NSString *)bundleID {
    return [self _modelForBundle:bundleID] != nil;
}

+ (NSDictionary<NSString *, id> *)modelSummaryForBundle:(NSString *)bundleID {
    FLEXingInferenceModel *m = [self _modelForBundle:bundleID];
    if (!m) return @{@"active": @NO};
    return m.summaryDict ?: @{@"active": @YES};
}

/// v2.1 结构证据扫描：枚举类的 ivar 与方法签名（只读运行时元数据，不触发 +initialize / resolveInstanceMethod），
/// 收集其中出现的对象类名，判断是否引用了已知广告类 / SDK 类（强，2）或名字明显像广告数据的模型类（弱，1）。
/// 结果按 类名 缓存在 model.structuralCache（model 随包变更整体失效）。
static NSInteger FLEXingInferStructuralContext(FLEXingInferenceModel *model, Class cls, NSString **outRef) {
    if (outRef) *outRef = nil;
    if (!cls || !model) return 0;
    NSString *clsName = NSStringFromClass(cls);
    if (clsName.length == 0) return 0;

    [model.cacheLock lock];
    NSDictionary *cached = model.structuralCache[clsName];
    [model.cacheLock unlock];
    if (cached) {
        NSString *ref = cached[@"ref"];
        if (outRef && ref.length > 0) *outRef = ref;
        return [cached[@"level"] integerValue];
    }

    NSMutableSet<NSString *> *refs = [NSMutableSet setWithCapacity:16];
    Class cursor = cls;
    for (NSInteger depth = 0; cursor && depth < 3; depth++) {
        if (depth > 0) {
            NSString *curName = NSStringFromClass(cursor);
            if (cursor == NSObject.class || curName.length == 0 || FLEXingInferIsSystemClass(cursor, curName)) break;
        }
        unsigned int ivCount = 0;
        Ivar *ivars = class_copyIvarList(cursor, &ivCount);
        if (ivars) {
            for (unsigned int i = 0; i < ivCount; i++) {
                const char *enc = ivar_getTypeEncoding(ivars[i]);
                if (!enc) continue;
                NSString *encStr = [NSString stringWithUTF8String:enc];
                if (encStr.length == 0) continue;
                NSRange q1 = [encStr rangeOfString:@"@\""];
                if (q1.location == NSNotFound) continue;
                NSString *rest = [encStr substringFromIndex:q1.location + 2];
                NSRange q2 = [rest rangeOfString:@"\""];
                if (q2.location == NSNotFound || q2.location == 0) continue;
                NSString *cn = [rest substringToIndex:q2.location];
                NSRange proto = [cn rangeOfString:@"<"];
                if (proto.location != NSNotFound) cn = [cn substringToIndex:proto.location];
                if (cn.length >= 2) [refs addObject:cn];
            }
            free(ivars);
        }
        for (NSInteger pass = 0; pass < 2; pass++) {
            Class target = pass == 0 ? cursor : object_getClass(cursor);
            unsigned int mCount = 0;
            Method *methods = class_copyMethodList(target, &mCount);
            if (!methods) continue;
            for (unsigned int i = 0; i < mCount; i++) {
                const char *enc = method_getTypeEncoding(methods[i]);
                if (!enc) continue;
                NSString *encStr = [NSString stringWithUTF8String:enc];
                if (encStr.length == 0) continue;
                char ret = 0;
                NSMutableArray<NSString *> *args = nil;
                if (!FLEXingInferParseEncoding(encStr, &ret, &args)) continue;
                for (NSString *argType in args) {
                    NSString *cn = FLEXingInferObjectClassNameFromType(argType);
                    if (cn.length >= 2) [refs addObject:cn];
                }
            }
            free(methods);
        }
        cursor = class_getSuperclass(cursor);
    }

    NSString *strongRef = nil, *weakRef = nil;
    for (NSString *ref in refs) {
        if (ref.length < 2) continue;
        if (model.hintClassTypes[ref] != nil || FLEXingPackIsKnownAdClass(model.bundleID, ref) ||
            FLEXingPackSDKNameForClassName(ref, model.bundleID) != nil) {
            if (!strongRef || [ref compare:strongRef] == NSOrderedAscending) strongRef = ref;
            continue;
        }
        NSString *low = ref.lowercaseString;
        if (FLEXingInferStringContainsAny(low, @[@"admodel", @"adinfo", @"addata", @"aditem", @"splashad",
                                                  @"nativead", @"adloader", @"admanager", @"adrequest", @"adview"])) {
            if (!weakRef || [ref compare:weakRef] == NSOrderedAscending) weakRef = ref;
        }
    }
    NSInteger level = strongRef ? 2 : (weakRef ? 1 : 0);
    NSString *ref = strongRef ?: weakRef;
    NSDictionary *entry = @{@"level": @(level), @"ref": ref ?: @""};
    [model.cacheLock lock];
    if (!model.structuralCache) model.structuralCache = [NSMutableDictionary dictionary];
    model.structuralCache[clsName] = entry;
    [model.cacheLock unlock];
    if (outRef && ref.length > 0) *outRef = ref;
    return level;
}

/// 计算类上下文等级：2 = 精确画像/hint/SDK 确认；1 = 类名或结构调整含广告 token；0 = 普通业务类。
/// v2.1：补充「父类链继承画像」与「类结构引用广告类」两条证据（不再要求类名/类本身出现在画像表中）。
static NSInteger FLEXingInferClassAdContextLevel(FLEXingInferenceModel *model, Class cls, NSString *clsName,
                                                 NSSet<NSString *> *clsTokens, NSString **outReason) {
    if (model.hintClassTypes[clsName] != nil) {
        if (outReason) *outReason = @"扩展包标记该类为广告类";
        return 2;
    }
    if (FLEXingPackIsKnownAdClass(model.bundleID, clsName)) {
        if (outReason) *outReason = @"命中扩展包广告类精确画像";
        return 2;
    }
    if (FLEXingPackIsLaunchClass(model.bundleID, clsName)) {
        if (outReason) *outReason = @"命中扩展包开屏广告类画像";
        return 2;
    }
    if (FLEXingPackSDKNameForClassName(clsName, model.bundleID) != nil) {
        if (outReason) *outReason = @"命中扩展包广告 SDK 指纹";
        return 2;
    }

    // 父类链继承（只检查强画像，先扫完所有祖先再判弱信号，保证强证据优先于弱证据）
    NSString *inheritedWeakName = nil;
    Class cursor = cls ? class_getSuperclass(cls) : Nil;
    for (NSInteger depth = 0; cursor && depth < 6; depth++) {
        NSString *supName = NSStringFromClass(cursor);
        if (supName.length == 0 || cursor == NSObject.class) break;
        if (FLEXingInferIsSystemClass(cursor, supName)) break;
        if (model.hintClassTypes[supName] != nil || FLEXingPackIsKnownAdClass(model.bundleID, supName) ||
            FLEXingPackIsLaunchClass(model.bundleID, supName) || FLEXingPackSDKNameForClassName(supName, model.bundleID) != nil) {
            if (outReason) *outReason = [NSString stringWithFormat:@"继承自广告画像类 %@", supName];
            return 2;
        }
        if (!inheritedWeakName && FLEXingInferTokensContainAdCore(FLEXingInferTokens(supName))) inheritedWeakName = supName;
        cursor = class_getSuperclass(cursor);
    }
    // 结构引用（ivar / 方法参数类型）
    NSString *structRef = nil;
    NSInteger structLevel = FLEXingInferStructuralContext(model, cls, &structRef);
    if (structLevel == 2) {
        if (outReason) *outReason = [NSString stringWithFormat:@"类结构引用已知广告类 %@", structRef ?: @""];
        return 2;
    }
    NSString *lower = clsName.lowercaseString;
    if (FLEXingInferTokensContainAdCore(clsTokens) ||
        FLEXingInferStringContainsAny(lower, @[@"splash", @"launchad", @"startad", @"openad", @"bannerview", @"adloader", @"admanager"])) {
        return 1;
    }
    if (structLevel == 1) {
        if (outReason) *outReason = [NSString stringWithFormat:@"类结构引用广告模型类 %@", structRef ?: @""];
        return 1;
    }
    if (inheritedWeakName) {
        if (outReason) *outReason = [NSString stringWithFormat:@"继承自广告语义父类 %@", inheritedWeakName];
        return 1;
    }
    (void)cls;
    return 0;
}

/// 参数类型中的广告模型强度：2 = 参数类本身是已知广告类；1 = 参数类型名含高信号广告数据子串；0 = 无。
static NSInteger FLEXingInferParamAdSignal(NSString *argType, FLEXingInferenceModel *model, NSString **outParamClass) {
    if (outParamClass) *outParamClass = nil;
    NSString *pCls = FLEXingInferObjectClassNameFromType(argType);
    if (pCls) {
        if (outParamClass) *outParamClass = pCls;
        if (model.hintClassTypes[pCls] != nil || FLEXingPackIsKnownAdClass(model.bundleID, pCls) ||
            FLEXingPackSDKNameForClassName(pCls, model.bundleID) != nil) {
            return 2;
        }
    }
    // 既查参数类名，也查编码里的完整类型字符串（如 @"BDAAdModel<Protocol>"）
    NSString *src = (pCls ?: argType).lowercaseString;
    if (FLEXingInferStringContainsAny(src, @[@"admodel", @"adinfo", @"addata", @"aditem", @"adentity", @"adconfig",
                                             @"splashad", @"nativead", @"adrequest", @"advert", @"adparam"])) {
        return 1;
    }
    return 0;
}

/// 检查模式与方法的匹配；返回模式分数（不匹配返回 0），并输出推理依据与策略名。
static NSInteger FLEXingInferMatchPattern(NSDictionary *pat, NSString *selLower, NSSet<NSString *> *selTokens,
                                          char ret, NSArray<NSString *> *args, NSInteger classCtxLevel,
                                          BOOL isUIViewSubclass, FLEXingInferenceModel *model,
                                          NSString **outEvidence, NSInteger *outParamAdSignal, NSString **outParamClass) {
    NSArray *retChars = pat[@"returnChars"];
    if (retChars.count > 0) {
        NSString *rc = [NSString stringWithFormat:@"%c", ret];
        if (![retChars containsObject:rc]) return 0;
    }
    NSInteger maxParams = [pat[@"maxParams"] integerValue];
    if ((NSInteger)args.count > maxParams) return 0;
    if ([pat[@"excludeUIView"] boolValue] && isUIViewSubclass) return 0;
    if ([pat[@"needAdContext"] boolValue] && classCtxLevel == 0) return 0;

    NSArray *tokensAll = pat[@"tokensAll"];
    for (NSString *t in tokensAll) {
        if ([selTokens containsObject:t]) continue;
        if ([t isEqualToString:@"ad"] && [selTokens containsObject:@"ads"]) continue;
        if ([t isEqualToString:@"ads"] && [selTokens containsObject:@"ad"]) continue;
        return 0;
    }
    NSArray *tokensNot = pat[@"tokensNot"];
    if (tokensNot.count > 0) {
        for (NSString *t in tokensNot) {
            if ([selTokens containsObject:t]) return 0;
        }
    }
    NSArray *tokensAny = pat[@"tokensAny"];
    if (tokensAny.count > 0) {
        BOOL hit = NO;
        for (NSString *t in tokensAny) {
            if ([selTokens containsObject:t] ||
                ([t isEqualToString:@"ad"] && [selTokens containsObject:@"ads"]) ||
                ([t isEqualToString:@"ads"] && [selTokens containsObject:@"ad"])) { hit = YES; break; }
        }
        if (!hit) return 0;
    }
    NSArray *subAny = pat[@"substringsAny"];
    if (subAny.count > 0 && !FLEXingInferStringContainsAny(selLower, subAny)) return 0;

    NSArray *paramToks = pat[@"paramTypeTokens"];
    NSInteger paramAdSignal = 0;
    NSString *paramClass = nil;
    if (paramToks.count > 0) {
        NSInteger pIdx = [pat[@"paramIndex"] integerValue];
        if (pIdx < 1) pIdx = 1;
        if ((NSUInteger)pIdx > args.count) return 0;
        NSString *argT = args[(NSUInteger)pIdx - 1].lowercaseString;
        BOOL hit = NO;
        for (NSString *pt in paramToks) {
            if ([argT containsString:pt]) { hit = YES; break; }
        }
        if (!hit) return 0;
        paramAdSignal = FLEXingInferParamAdSignal(args[(NSUInteger)pIdx - 1], model, &paramClass);
    }

    if (outEvidence) {
        if (paramToks.count > 0) {
            NSString *pc = paramClass ?: @"广告数据模型";
            *outEvidence = paramAdSignal == 2
                ? [NSString stringWithFormat:@"参数类型为已知广告类 %@", pc]
                : [NSString stringWithFormat:@"参数类型含广告数据特征（%@）", pc];
        } else if (subAny.count > 0) {
            *outEvidence = [NSString stringWithFormat:@"命中「%@」模式", pat[@"label"] ?: pat[@"id"] ?: @""];
        } else {
            *outEvidence = [NSString stringWithFormat:@"方法语义命中「%@」", pat[@"label"] ?: @""];
        }
    }
    if (outParamAdSignal) *outParamAdSignal = paramAdSignal;
    if (outParamClass) *outParamClass = paramClass;
    return [pat[@"score"] integerValue];
}

#pragma mark - 运行期规则检查反馈（闭环，v2.1）

/// 读取本 App 的规则检查快照（FLEXingRuleAudit），生成 (className|selector) -> @{delta, label} 反馈表（TTL 30s）。
/// 注入进程内 snapshotForBundle 只读本进程容器与内存数据，成本极低；管理 App 不编译本引擎。
/// 口径与 tools/inference_mirror.py feedback_from_verdicts 对齐：直接有效 +4 / 疑似无效 -18 / 仅旁证 +2。
static NSDictionary<NSString *, NSDictionary *> *FLEXingInferAuditFeedback(FLEXingInferenceModel *model) {
    if (!model) return @{};
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    [model.cacheLock lock];
    NSDictionary *cached = model.auditFeedback;
    NSTimeInterval loadedAt = model.auditFeedbackAt;
    [model.cacheLock unlock];
    if (cached && (now - loadedAt) < 30.0) return cached;

    NSMutableDictionary<NSString *, NSMutableDictionary *> *agg = [NSMutableDictionary dictionary];
    @try {
        NSDictionary *snapshot = [FLEXingRuleAudit snapshotForBundle:model.bundleID];
        for (NSString *uuid in snapshot) {
            NSDictionary *entry = snapshot[uuid];
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            NSString *cls = entry[@"className"];
            NSString *sel = entry[@"selector"];
            if (![cls isKindOfClass:NSString.class] || cls.length == 0) continue;
            if (![sel isKindOfClass:NSString.class] || sel.length == 0) continue;
            FLEXingMethodEffectVerdict verdict = FLEXingRuleAuditMethodVerdict(entry);
            if (verdict == FLEXingMethodEffectVerdictNone) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%@", cls, sel];
            NSMutableDictionary *counts = agg[key];
            if (!counts) {
                counts = [NSMutableDictionary dictionaryWithDictionary:@{@"effective": @0, @"probable": @0, @"suspect": @0}];
                agg[key] = counts;
            }
            if (verdict == FLEXingMethodEffectVerdictEffective) {
                counts[@"effective"] = @([counts[@"effective"] integerValue] + 1);
            } else if (verdict == FLEXingMethodEffectVerdictProbableEffective) {
                counts[@"probable"] = @([counts[@"probable"] integerValue] + 1);
            } else if (verdict == FLEXingMethodEffectVerdictSuspectIneffective) {
                counts[@"suspect"] = @([counts[@"suspect"] integerValue] + 1);
            }
        }
    } @catch (__unused NSException *e) { }

    NSMutableDictionary<NSString *, NSDictionary *> *out = [NSMutableDictionary dictionaryWithCapacity:agg.count];
    for (NSString *key in agg) {
        NSDictionary *c = agg[key];
        if ([c[@"effective"] integerValue] > 0) {
            out[key] = @{@"delta": @(4), @"label": @"规则检查：有效"};
        } else if ([c[@"suspect"] integerValue] > 0) {
            out[key] = @{@"delta": @(-18), @"label": @"规则检查：疑似无效"};
        } else if ([c[@"probable"] integerValue] > 0) {
            out[key] = @{@"delta": @(2), @"label": @"规则检查：有效旁证"};
        }
    }
    [model.cacheLock lock];
    model.auditFeedback = out.copy;
    model.auditFeedbackAt = now;
    [model.cacheLock unlock];
    return out.copy;
}

/// 把运行期反馈叠加到置信度与依据文本（与 mirror._apply_feedback 对齐）。
static CGFloat FLEXingInferApplyFeedback(CGFloat confidence, NSString * __strong *ioEvidence, NSDictionary *feedback) {
    if (![feedback isKindOfClass:NSDictionary.class]) return confidence;
    NSInteger delta = [feedback[@"delta"] integerValue];
    NSString *label = [feedback[@"label"] isKindOfClass:NSString.class] ? feedback[@"label"] : nil;
    if (delta != 0) confidence = MIN(99, MAX(1, confidence + (CGFloat)delta));
    if (label.length > 0 && ioEvidence) {
        NSString *base = *ioEvidence ?: @"";
        *ioEvidence = base.length > 0 ? [NSString stringWithFormat:@"%@ · %@", base, label] : label;
    }
    return confidence;
}

#pragma mark - 信息流源头方法深挖与强上下文先验门禁（包 v2.3.0）

static NSArray<NSString *> *FLEXingInferFeedSourceVerbs(void) {
    static NSArray<NSString *> *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = @[@"load", @"fetch", @"request", @"refresh", @"pull", @"start", @"begin", @"prepare"]; });
    return s;
}

static NSArray<NSString *> *FLEXingInferFeedSourceObjects(void) {
    static NSArray<NSString *> *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = @[@"session", @"feed", @"feeds", @"data", @"material", @"creative", @"inventory", @"slot"]; });
    return s;
}

static BOOL FLEXingInferSetIntersectsArray(NSSet<NSString *> *tokens, NSArray<NSString *> *items) {
    for (NSString *t in items) if ([tokens containsObject:t]) return YES;
    return NO;
}

static BOOL FLEXingInferHasBlockArg(NSArray<NSString *> *args) {
    for (NSString *at in args) if ([at containsString:@"@?"]) return YES;
    return NO;
}

/// 信息流会话/源头加载方法语义（只针对不带 ad token 的方法；自带 ad 的由 methodPatterns 覆盖）。
/// 与 inference_mirror._is_feed_source_selector 严格一一对应。
static BOOL FLEXingInferIsFeedSourceSelector(NSSet<NSString *> *selTokens) {
    static NSSet<NSString *> *excludeToks = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        excludeToks = [NSSet setWithArray:@[
            @"image", @"images", @"icon", @"url", @"uri", @"html", @"web", @"webview",
            @"user", @"profile", @"avatar", @"font", @"skin", @"audio", @"video", @"player",
            @"view", @"cell", @"page", @"tab", @"menu", @"push", @"message", @"chat",
            @"completion", @"callback", @"handler", @"block", @"success", @"fail", @"failure"
        ]];
    });
    if (FLEXingInferTokensContainAdCore(selTokens)) return NO;
    for (NSString *t in selTokens) if ([excludeToks containsObject:t]) return NO;
    if (!FLEXingInferSetIntersectsArray(selTokens, FLEXingInferFeedSourceVerbs())) return NO;
    NSMutableSet *hitObjs = [NSMutableSet set];
    for (NSString *o in FLEXingInferFeedSourceObjects()) if ([selTokens containsObject:o]) [hitObjs addObject:o];
    if (hitObjs.count == 0) return NO;
    if (![hitObjs containsObject:@"session"] && selTokens.count > 4) return NO;
    return YES;
}

static BOOL FLEXingInferIsReservedClassPrefix(NSString *clsName) {
    return [clsName hasPrefix:@"UI"] || [clsName hasPrefix:@"_UI"] || [clsName hasPrefix:@"NS"] ||
           [clsName hasPrefix:@"WK"] || [clsName hasPrefix:@"FLEX"];
}

/// 因果门禁：规则挂在哪个类上必须该类本身是广告关键类，普通业务类（如 UserManager）同名方法不触发。
static BOOL FLEXingInferFeedSourceClassGate(NSString *clsName, NSInteger ctxLevel, BOOL isUIViewSub, BOOL isVCSub) {
    if (isUIViewSub || isVCSub || clsName.length == 0 || FLEXingInferIsReservedClassPrefix(clsName)) return NO;
    if (ctxLevel == 2) return YES;
    return ctxLevel == 1 && FLEXingInferTokensContainAdCore(FLEXingInferTokens(clsName));
}

/// 对单个已定位的方法做完整推理，返回构建好的 FLEXingAdControlSuggestion（不合格返回 nil）。
static FLEXingAdControlSuggestion *FLEXingInferEvaluateMethod(FLEXingInferenceModel *model,
                                                              Class cls, NSString *clsName, NSSet<NSString *> *clsTokens,
                                                              Method method, NSString *selector, BOOL isCM,
                                                              BOOL smartCenter,
                                                              CGFloat *outConfidence, NSString **outEvidenceText) {
    if (!method || selector.length == 0) return nil;

    const char *encC = method_getTypeEncoding(method);
    if (!encC) return nil;
    NSString *enc = [NSString stringWithUTF8String:encC] ?: @"";
    char ret = 0;
    NSMutableArray<NSString *> *args = nil;
    if (!FLEXingInferParseEncoding(enc, &ret, &args)) return nil;
    // 返回 block 的 getter（@?）：任何动作都不能生成（含精确线索）—— 拦截后返回 nil/空集合，
    // 调用方执行 block() 会直接跳到空指针或把 NSArray 当函数指针调用 → EXC_BAD_ACCESS 闪退。
    if (FLEXingInferReturnIsBlock(enc)) return nil;

    NSSet *selTokens = FLEXingInferTokens(selector);
    NSString *selLower = selector.lowercaseString;

    // 1. 硬黑名单：VIP/会员/支付/账号/埋点/生命周期/布局等一律拒绝
    if (FLEXingInferHardBlocked(selector, selTokens, clsName)) return nil;

    // 1b. 关闭/退出类动作（adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等）：
    // 跳过或改写返回值会阻止广告关闭流程执行，广告一直留在屏幕上（用户实测 adClose 反馈）；
    // 这类方法一律不作为推理候选（精确线索同样不豁免，旧包残留线索也拦得住）。
    if (FLEXingSelectorIsCloseOrExitAction(selector)) return nil;

    NSInteger ctxLevel = FLEXingInferClassAdContextLevel(model, cls, clsName, clsTokens, NULL);
    BOOL isUIViewSub = FLEXingInferClassIsSubclassOf(cls, UIView.class);
    BOOL isVCSub = FLEXingInferClassIsSubclassOf(cls, UIViewController.class) || [clsName hasSuffix:@"ViewController"];
    BOOL hasBlockArg = FLEXingInferHasBlockArg(args);

    // F0 / Filter 准入预计算（复用纯函数判断，不入规则对象）
    BOOL filterEligible = (ret == '@' && args.count <= 1 && (args.count == 0 || FLEXingInferArgChar(args[0]) == '@')) &&
                          !isUIViewSub && ![clsName hasPrefix:@"UI"] && ![clsName hasPrefix:@"NS"];
    BOOL insertionEligible = NO;
    if ((ret == 'v' || ret == 'B' || ret == 'c') && args.count >= 1 && args.count <= 2 &&
        ![clsName hasPrefix:@"UI"] && ![clsName hasPrefix:@"NS"] && ![clsName hasPrefix:@"WK"]) {
        BOOL hasObj = NO, allWhite = YES;
        for (NSString *at in args) {
            char ac = FLEXingInferArgChar(at);
            if (ac == '@') hasObj = YES;
            else if (!FLEXingInferIsScalarTypeChar(ac)) allWhite = NO;
        }
        insertionEligible = hasObj && allWhite;
    }

    FLEXingAdControlSuggestion *s = [FLEXingAdControlSuggestion new];
    s.className = clsName;
    s.selector = selector;
    s.typeEncoding = enc;
    s.isClassMethod = isCM;
    s.role = FLEXingInferRoleForClass(cls, clsName, clsTokens);
    s.argumentIndex = 1;

    // ── 分支 A：本 App 精确线索命中（最高优先级）──
    NSArray *hints = model.hintMethodsByClass[clsName];
    NSDictionary *matchedHint = nil;
    for (NSDictionary *h in hints) {
        if ([h[@"selector"] isEqualToString:selector] && [h[@"isClassMethod"] boolValue] == isCM) {
            matchedHint = h;
            break;
        }
    }

    if (smartCenter && !matchedHint && ![FLEXingAdControlHeuristics isNonNoiseControlSelector:selector]) return nil;

    NSInteger smartTypedSignal = 0;
    if (smartCenter && !matchedHint) {
        for (NSString *type in args) {
            NSInteger signal = FLEXingInferParamAdSignal(type, model, NULL);
            smartTypedSignal = MAX(smartTypedSignal, signal);
        }
        BOOL structural = FLEXingInferStructuralContext(model, cls, NULL) == 2;
        if (smartTypedSignal < 2 && !structural) return nil;
    }

    CGFloat confidence = 0;
    NSString *evidence = nil;
    FLEXingInferPlan plan;

    if (matchedHint) {
        NSInteger w = [matchedHint[@"weight"] integerValue];
        NSInteger hAction = [matchedHint[@"action"] integerValue];
        NSInteger hVT = [matchedHint[@"valueType"] integerValue];
        NSString *hVal = [matchedHint[@"value"] isKindOfClass:NSString.class] ? matchedHint[@"value"] : nil;
        plan = FLEXingInferAdaptHintPlan(hAction, hVT, hVal, selector, ret, args, insertionEligible, filterEligible);
        if (!FLEXingInferValidatePlan(plan, model.bundleID, clsName, selector, isCM, enc, ret, args)) {
            // 降级一次 safeByReturn
            plan = FLEXingInferPlanForStrategy(@"safeByReturn", selector, ret, args, insertionEligible, filterEligible, NO);
            if (!FLEXingInferValidatePlan(plan, model.bundleID, clsName, selector, isCM, enc, ret, args)) return nil;
        }
        confidence = MIN(99, w + (ctxLevel == 2 ? 3 : 0));
        NSString *src = matchedHint[@"source"] ?: @"本 App 历史线索";
        evidence = [NSString stringWithFormat:@"%@ · 已核验当前类存在该 selector", src];
    } else {
        // ── 分支 B：泛化多证据推理（方法模式 + 参数类名信号 + selector 实战先验 + 类上下文）──
        // 防倒计时冻结只约束泛化猜测：tick / 普通 setCountdown 等驱动 void 方法跳过会把计时器冻住；
        // 精确 bundleHints 属于本 App 已验证线索（如用户实测 setCountdown: 跳过有效），不在此拦截。
        BOOL countdownWord = FLEXingInferStringContainsAny(selLower, @[@"countdown", @"remain", @"lefttime", @"skiptime", @"tick", @"timerfire"]);
        if (countdownWord && ret == 'v') {
            BOOL isEndAction = FLEXingInferStringContainsAny(selLower, @[@"skip", @"end", @"finish", @"complete", @"stop", @"timeup"]);
            if (!isEndAction) return nil;
        }
        NSInteger bestPatScore = 0;
        NSString *bestPatStrategy = nil;
        NSString *bestPatEvidence = nil;
        NSInteger bestParamSignal = 0;
        NSString *bestParamClass = nil;
        BOOL isSetterName = FLEXingLaunchAdTerminatorSelectorIsSetterName(selector);

        for (NSDictionary *pat in model.patterns) {
            NSInteger pSignal = 0;
            NSString *pClass = nil, *pEvid = nil;
            NSInteger score = FLEXingInferMatchPattern(pat, selLower, selTokens, ret, args, ctxLevel, isUIViewSub,
                                                       model, &pEvid, &pSignal, &pClass);
            if (score <= 0) continue;
            // setter 绝不能用 skipVoid（否则会被高分的 show-ad-void 抢走并 Skip 掉赋值），交给 setBoolArgSafe 参数改写。
            if (isSetterName && [pat[@"strategy"] isEqualToString:@"skipVoid"]) continue;
            // 强上下文模式的优先级高于纯先验低分模式；直接按模式 score 取最高者
            if (score > bestPatScore) {
                bestPatScore = score;
                bestPatStrategy = pat[@"strategy"];
                bestPatEvidence = pEvid;
                bestParamSignal = pSignal;
                bestParamClass = pClass;
            }
        }

        // 参数类型为广告模型的数据注入信号（即使不在 pattern 列表里也直接评估一次）
        // v2.1：扫描全部参数（≤2 个）取最强信号——广告模型常作为第二个参数传入
        if (bestParamSignal == 0 && args.count >= 1 && args.count <= 2) {
            NSInteger ps = 0;
            NSString *pc = nil;
            for (NSString *argT in args) {
                NSString *candCls = nil;
                NSInteger cand = FLEXingInferParamAdSignal(argT, model, &candCls);
                if (cand > ps) { ps = cand; pc = candCls; }
            }
            // 只对 setter / bind / update / render / config / load / set 类方法或明确对象参数方法应用
            if (ps >= 1) {
                NSString *firstTok = [[selTokens allObjects] firstObject];
                BOOL plausibleBind = [selLower hasPrefix:@"set"] || [selLower hasPrefix:@"update"] ||
                                     [selLower hasPrefix:@"bind"] || [selLower hasPrefix:@"render"] ||
                                     [selLower hasPrefix:@"config"] || [selLower hasPrefix:@"fill"] ||
                                     [selLower hasPrefix:@"load"] || [selLower hasPrefix:@"apply"] ||
                                     [selLower hasPrefix:@"show"] || args.count == 1;
                (void)firstTok;
                if (plausibleBind && (ret == 'v' || ret == 'B' || ret == 'c')) {
                    NSInteger signalScore = (ps == 2) ? 92 : 80;
                    if (signalScore > bestPatScore) {
                        bestPatScore = signalScore;
                        bestPatStrategy = (ret == 'v') ? @"skipVoid" : @"returnBoolNo";
                        bestPatEvidence = ps == 2
                            ? [NSString stringWithFormat:@"参数类型为已知广告类 %@，属广告数据注入点", pc]
                            : [NSString stringWithFormat:@"参数类型含广告数据特征（%@），切断参数即阻断广告", pc];
                        bestParamSignal = ps;
                        bestParamClass = pc;
                    }
                }
            }
        }

        NSInteger priorScore = 0, priorSupport = 0;
        NSDictionary *prior = model.safePriorBySelector[selector];
        if (prior) {
            priorScore = [prior[@"score"] integerValue];
            priorSupport = [prior[@"support"] integerValue];
        }
        NSInteger pAction = prior ? [prior[@"action"] integerValue] : -1;
        NSInteger pVT = prior ? [prior[@"valueType"] integerValue] : 0;
        NSString *pVal = (prior && [prior[@"value"] isKindOfClass:NSString.class]) ? prior[@"value"] : nil;

        BOOL usedDirectBranch = NO;
        if (bestPatScore <= 0 || bestPatStrategy.length == 0) {
            // 分支 B1：强广告画像类内的实战先验直通（修复先验必须依赖 methodPatterns 先命中、loadSession 无法触发的问题）
            if (prior && priorSupport >= 2 && priorScore >= 60 &&
                (pAction == FLEXingRuleActionReturnValue || pAction == FLEXingRuleActionSkip || pAction == FLEXingRuleActionFilterAdItems) &&
                ctxLevel == 2 && !isUIViewSub && !isVCSub && !hasBlockArg && !FLEXingInferIsReservedClassPrefix(clsName)) {
                FLEXingInferPlan cand = FLEXingInferAdaptHintPlan(pAction, pVT, pVal, selector, ret, args, insertionEligible, filterEligible);
                if (FLEXingInferValidatePlan(cand, model.bundleID, clsName, selector, isCM, enc, ret, args)) {
                    NSInteger supDelta = MIN(4, MAX(0, priorSupport - 2));
                    NSInteger cInt = MIN(88, 52 + (priorScore * 34) / 100 + supDelta * 3);
                    plan = cand;
                    confidence = cInt;
                    evidence = [NSString stringWithFormat:@"实战先验直通（资料支持度 %ld） · 强广告画像类因果门禁通过，仅在广告关键类内生效，非广告业务类同名方法不推荐", (long)priorSupport];
                    usedDirectBranch = YES;
                }
            }

            // 分支 B2：信息流广告关键类/基类的源头会话或数据加载入口（如 CQAdBaseAd 的 loadSession）
            if (!usedDirectBranch && FLEXingInferFeedSourceClassGate(clsName, ctxLevel, isUIViewSub, isVCSub) &&
                FLEXingInferIsFeedSourceSelector(selTokens) && !hasBlockArg) {
                NSString *st = (ret == '@') ? @"returnNilObject" : ((ret == 'B' || ret == 'c') ? @"returnBoolNo" : @"skipVoid");
                FLEXingInferPlan cand = FLEXingInferPlanForStrategy(st, selector, ret, args, insertionEligible, filterEligible, NO);
                if (FLEXingInferValidatePlan(cand, model.bundleID, clsName, selector, isCM, enc, ret, args)) {
                    NSInteger cBase = (ret == '@' || ret == 'B' || ret == 'c') ? 72 : 70;
                    cBase += (ctxLevel == 2 ? 10 : 0) + ((priorScore >= 60 && priorSupport >= 2) ? 3 : 0);
                    plan = cand;
                    confidence = MIN(86, cBase);
                    evidence = @"信息流源头推理 · 广告关键类/基类因果门禁通过 · 会话或数据加载源头（返回 nil/NO 或中断加载，普通业务类与带 block 回调方法不生效）";
                    usedDirectBranch = YES;
                }
            }
            if (!usedDirectBranch) return nil;
        } else {
            // selector 实战先验：叠加加权并参与动作选择（仅当先验支持的动作也与当前签名匹配时）
            // 先验动作尝试：若先验给的策略与当前模式不冲突（同用途大类），优先用先验的具体动作值
            plan = FLEXingInferPlanForStrategy(bestPatStrategy, selector, ret, args, insertionEligible, filterEligible, YES);
            if (prior && priorSupport >= 2) {
                // 先验动作仅在同用途方向时覆盖（防止把 Skip 请求改成无关 SetArgument）
                BOOL sameDirection = (plan.action == pAction) ||
                    (plan.action == FLEXingRuleActionSkip && pAction == FLEXingRuleActionReturnValue && ret == '@') ||
                    (bestPatStrategy && [bestPatStrategy isEqualToString:@"safeByReturn"]);
                if (sameDirection || (pAction == plan.action)) {
                    FLEXingInferPlan cand = FLEXingInferAdaptHintPlan(pAction, pVT, pVal, selector, ret, args, insertionEligible, filterEligible);
                    if (FLEXingInferValidatePlan(cand, model.bundleID, clsName, selector, isCM, enc, ret, args)) {
                        plan = cand;
                    }
                }
            }

            if (!FLEXingInferValidatePlan(plan, model.bundleID, clsName, selector, isCM, enc, ret, args)) {
                plan = FLEXingInferPlanForStrategy(@"safeByReturn", selector, ret, args, insertionEligible, filterEligible, NO);
                if (!FLEXingInferValidatePlan(plan, model.bundleID, clsName, selector, isCM, enc, ret, args)) return nil;
            }

            CGFloat c = bestPatScore * 0.78;
            if (ctxLevel == 2) c += 14;
            else if (ctxLevel == 1) c += 8;
            if (bestParamSignal == 2) c += 10;
            else if (bestParamSignal == 1) c += 4;
            if (priorScore > 0) {
                c += (priorScore - 50) * 0.16; // 实战先验修正（约 -6 ~ +7.5）
            }
            if (bestPatEvidence == nil) bestPatEvidence = @"扩展包方法模式命中";
            NSMutableArray<NSString *> *evParts = [NSMutableArray arrayWithObject:bestPatEvidence];
            if (ctxLevel == 2) [evParts addObject:@"类命中广告画像"];
            if (priorSupport >= 2) [evParts addObject:[NSString stringWithFormat:@"同类方法在资料中 %ld 次用于去广告", (long)priorSupport]];
            evidence = [evParts componentsJoinedByString:@" · "];
            confidence = MIN(97, MAX(0, round(c)));
        }
    }

    // v2.1：运行期闭环——把本机规则检查（有效 / 疑似无效）叠加到置信度与证据上
    {
        NSString *fbKey = [NSString stringWithFormat:@"%@|%@", clsName, selector];
        NSDictionary *fb = FLEXingInferAuditFeedback(model)[fbKey];
        if (fb) confidence = FLEXingInferApplyFeedback(confidence, &evidence, fb);
        // 泛化分支（无精确线索）下调后低于 62 直接丢弃，防止已被规则检查证伪的猜测继续推荐
        if (matchedHint == nil && confidence < 62) return nil;
    }

    // 泛化 Skip 出口门禁：绝不 Skip「倒计时结束 / 计时 fire / 开屏失败关闭转发」这类退出收尾回调
    // （Skip 掉它们会导致广告画面没了、SDK 状态机却只能干等兜底计时）。精确 matchedHint 是已验证线索，
    // 不在此拦截；信息流有效的 didFinishLoad 数据分发拦截也不在此列。与 inference_mirror make_sug 一致。
    if (matchedHint == nil && plan.action == FLEXingRuleActionSkip &&
        (FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback(clsName, selector) ||
         FLEXingLaunchAdTerminatorSelectorIsSetterName(selector))) {
        return nil;
    }

    if (smartCenter && !matchedHint && smartTypedSignal < 2 &&
        plan.action != FLEXingRuleActionFilterAdItems && plan.action != FLEXingRuleActionSkipAdInsertion &&
        ![FLEXingAdControlHeuristics isExplicitSmartControlSelector:selector] &&
        ![evidence hasPrefix:@"信息流源头推理"]) return nil;

    s.action = plan.action;
    s.valueType = plan.valueType;
    s.value = plan.value;
    s.argumentIndex = plan.argumentIndex > 0 ? plan.argumentIndex : 1;
    s.authority = (NSInteger)lrint(confidence);
    s.inferenceConfidence = confidence;
    s.packEvidence = evidence;
    s.inferredAdType = FLEXingInferAdTypeForClass(clsName, clsTokens, model.hintClassTypes);
    s.explanation = [NSString stringWithFormat:@"%@：%@", evidence, FLEXingInferActionEffectSummary(plan.action, plan.valueType, plan.value)];
    s.riskText = FLEXingInferRiskText(plan.action, s.role, matchedHint != nil);
    if (outConfidence) *outConfidence = confidence;
    if (outEvidenceText) *outEvidenceText = evidence;
    return s;
}

#pragma mark - 类内枚举辅助（只用 class_copyMethodList，不触发 +initialize / resolveInstanceMethod）

static NSArray<FLEXingAdControlSuggestion *> *FLEXingInferSuggestForClass(FLEXingInferenceModel *model,
                                                                          Class cls,
                                                                          NSInteger maxPerClass,
                                                                          BOOL includeInheritedNonSystem) {
    NSString *clsName = NSStringFromClass(cls);
    if (clsName.length == 0 || FLEXingInferClassNameLooksFLEX(clsName)) return @[];
    if (FLEXingInferIsSystemClass(cls, clsName)) return @[];
    NSSet *clsTokens = FLEXingInferTokens(clsName);

    // 收集该类（及可选的非系统父类最多 2 层）的实例方法 + 类方法
    NSMutableArray *methodsInfo = [NSMutableArray array]; // @{m, sel, isCM, owner}
    NSMutableSet *seenSelKeys = [NSMutableSet set];

    Class cursor = cls;
    for (NSInteger depth = 0; cursor && depth < (includeInheritedNonSystem ? 3 : 1); depth++) {
        NSString *curName = NSStringFromClass(cursor);
        if (depth > 0) {
            if (FLEXingInferIsSystemClass(cursor, curName) || cursor == NSObject.class) break;
            if (FLEXingInferClassNameLooksFLEX(curName)) break;
        }
        for (NSInteger pass = 0; pass < 2; pass++) {
            Class target = pass == 0 ? cursor : object_getClass(cursor);
            BOOL isCM = (pass == 1);
            unsigned int count = 0;
            Method *list = class_copyMethodList(target, &count);
            if (!list) continue;
            for (unsigned int i = 0; i < count; i++) {
                SEL sel = method_getName(list[i]);
                if (!sel) continue;
                NSString *selName = NSStringFromSelector(sel);
                NSString *key = [NSString stringWithFormat:@"%d|%@", isCM ? 1 : 0, selName];
                if ([seenSelKeys containsObject:key]) continue;
                [seenSelKeys addObject:key];
                [methodsInfo addObject:@{@"m": [NSValue valueWithPointer:list[i]], @"sel": selName, @"isCM": @(isCM)}];
            }
            free(list);
        }
        if (!includeInheritedNonSystem) break;
        cursor = class_getSuperclass(cursor);
    }

    // 推理并收集候选，随后按「用途桶」去重（每类每个用途只保留确定性最高的一条）
    NSMutableDictionary<NSString *, FLEXingAdControlSuggestion *> *bestByBucket = [NSMutableDictionary dictionary];
    for (NSDictionary *info in methodsInfo) {
        Method m = [(NSValue *)info[@"m"] pointerValue];
        FLEXingAdControlSuggestion *s = FLEXingInferEvaluateMethod(model, cls, clsName, clsTokens, m, info[@"sel"],
                                                                  [info[@"isCM"] boolValue], NO, NULL, NULL);
        if (!s) continue;
        NSString *bucket = FLEXingInferUsageBucket(s.selector, s.action);
        // 精确 hint 与同基类源头候选各占独立坑位，避免 loadSession 被同桶 loadAdForCache 挤掉
        BOOL exactHint = NO;
        for (NSDictionary *h in model.hintMethodsByClass[clsName]) {
            if ([h[@"selector"] isEqualToString:s.selector] && [h[@"isClassMethod"] boolValue] == s.isClassMethod) {
                exactHint = YES;
                break;
            }
        }
        NSString *bucketKey = exactHint ? [NSString stringWithFormat:@"%@|hint|%@", bucket, s.selector]
            : ([s.packEvidence hasPrefix:@"信息流源头推理"] ? [bucket stringByAppendingString:@"|source"] : bucket);
        FLEXingAdControlSuggestion *old = bestByBucket[bucketKey];
        if (!old || s.inferenceConfidence > old.inferenceConfidence ||
            (s.inferenceConfidence == old.inferenceConfidence && [s.selector compare:old.selector] == NSOrderedAscending)) {
            bestByBucket[bucketKey] = s;
        }
    }

    NSMutableArray<FLEXingAdControlSuggestion *> *out = [NSMutableArray arrayWithArray:bestByBucket.allValues];
    [out sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a, FLEXingAdControlSuggestion *b) {
        if (a.inferenceConfidence != b.inferenceConfidence) {
            return a.inferenceConfidence > b.inferenceConfidence ? NSOrderedAscending : NSOrderedDescending;
        }
        // 同分时优先阻止创建 / 数据层动作（而不是视觉层）
        NSInteger ra = [FLEXingAdControlHeuristics effectRankForSelector:a.selector action:a.action];
        NSInteger rb = [FLEXingAdControlHeuristics effectRankForSelector:b.selector action:b.action];
        if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        return [a.selector compare:b.selector];
    }];
    if (out.count > maxPerClass) return [out subarrayWithRange:NSMakeRange(0, (NSUInteger)maxPerClass)];
    return out;
}

+ (NSArray<FLEXingAdControlSuggestion *> *)inferGlobalControlPointsForBundle:(NSString *)bundleID
                                                                      limit:(NSUInteger)limit {
    FLEXingInferenceModel *model = [self _modelForBundle:bundleID];
    if (!model) return @[];
    if (limit == 0) limit = 150;

    // 1. 纯字符串预筛（不开方法列表）：精确 hint 类、画像类、SDK 类、高信号广告类名。
    //    v2.1：优先只枚举主二进制 / 本 App 加载的非系统镜像（跳过 /usr/lib、/System/Library 等，
    //    避免对数万个系统类逐个 NSClassFromString）；一个名字都拿不到时回退 objc_copyClassList 全量。
    NSMutableArray<NSString *> *candidateNames = [NSMutableArray array];
    NSMutableSet<NSString *> *rawNames = [NSMutableSet set];
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        const char *imagePath = _dyld_get_image_name(i);
        if (!imagePath) continue;
        if (strncmp(imagePath, "/usr/lib/", 9) == 0 || strncmp(imagePath, "/System/Library/", 16) == 0 ||
            strncmp(imagePath, "/Developer/", 11) == 0 || strstr(imagePath, "/System/Library/") != NULL) continue;
        unsigned int imgClassCount = 0;
        const char **imgNames = objc_copyClassNamesForImage(imagePath, &imgClassCount);
        if (!imgNames) continue;
        for (unsigned int j = 0; j < imgClassCount; j++) {
            if (!imgNames[j]) continue;
            NSString *n = [NSString stringWithUTF8String:imgNames[j]];
            if (n.length > 0 && ![rawNames containsObject:n]) {
                [rawNames addObject:n];
                [candidateNames addObject:n];
            }
        }
        free(imgNames);
    }
    if (candidateNames.count == 0) {
        unsigned int classCount = 0;
        Class *allClasses = objc_copyClassList(&classCount);
        if (allClasses) {
            for (unsigned int i = 0; i < classCount; i++) {
                const char *cname = allClasses[i] ? class_getName(allClasses[i]) : NULL;
                if (!cname) continue;
                NSString *n = [NSString stringWithUTF8String:cname];
                if (n.length > 0 && ![rawNames containsObject:n]) {
                    [rawNames addObject:n];
                    [candidateNames addObject:n];
                }
            }
            free(allClasses);
        }
    }

    NSMutableArray<Class> *seedClasses = [NSMutableArray array];
    NSMutableArray<Class> *preselectedForBaseWalk = [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    NSDictionary *hintClasses = model.hintMethodsByClass;
    NSArray *prefixKnown = FLEXingPackAdClassesForBundle(model.bundleID); // 精确画像数组
    NSSet *prefixKnownSet = [NSSet setWithArray:prefixKnown ?: @[]];
    // 广告 SDK 加载入口指纹里的类（规格表 53 类）：必定是广告 SDK 类，直接进预选，
    // 避免类名不含通用广告词（如 GDTUnifiedBannerView / MAAppOpenAd）被预筛漏掉。
    NSMutableSet<NSString *> *loadSpecClassNames = [NSMutableSet set];
    for (FLEXingAdLoadSpec *spec in [FLEXingAdLoadSpecs allSpecs]) {
        if (spec.className.length > 0) [loadSpecClassNames addObject:spec.className];
    }

    for (NSString *clsName in candidateNames) {
        if (clsName.length == 0 || [seenNames containsObject:clsName]) continue;
        if (FLEXingInferClassNameLooksFLEX(clsName)) continue;
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        if (FLEXingInferIsSystemClass(cls, clsName)) continue;

        BOOL preselect = NO;
        if (hintClasses[clsName] != nil || model.hintClassTypes[clsName] != nil ||
            [prefixKnownSet containsObject:clsName] || [loadSpecClassNames containsObject:clsName]) {
            preselect = YES;
        } else {
            NSString *lower = clsName.lowercaseString;
            if (FLEXingInferStringContainsAny(lower, @[@"splash", @"launchad", @"startad", @"openad", @"admanager",
                                                       @"adloader", @"adview", @"admodel", @"adcontroller", @"adconfig",
                                                       @"bannerad", @"interstitial", @"nativead", @"adhelper", @"adcore",
                                                       @"adservice", @"adengine", @"rewardvideo", @"guanggao"])) {
                preselect = YES;
            }
        }
        if (preselect) {
            [seenNames addObject:clsName];
            [seedClasses addObject:cls];
            [preselectedForBaseWalk addObject:cls];
        }
    }

    // 1.5 信息流「关键基类」上溯：广告子类的非系统父类（≤4 层）可能是真正声明会话/加载方法的基类（如 CQAdBaseAd）。
    //     作为独立种子类扫描自身声明方法，使规则落在基类自身（className = 基类名），未覆写子类共享生效。
    NSMutableDictionary<NSString *, Class> *baseClassMap = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *baseChildren = [NSMutableDictionary dictionary];
    for (Class seed in preselectedForBaseWalk) {
        NSString *childName = NSStringFromClass(seed);
        Class sup = class_getSuperclass(seed);
        for (NSInteger d = 0; sup && d < 4; d++) {
            NSString *supName = NSStringFromClass(sup);
            if (sup == NSObject.class || supName.length == 0 || sup == UIView.class ||
                FLEXingInferIsSystemClass(sup, supName) || FLEXingInferClassNameLooksFLEX(supName)) break;
            if (FLEXingInferClassIsSubclassOf(sup, UIViewController.class)) break;
            BOOL isAdBase = model.hintClassTypes[supName] != nil || [prefixKnownSet containsObject:supName] ||
                FLEXingPackIsKnownAdClass(model.bundleID, supName) ||
                FLEXingInferTokensContainAdCore(FLEXingInferTokens(supName));
            if (isAdBase) {
                baseClassMap[supName] = sup;
                NSMutableSet<NSString *> *kids = baseChildren[supName];
                if (!kids) { kids = [NSMutableSet set]; baseChildren[supName] = kids; }
                [kids addObject:childName];
            }
            sup = class_getSuperclass(sup);
        }
    }
    NSMutableDictionary<NSString *, NSString *> *baseEvidenceByClass = [NSMutableDictionary dictionary];
    NSArray<NSString *> *baseSortedNames = [baseClassMap.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *supName in baseSortedNames) {
        if ([seenNames containsObject:supName]) continue;
        Class supClass = baseClassMap[supName];
        NSSet<NSString *> *kids = baseChildren[supName];
        if (!supClass || kids.count == 0) continue;
        NSString *sample = [[kids.allObjects sortedArrayUsingSelector:@selector(compare:)] firstObject] ?: @"";
        [seenNames addObject:supName];
        [seedClasses addObject:supClass];
        baseEvidenceByClass[supName] = [NSString stringWithFormat:@"广告基类上溯：%lu 个广告子类（如 %@）共享此声明基类", (unsigned long)kids.count, sample];
    }

    // 2. 精确 hint 类排最前，其余按类名稳定排序
    [seedClasses sortUsingComparator:^NSComparisonResult(Class a, Class b) {
        NSString *na = NSStringFromClass(a), *nb = NSStringFromClass(b);
        BOOL ha = hintClasses[na] != nil, hb = hintClasses[nb] != nil;
        if (ha != hb) return ha ? NSOrderedAscending : NSOrderedDescending;
        return [na compare:nb];
    }];

    NSMutableArray<FLEXingAdControlSuggestion *> *all = [NSMutableArray array];
    for (Class cls in seedClasses) {
        @autoreleasepool {
            NSString *seedName = NSStringFromClass(cls);
            NSString *baseNote = baseEvidenceByClass[seedName];
            // 有精确 hint 或上溯基类允许每类最多 4 条（覆盖加载/源头会话/展示/数据多个根点），泛化类每类 2 条
            NSInteger perClass = (hintClasses[seedName] != nil || baseNote != nil) ? 4 : 2;
            NSArray *sugs = FLEXingInferSuggestForClass(model, cls, perClass, NO);
            if (baseNote.length > 0) {
                for (FLEXingAdControlSuggestion *s in sugs) {
                    s.packEvidence = [NSString stringWithFormat:@"%@ · %@", s.packEvidence ?: @"基类源头", baseNote];
                    s.explanation = [NSString stringWithFormat:@"%@（%@）", s.explanation ?: s.packEvidence, baseNote];
                }
            }
            [all addObjectsFromArray:sugs];
        }
    }

    // 全局按置信度 + 角色权威度排序
    [all sortUsingComparator:^NSComparisonResult(FLEXingAdControlSuggestion *a, FLEXingAdControlSuggestion *b) {
        if (a.inferenceConfidence != b.inferenceConfidence) {
            return a.inferenceConfidence > b.inferenceConfidence ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.authority != b.authority) return a.authority > b.authority ? NSOrderedAscending : NSOrderedDescending;
        NSComparisonResult c = [a.className compare:b.className];
        if (c != NSOrderedSame) return c;
        return [a.selector compare:b.selector];
    }];

    // 按 selector 跨类去重不用做（不同类同一 selector 是不同类的方法），但限制总量防止列表过载
    if (all.count > limit) return [all subarrayWithRange:NSMakeRange(0, limit)];
    return all;
}

+ (NSDictionary<NSString *, id> *)assessKeyElementForClassName:(NSString *)className
                                                      bundleID:(NSString *)bundleID {
    if (className.length == 0) return @{@"score": @0, @"adType": @0, @"hasProfile": @NO, @"confirmedMethods": @0, @"evidence": @[]};
    FLEXingInferenceModel *model = [self _modelForBundle:bundleID];
    if (!model) return @{@"score": @0, @"adType": @0, @"hasProfile": @NO, @"confirmedMethods": @0, @"evidence": @[]};

    [model.cacheLock lock];
    NSDictionary *cached = model.elementAssessCache[className];
    [model.cacheLock unlock];
    if (cached) return cached;

    NSInteger adType = [model.hintClassTypes[className] integerValue];
    BOOL hasDirectProfile = (adType > 0) || FLEXingPackIsKnownAdClass(model.bundleID, className) ||
                            FLEXingPackIsLaunchClass(model.bundleID, className);
    BOOL hasProfile = hasDirectProfile;
    NSSet *tmpTokens = FLEXingInferTokens(className);
    Class cls = NSClassFromString(className);
    if (adType == 0 && cls) adType = FLEXingInferAdTypeForClass(className, tmpTokens, model.hintClassTypes);

    // v2.1：直接画像未命中时沿父类链继承画像（混淆子类继承已知广告类也视为有画像）
    NSString *inheritedProfile = nil;
    if (!hasProfile && cls) {
        Class cursor = class_getSuperclass(cls);
        for (NSInteger depth = 0; cursor && depth < 6; depth++) {
            NSString *supName = NSStringFromClass(cursor);
            if (supName.length == 0 || cursor == NSObject.class) break;
            if (FLEXingInferIsSystemClass(cursor, supName)) break;
            if (model.hintClassTypes[supName] != nil || FLEXingPackIsKnownAdClass(model.bundleID, supName) ||
                FLEXingPackIsLaunchClass(model.bundleID, supName) || FLEXingPackSDKNameForClassName(supName, model.bundleID) != nil) {
                inheritedProfile = supName;
                break;
            }
            cursor = class_getSuperclass(cursor);
        }
        if (inheritedProfile) {
            hasProfile = YES;
            if (adType == 0) adType = [model.hintClassTypes[inheritedProfile] integerValue];
        }
    }
    NSString *structRef = nil;
    NSInteger structLevel = cls ? FLEXingInferStructuralContext(model, cls, &structRef) : 0;

    NSInteger methodHits = 0;
    NSMutableArray<NSString *> *evidence = [NSMutableArray array];
    CGFloat score = 0;
    if (hasProfile) {
        score = 68;
        if (model.hintClassTypes[className] != nil) score = 80;
        [evidence addObject:adType > 0 ? [NSString stringWithFormat:@"扩展包本 App 广告类画像（类型 %ld）", (long)adType] : @"扩展包广告类精确画像"];
        if (FLEXingPackIsLaunchClass(model.bundleID, className)) {
            if (adType == 0) adType = FLEXingAdTypeLaunch;
            score = MAX(score, 84);
            [evidence addObject:@"扩展包开屏关键元素画像"];
        }
        if (inheritedProfile) {
            score = MAX(score, 68);
            [evidence addObject:[NSString stringWithFormat:@"继承自广告画像类 %@", inheritedProfile]];
        }
    }
    if (structLevel == 2) {
        score = MAX(score, 58);
        [evidence addObject:[NSString stringWithFormat:@"类结构引用已知广告类 %@", structRef ?: @""]];
    } else if (structLevel == 1) {
        score = MAX(score, 48);
        [evidence addObject:[NSString stringWithFormat:@"类结构引用广告模型类 %@", structRef ?: @""]];
    }
    if (cls && !FLEXingInferIsSystemClass(cls, className)) {
        NSArray<FLEXingAdControlSuggestion *> *sugs = FLEXingInferSuggestForClass(model, cls, 8, NO);
        methodHits = (NSInteger)sugs.count;
        if (methodHits >= 3) {
            score += 16;
            [evidence addObject:[NSString stringWithFormat:@"类内确认 %ld 个高置信广告控制方法（多证据交叉验证）", (long)methodHits]];
        } else if (methodHits == 2) {
            score += 10;
            [evidence addObject:@"类内确认 2 个高置信广告控制方法"];
        } else if (methodHits == 1) {
            score += 5;
        }
    }
    score = MIN(98, score);
    NSDictionary *result = @{
        @"score": @(score), @"adType": @(adType), @"hasProfile": @(hasProfile),
        @"hasDirectProfile": @(hasDirectProfile), @"confirmedMethods": @(methodHits), @"evidence": evidence.copy,
    };
    if (cls) {
        [model.cacheLock lock];
        model.elementAssessCache[className] = result;
        [model.cacheLock unlock];
    }
    return result;
}

#pragma mark - 智能识别中心：关联对象图 + 全方法推理

static void FLEXingSmartCollectRelatedObject(id object, NSString *binding, NSInteger distance, NSInteger maxDepth,
                                             NSMutableDictionary<NSString *, NSDictionary *> *bindingsByClass,
                                             NSInteger *budget, NSMutableSet<NSValue *> *seen) {
    if (!object || *budget <= 0 || bindingsByClass.count >= 40) return;
    if ([object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class] ||
        [object isKindOfClass:NSNull.class] || [object isKindOfClass:NSData.class] || [object isKindOfClass:NSDate.class]) return;

    NSValue *objKey = [NSValue valueWithNonretainedObject:object];
    if ([seen containsObject:objKey]) return;
    [seen addObject:objKey];
    (*budget)--;

    if ([object isKindOfClass:NSArray.class]) {
        NSArray *arr = (NSArray *)object;
        for (NSUInteger i = 0; i < MIN(arr.count, (NSUInteger)3); i++) {
            FLEXingSmartCollectRelatedObject(arr[i], binding, distance + 1, maxDepth - 1, bindingsByClass, budget, seen);
            if (*budget <= 0) break;
        }
        return;
    }
    if ([object isKindOfClass:NSDictionary.class]) return;

    Class cls = object_getClass(object);
    NSString *clsName = NSStringFromClass(cls);
    if (!clsName || FLEXingInferIsSystemClass(cls, clsName)) return;

    // 记录距离更近 / 语义更强的绑定来源
    NSDictionary *old = bindingsByClass[clsName];
    if (!old || distance < [old[@"distance"] integerValue] ||
        (distance == [old[@"distance"] integerValue] && ![binding containsString:@"模型"])) {
        bindingsByClass[clsName] = @{@"text": binding ?: @"关联对象", @"distance": @(distance)};
    }

    if (maxDepth <= 0 || *budget <= 0) return;

    // KVC 常见业务字段（全部 @try 兜底，只读不写）
    NSArray<NSString *> *keys = @[
        @"adModel", @"adInfo", @"adData", @"adItem", @"nativeAd", @"splashAd", @"ad", @"adObject",
        @"model", @"data", @"viewModel", @"item", @"entity", @"cellModel", @"dataModel", @"currentModel"
    ];
    for (NSString *key in keys) {
        if (*budget <= 0) break;
        id val = nil;
        @try { val = [object valueForKey:key]; } @catch (__unused NSException *e) { val = nil; }
        if (!val || val == object) continue;
        NSString *childBinding = [key hasPrefix:@"ad"] || [key isEqualToString:@"nativeAd"] || [key isEqualToString:@"splashAd"]
            ? [NSString stringWithFormat:@"广告数据对象 %@（%@）", key, clsName]
            : [NSString stringWithFormat:@"%@ · %@", binding ?: @"关联对象", key];
        // 广告专属字段距离额外拉近（更容易命中真正的广告开关）
        NSInteger childDist = [key hasPrefix:@"ad"] || [key isEqualToString:@"nativeAd"] || [key isEqualToString:@"splashAd"]
            ? MAX(0, distance - 1) : distance + 1;
        FLEXingSmartCollectRelatedObject(val, childBinding, childDist, maxDepth - 1, bindingsByClass, budget, seen);
    }

    // 对象型 ivar（处理未暴露为属性的 adManager / adLoader / model）
    Class cursor = cls;
    for (NSInteger d = 0; cursor && d < 2 && *budget > 0; d++) {
        if (cursor == NSObject.class) break;
        unsigned int ivCount = 0;
        Ivar *ivars = class_copyIvarList(cursor, &ivCount);
        if (ivars) {
            for (unsigned int i = 0; i < ivCount && *budget > 0; i++) {
                const char *t = ivar_getTypeEncoding(ivars[i]);
                if (!t || t[0] != '@' || t[1] == '?') continue;
                const char *iname = ivar_getName(ivars[i]);
                if (!iname) continue;
                NSString *ivName = [NSString stringWithUTF8String:iname] ?: @"";
                NSString *cleanName = [ivName hasPrefix:@"_"] ? [ivName substringFromIndex:1] : ivName;
                // 跳过明显的非广告无关大对象（imageView / label / gesture / constraints）
                NSString *ivLower = cleanName.lowercaseString;
                if (FLEXingInferStringContainsAny(ivLower, @[@"imageview", @"label", @"button", @"constraint", @"gesture", @"layer", @"color", @"font", @"icon"])) continue;
                BOOL ivAdHint = FLEXingInferStringContainsAny(ivLower, @[@"ad", @"model", @"data", @"info", @"manager", @"loader", @"request", @"item"]);
                if (!ivAdHint && maxDepth <= 1) continue;
                id val = nil;
                @try { val = [object valueForKey:cleanName]; } @catch (__unused NSException *e) { val = nil; }
                if (!val || val == object) continue;
                NSString *childBinding = [NSString stringWithFormat:@"%@ · 属性 %@", binding ?: @"宿主对象", cleanName];
                FLEXingSmartCollectRelatedObject(val, childBinding, distance + 1, maxDepth - 1, bindingsByClass, budget, seen);
            }
            free(ivars);
        }
        cursor = class_getSuperclass(cursor);
    }
}

static void FLEXingSmartCollectViewHierarchyClasses(UIView *view, FLEXingInferenceModel *model,
                                                    NSMutableDictionary<NSString *, NSDictionary *> *bindingsByClass) {
    (void)model;
    if (!view) return;
    NSInteger budget = 80;
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];

    UIView *cursor = view;
    NSInteger hops = 0;
    while (cursor && hops < 12) {
        Class vc = cursor.class;
        NSString *vName = NSStringFromClass(vc);
        if (vName.length > 0 && !FLEXingInferIsSystemClass(vc, vName) && !FLEXingInferClassNameLooksFLEX(vName)) {
            NSString *text = hops == 0 ? @"选中元素自身" : [NSString stringWithFormat:@"祖先容器（第 %ld 层）", (long)hops];
            NSDictionary *old = bindingsByClass[vName];
            if (!old || [old[@"distance"] integerValue] > hops) {
                bindingsByClass[vName] = @{@"text": text, @"distance": @(hops)};
            }
        }

        if ([cursor isKindOfClass:UITableView.class]) {
            UITableView *tv = (UITableView *)cursor;
            FLEXingSmartCollectRelatedObject(tv.dataSource, @"宿主列表 dataSource", hops + 1, 1, bindingsByClass, &budget, seen);
            FLEXingSmartCollectRelatedObject(tv.delegate, @"宿主列表 delegate", hops + 1, 1, bindingsByClass, &budget, seen);
        } else if ([cursor isKindOfClass:UICollectionView.class]) {
            UICollectionView *cv = (UICollectionView *)cursor;
            FLEXingSmartCollectRelatedObject(cv.dataSource, @"宿主列表 dataSource", hops + 1, 1, bindingsByClass, &budget, seen);
            FLEXingSmartCollectRelatedObject(cv.delegate, @"宿主列表 delegate", hops + 1, 1, bindingsByClass, &budget, seen);
        }

        if ([cursor isKindOfClass:UITableViewCell.class] || [cursor isKindOfClass:UICollectionViewCell.class] ||
            [cursor isKindOfClass:UICollectionReusableView.class]) {
            NSString *text = [NSString stringWithFormat:@"宿主 Cell（%@）", vName ?: @"Cell"];
            if (hops > 0) text = [NSString stringWithFormat:@"%@（距离 %ld 层）", text, (long)hops];
            FLEXingSmartCollectRelatedObject(cursor, text, MAX(1, hops), 2, bindingsByClass, &budget, seen);
        }
        cursor = cursor.superview;
        hops++;
    }

    // 选中视图自身关联的模型 / 管理器对象（最大深度 2）
    FLEXingSmartCollectRelatedObject(view, @"选中元素属性 / ivar", 0, 2, bindingsByClass, &budget, seen);

    // 响应链上的页面控制器（最近的 2 个 VC）
    UIResponder *r = view;
    NSInteger vcCount = 0, vcHops = 0;
    while (r && vcHops++ < 12 && vcCount < 3) {
        if ([r isKindOfClass:UIViewController.class]) {
            Class vcClass = r.class;
            NSString *vcName = NSStringFromClass(vcClass);
            if (vcName.length > 0 && !FLEXingInferIsSystemClass(vcClass, vcName)) {
                NSString *text = [NSString stringWithFormat:@"响应链页面控制器（%@）", vcName];
                if (!bindingsByClass[vcName]) {
                    bindingsByClass[vcName] = @{@"text": text, @"distance": @(1 + vcCount)};
                }
                vcCount++;
            }
        }
        r = r.nextResponder;
    }

    // 如果选中元素周围有列表容器，即使自己不在列表里，也补充关联列表的 dataSource
    UIView *anc = view.superview;
    NSInteger listBudget = 4;
    while (anc && listBudget > 0) {
        if ([anc isKindOfClass:UITableView.class]) {
            FLEXingSmartCollectRelatedObject(((UITableView *)anc).dataSource, @"所在列表的 dataSource", 2, 1, bindingsByClass, &budget, seen);
            listBudget = 0;
            break;
        } else if ([anc isKindOfClass:UICollectionView.class]) {
            FLEXingSmartCollectRelatedObject(((UICollectionView *)anc).dataSource, @"所在列表的 dataSource", 2, 1, bindingsByClass, &budget, seen);
            listBudget = 0;
            break;
        }
        anc = anc.superview;
    }
}

+ (NSArray<FLEXingMethodCandidate *> *)enhanceMethodCandidates:(NSArray<FLEXingMethodCandidate *> *)existing
                                                       forView:(UIView *)view
                                                      bundleID:(NSString *)bundleID {
    FLEXingInferenceModel *model = [self _modelForBundle:bundleID];
    if (!model) return existing ?: @[];

    NSMutableDictionary<NSString *, NSDictionary *> *bindingsByClass = [NSMutableDictionary dictionary];
    FLEXingSmartCollectViewHierarchyClasses(view, model, bindingsByClass);
    if (bindingsByClass.count == 0) return existing ?: @[];

    // 1. 对每个关联类（不受类名是否含 Ad 的限制！）推理关键方法
    NSMutableDictionary<NSString *, FLEXingMethodCandidate *> *inferredByKey = [NSMutableDictionary dictionary];
    NSArray *orderedClasses = bindingsByClass.allKeys;

    for (NSString *clsName in orderedClasses) {
        @autoreleasepool {
            if ([clsName isEqualToString:@"NSProxy"] || [clsName hasPrefix:@"_NS"]) continue;
            Class cls = NSClassFromString(clsName);
            if (!cls || FLEXingInferIsSystemClass(cls, clsName) || FLEXingInferClassNameLooksFLEX(clsName)) continue;

            NSDictionary *binding = bindingsByClass[clsName];
            NSInteger distance = [binding[@"distance"] integerValue];
            NSString *bindingText = binding[@"text"] ?: @"关联对象";
            BOOL isAdDataBinding = [bindingText containsString:@"广告数据对象"] || [bindingText containsString:@"model"] ||
                                   [bindingText containsString:@"adModel"] || [bindingText containsString:@"dataSource"];

            // 枚举该类 + 非系统父类最多 2 层（不扫 UIView/NSObject 基类）
            NSMutableArray *methodRefs = [NSMutableArray array];
            NSMutableSet *seenSel = [NSMutableSet set];
            Class cur = cls;
            for (NSInteger depth = 0; cur && depth < 3; depth++) {
                NSString *curName = NSStringFromClass(cur);
                if (depth > 0 && (FLEXingInferIsSystemClass(cur, curName) || cur == NSObject.class)) break;
                for (NSInteger pass = 0; pass < 2; pass++) {
                    Class target = pass == 0 ? cur : object_getClass(cur);
                    BOOL isCM = (pass == 1);
                    unsigned int mCount = 0;
                    Method *ml = class_copyMethodList(target, &mCount);
                    if (!ml) continue;
                    for (unsigned int i = 0; i < mCount; i++) {
                        NSString *sname = NSStringFromSelector(method_getName(ml[i]));
                        NSString *k = [NSString stringWithFormat:@"%d|%@", isCM ? 1 : 0, sname];
                        if ([seenSel containsObject:k]) continue;
                        [seenSel addObject:k];
                        [methodRefs addObject:@{@"m": [NSValue valueWithPointer:ml[i]], @"sel": sname, @"isCM": @(isCM),
                                                @"owner": curName, @"depth": @(depth)}];
                    }
                    free(ml);
                }
                cur = class_getSuperclass(cur);
            }

            NSMutableArray<FLEXingMethodCandidate *> *perClassBest = [NSMutableArray array];
            for (NSDictionary *mr in methodRefs) {
                NSString *sel = mr[@"sel"];
                BOOL isCM = [mr[@"isCM"] boolValue];
                Method m = [(NSValue *)mr[@"m"] pointerValue];
                NSSet *clsTokens = FLEXingInferTokens(clsName);

                // 先跑本引擎的高确定性推理（直接拿构建好的 suggestion）
                FLEXingAdControlSuggestion *sug = FLEXingInferEvaluateMethod(model, cls, clsName, clsTokens, m, sel, isCM, YES, NULL, NULL);
                if (!sug) continue;

                // 泛化模式候选若脱离强绑定上下文（例如绑定距离很远）则要求更高分
                CGFloat minConf = 68.0;
                if (model.hintMethodsByClass[clsName] != nil) minConf = 50.0; // 类有精确 hint 时提示条件更宽
                if (sug.inferenceConfidence < minConf) continue;

                // 融合分 = 推理确定性为主 + 绑定距离修正；广告模型对象绑定给额外权重
                CGFloat bindBonus = 0;
                if (distance <= 0) bindBonus = 14;
                else bindBonus = MAX(0, 13 - distance * 2.0);
                if (isAdDataBinding) bindBonus += 4;
                if (sug.action == FLEXingRuleActionFilterAdItems || sug.action == FLEXingRuleActionSkipAdInsertion) bindBonus += 3;
                CGFloat priority = MIN(99, round(sug.inferenceConfidence * 0.80 + bindBonus));

                FLEXingMethodCandidate *mc = [FLEXingMethodCandidate new];
                mc.className = sug.className;
                mc.ownerClassName = mr[@"owner"] ?: sug.className;
                mc.selector = sug.selector;
                mc.typeEncoding = sug.typeEncoding;
                mc.isClassMethod = sug.isClassMethod;
                mc.superclassDepth = 0;
                mc.score = priority;
                mc.priorityScore = priority;
                mc.suggestedAction = sug.action;
                mc.suggestedValueType = sug.valueType;
                mc.suggestedValue = sug.value;
                mc.suggestedArgumentIndex = sug.argumentIndex;
                char ret = 0; FLEXingInferParseEncoding(sug.typeEncoding, &ret, NULL);
                mc.returnTypeName = FLEXingInferReturnTypeName(ret);
                mc.bindingText = bindingText;
                mc.bindingDistance = distance;
                mc.effectText = [FLEXingAdControlHeuristics effectTextForSelector:sel action:sug.action];
                mc.controlText = [FLEXingAdControlHeuristics controlTextForSelector:sel typeEncoding:sug.typeEncoding];
                mc.purposeText = mc.effectText;
                mc.inferenceConfidence = sug.inferenceConfidence;
                mc.packEvidence = sug.packEvidence;
                mc.groupTitle = @"扩展包智能推理";
                mc.reasonText = [NSString stringWithFormat:@"🧠 置信 %d%% · %@ · %@", (int)lrint(sug.inferenceConfidence),
                                 sug.packEvidence ?: @"扩展包推理", sug.explanation ?: @""];
                mc.riskText = sug.riskText;
                [perClassBest addObject:mc];
            }

            // 1.5 基类源头补充：methodRefs 中非系统父类声明的方法，若该声明类本身是广告关键基类，
            //     额外以「声明基类」自身上下文评估（因果类约束），产出 className = 基类名的候选。
            //     只对精确 hint / 先验直通 / 信息流源头候选开放，避免把子类的普通泛化匹配成倍复制到每个父类。
            for (NSDictionary *mr in methodRefs) {
                NSString *ownerName = mr[@"owner"];
                NSInteger depth = [mr[@"depth"] integerValue];
                if (depth <= 0 || [ownerName isEqualToString:clsName]) continue;
                if (!FLEXingInferTokensContainAdCore(FLEXingInferTokens(ownerName)) &&
                    model.hintClassTypes[ownerName] == nil && !FLEXingPackIsKnownAdClass(model.bundleID, ownerName)) continue;
                Class ownerCls = NSClassFromString(ownerName);
                if (!ownerCls || FLEXingInferIsSystemClass(ownerCls, ownerName) || FLEXingInferClassNameLooksFLEX(ownerName)) continue;
                if (FLEXingInferClassIsSubclassOf(ownerCls, UIViewController.class) || FLEXingInferClassIsSubclassOf(ownerCls, UIView.class)) continue;

                Method m = [(NSValue *)mr[@"m"] pointerValue];
                NSSet *ownerTokens = FLEXingInferTokens(ownerName);
                FLEXingAdControlSuggestion *sugB = FLEXingInferEvaluateMethod(model, ownerCls, ownerName, ownerTokens,
                                                                              m, mr[@"sel"], [mr[@"isCM"] boolValue], YES, NULL, NULL);
                if (!sugB) continue;
                BOOL isHintB = [sugB.packEvidence containsString:@"已核验当前类存在该 selector"];
                BOOL isSourceB = isHintB || [sugB.packEvidence hasPrefix:@"信息流源头推理"] || [sugB.packEvidence hasPrefix:@"实战先验直通"];
                if (!isSourceB) continue;
                CGFloat minConfB = model.hintMethodsByClass[ownerName] != nil ? 50.0 : 68.0;
                if (sugB.inferenceConfidence < minConfB) continue;

                CGFloat bindBonusB = (distance <= 0) ? 14 : MAX(0, 13 - distance * 2.0);
                if (isAdDataBinding) bindBonusB += 4;
                CGFloat priorityB = MIN(99, round(sugB.inferenceConfidence * 0.80 + bindBonusB));
                FLEXingMethodCandidate *mc = [FLEXingMethodCandidate new];
                mc.className = ownerName;
                mc.ownerClassName = ownerName;
                mc.selector = sugB.selector;
                mc.typeEncoding = sugB.typeEncoding;
                mc.isClassMethod = sugB.isClassMethod;
                mc.superclassDepth = depth;
                mc.score = priorityB;
                mc.priorityScore = priorityB;
                mc.suggestedAction = sugB.action;
                mc.suggestedValueType = sugB.valueType;
                mc.suggestedValue = sugB.value;
                mc.suggestedArgumentIndex = sugB.argumentIndex;
                char retB = 0; FLEXingInferParseEncoding(sugB.typeEncoding, &retB, NULL);
                mc.returnTypeName = FLEXingInferReturnTypeName(retB);
                mc.bindingText = bindingText;
                mc.bindingDistance = distance;
                mc.effectText = [FLEXingAdControlHeuristics effectTextForSelector:mc.selector action:sugB.action];
                mc.controlText = [FLEXingAdControlHeuristics controlTextForSelector:mc.selector typeEncoding:sugB.typeEncoding];
                mc.purposeText = mc.effectText;
                mc.inferenceConfidence = sugB.inferenceConfidence;
                mc.packEvidence = sugB.packEvidence;
                mc.groupTitle = @"扩展包基类源头推理";
                mc.reasonText = [NSString stringWithFormat:@"🧠 基类源头 · 规则作用在声明类 %@（当前关联类 %@ 的上层 %ld 层，覆写了该方法的子类需另测） · 置信 %d%% · %@",
                                 ownerName, clsName, (long)depth, (int)lrint(sugB.inferenceConfidence), sugB.explanation ?: @""];
                mc.riskText = sugB.riskText;
                [perClassBest addObject:mc];
            }

            // 每个关联类最多取前 6 条（按 priorityScore 降序，给基类源头候选留出展示位）
            [perClassBest sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
                if (a.priorityScore != b.priorityScore) return a.priorityScore > b.priorityScore ? NSOrderedAscending : NSOrderedDescending;
                return [a.selector compare:b.selector];
            }];
            NSInteger kept = MIN((NSInteger)perClassBest.count, 6);
            for (NSInteger i = 0; i < kept; i++) {
                FLEXingMethodCandidate *mc = perClassBest[(NSUInteger)i];
                NSString *key = [NSString stringWithFormat:@"%d|%@|%@", mc.isClassMethod ? 1 : 0, mc.className, mc.selector];
                inferredByKey[key] = mc;
            }
        }
    }

    // 2. 合并已有候选：扩展包推理命中的用推理候选覆盖（动作与分值更准）；未命中的保留原有分值排在后面
    NSMutableArray<FLEXingMethodCandidate *> *merged = [NSMutableArray array];
    NSMutableSet<NSString *> *emittedKeys = [NSMutableSet set];
    NSMutableSet<NSString *> *consumedInferredKeys = [NSMutableSet set];

    // 先按推理优先级把强推理结果放进列表前部？为了保留原有「选中元素自身」特殊候选（如高度归零）：
    // 策略：计算每条旧候选融合分（若被推理命中则取新候选），统一排序 + 同家族同用途去重。
    for (FLEXingMethodCandidate *old in existing ?: @[]) {
        NSString *key = [NSString stringWithFormat:@"%d|%@|%@", old.isClassMethod ? 1 : 0, old.className ?: @"", old.selector ?: @""];
        FLEXingMethodCandidate *inf = inferredByKey[key];
        if (inf && !old.requiresManualReview && old.suggestedAction == FLEXingRuleActionFilterAdItems &&
            inf.suggestedAction != FLEXingRuleActionFilterAdItems) {
            [consumedInferredKeys addObject:key];
            inf = nil;
        }
        if (inf) {
            // 保留旧候选里关于父链深度的视觉说明（如父容器高度 getter 仍有用，但分数由推理主导）
            inf.superclassDepth = old.superclassDepth;
            [consumedInferredKeys addObject:key];
            if (![emittedKeys containsObject:key]) {
                [emittedKeys addObject:key];
                [merged addObject:inf];
            }
        } else {
            if (![emittedKeys containsObject:key]) {
                [emittedKeys addObject:key];
                [merged addObject:old];
            }
        }
    }
    for (NSString *key in inferredByKey) {
        if ([consumedInferredKeys containsObject:key] || [emittedKeys containsObject:key]) continue;
        [emittedKeys addObject:key];
        [merged addObject:inferredByKey[key]];
    }

    [merged sortUsingComparator:^NSComparisonResult(FLEXingMethodCandidate *a, FLEXingMethodCandidate *b) {
        if (a.requiresManualReview != b.requiresManualReview) return a.requiresManualReview ? NSOrderedDescending : NSOrderedAscending;
        BOOL strongA = a.inferenceConfidence > 0 || a.suggestedAction == FLEXingRuleActionFilterAdItems;
        BOOL strongB = b.inferenceConfidence > 0 || b.suggestedAction == FLEXingRuleActionFilterAdItems;
        if (!a.requiresManualReview && strongA != strongB) return strongA ? NSOrderedAscending : NSOrderedDescending;
        if (a.priorityScore != b.priorityScore) return a.priorityScore > b.priorityScore ? NSOrderedAscending : NSOrderedDescending;
        if (a.bindingDistance != b.bindingDistance) return a.bindingDistance < b.bindingDistance ? NSOrderedAscending : NSOrderedDescending;
        return [a.className compare:b.className];
    }];

    // 同家族同用途最多保留 2 条。
    NSMutableArray<FLEXingMethodCandidate *> *deduped = [NSMutableArray arrayWithCapacity:merged.count];
    NSMutableDictionary<NSString *, NSNumber *> *familyEffect = [NSMutableDictionary dictionary];
    for (FLEXingMethodCandidate *c in merged) {
        NSString *family = [FLEXingAdControlHeuristics classNameFamilyKey:c.className];
        if (family.length == 0) family = (c.className ?: @"").lowercaseString;
        NSString *eff = c.effectText.length > 0 ? c.effectText : (c.selector ?: @"");
        NSString *dk = [NSString stringWithFormat:@"%@|%@", family, eff];
        NSInteger kept = [familyEffect[dk] integerValue];
        if (kept >= 2) continue;
        familyEffect[dk] = @(kept + 1);
        [deduped addObject:c];
        if (deduped.count >= 150) break;
    }
    return deduped;
}

@end
