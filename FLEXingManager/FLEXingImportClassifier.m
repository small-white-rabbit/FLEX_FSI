//
//  FLEXingImportClassifier.m
//  FLEXingManager
//

#import "FLEXingImportClassifier.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingPackManager.h"
#import "../Shared/FLEXingNetworkRuleModel.h"

/// 判断一份已解压数据是方法规则还是网络规则 / 订阅：
///   · 方法规则：JSON 数组 / 单对象 / {"rules":[...]}，对象带 bundleIdentifier / ruleUUID /
///     className+selector / typeEncoding 等字段；或 Flex3 patches.plist（非 JSON）。
///   · 网络规则：FLEXing 网络规则/订阅导出 JSON、sing-box JSON、Loon/Surge/Clash/AdGuard/
///     hosts/Dnsmasq 等文本规则。
///   · 智能扩展包含 methodRules / networkRules / knowledge 字段，必须先于普通规则分流识别。
FLEXingExternalImportKind FLEXingClassifyImportedPayload(NSData *payload) {
    if (payload.length == 0) return FLEXingExternalImportKindUnknown;

    id json = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
    if (json) {
        NSArray *candidates = nil;
        if ([json isKindOfClass:NSArray.class]) {
            candidates = json;
        } else if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            if ([dict[@"format"] isEqualToString:FLEXingPackFormatIdentifier]) {
                return FLEXingExternalImportKindSmartPack;
            }
            candidates = [dict[@"rules"] isKindOfClass:NSArray.class] ? dict[@"rules"] : @[dict];
        }
        for (id item in candidates ?: @[]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *dict = item;
            if (dict[@"bundleIdentifier"] != nil || dict[@"ruleUUID"] != nil ||
                dict[@"typeEncoding"] != nil ||
                (dict[@"className"] != nil && dict[@"selector"] != nil)) {
                return FLEXingExternalImportKindMethodRules;
            }
        }
        if (FLEXingNetworkRulesFromJSONObject(json).count > 0 ||
            [FLEXingNetworkRuleStore subscriptionsFromJSONObject:json].count > 0) {
            return FLEXingExternalImportKindNetworkRules;
        }
        if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            if ([dict[@"networkRules"] isKindOfClass:NSArray.class] ||
                [dict[@"localRules"] isKindOfClass:NSArray.class] ||
                [dict[@"subscriptions"] isKindOfClass:NSArray.class] ||
                [dict[@"appOverrides"] isKindOfClass:NSDictionary.class]) {
                return FLEXingExternalImportKindNetworkRules;
            }
        }
    }

    // 非 JSON（或 JSON 解析失败）：先试 Flex3 patches.plist，再试网络规则文本。
    NSUInteger flex3Skipped = 0;
    if ([FLEXingRuleStore rulesFromFlex3PlistData:payload skipped:&flex3Skipped].count > 0) {
        return FLEXingExternalImportKindMethodRules;
    }
    NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
    if (!text) {
        NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        text = [[NSString alloc] initWithData:payload encoding:gb];
    }
    if (text.length > 0 && FLEXingNetworkRulesFromText(text, NULL).count > 0) {
        return FLEXingExternalImportKindNetworkRules;
    }
    return FLEXingExternalImportKindUnknown;
}

NSArray<FLEXingRule *> *FLEXingParseMethodRulesData(NSData *payload,
                                                    NSUInteger *outSkipped,
                                                    NSString **outErrorTitle,
                                                    NSString **outErrorMessage) {
    NSUInteger skipped = 0;
    NSError *error = nil;
    id json = [NSJSONSerialization JSONObjectWithData:payload options:0 error:&error];
    if ([json isKindOfClass:NSDictionary.class] &&
        [(NSDictionary *)json[@"format"] isKindOfClass:NSString.class] &&
        [json[@"format"] isEqualToString:FLEXingPackFormatIdentifier]) {
        if (outErrorTitle) *outErrorTitle = @"这是智能扩展包";
        if (outErrorMessage) *outErrorMessage = @"请走「智能扩展包」安装流程，不要当普通方法规则导入。";
        return nil;
    }
    if (!json) {
        NSUInteger flex3Skipped = 0;
        NSArray<FLEXingRule *> *flex3Rules =
            [FLEXingRuleStore rulesFromFlex3PlistData:payload skipped:&flex3Skipped];
        if (flex3Rules.count > 0) {
            for (FLEXingRule *rule in flex3Rules) {
                rule.source = FLEXingRuleSourceLocal;
                rule.subscriptionID = nil;
                rule.subscriptionName = nil;
            }
            if (outSkipped) *outSkipped = flex3Skipped;
            return flex3Rules;
        }
        if (outErrorTitle) *outErrorTitle = @"解析失败";
        if (outErrorMessage) *outErrorMessage = @"内容既不是规则 JSON，也不是 Flex3 patches.plist。";
        return nil;
    }

    NSArray *rawRules = nil;
    if ([json isKindOfClass:NSArray.class]) {
        rawRules = json;
    } else if ([json isKindOfClass:NSDictionary.class] && [json[@"rules"] isKindOfClass:NSArray.class]) {
        rawRules = json[@"rules"];
    } else if ([json isKindOfClass:NSDictionary.class]) {
        rawRules = @[json];
    }
    if (!rawRules) {
        if (outErrorTitle) *outErrorTitle = @"格式不支持";
        if (outErrorMessage) *outErrorMessage = @"需要规则数组、单个规则对象，或 {\"rules\": [...]}。";
        return nil;
    }

    NSMutableArray<FLEXingRule *> *imported = [NSMutableArray array];
    for (id item in rawRules) {
        if (![item isKindOfClass:NSDictionary.class]) {
            skipped++;
            continue;
        }
        FLEXingRule *rule = [FLEXingRule fromDictionary:item];
        if (!rule || rule.bundleIdentifier.length == 0) {
            skipped++;
            continue;
        }
        rule.source = FLEXingRuleSourceLocal;
        // 导入的规则一律作为本地规则，清掉可能随导出文件带回来的订阅归属。
        rule.subscriptionID = nil;
        rule.subscriptionName = nil;
        [imported addObject:rule];
    }
    if (outSkipped) *outSkipped = skipped;
    return imported;
}

void FLEXingParseNetworkImportText(NSString *text,
                                   NSArray<FLEXingNetworkRule *> **outRules,
                                   NSArray<FLEXingNetworkSubscription *> **outSubs,
                                   BOOL *outIsPack) {
    if (outRules) *outRules = @[];
    if (outSubs) *outSubs = @[];
    if (outIsPack) *outIsPack = NO;

    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed hasPrefix:@"\uFEFF"]) trimmed = [trimmed substringFromIndex:1];
    if (trimmed.length == 0) return;

    id json = nil;
    unichar first = [trimmed characterAtIndex:0];
    if (first == '{' || first == '[') {
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        if (data) json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }

    NSArray<FLEXingNetworkRule *> *rules = @[];
    NSArray<FLEXingNetworkSubscription *> *subs = @[];
    if (json) {
        if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            if ([dict[@"format"] isEqualToString:FLEXingPackFormatIdentifier]) {
                if (outIsPack) *outIsPack = YES;
                return;
            }
            BOOL isSingleSubscription = dict[@"url"] != nil && dict[@"pattern"] == nil &&
                dict[@"type"] == nil && dict[@"subscriptions"] == nil;
            if (isSingleSubscription) {
                subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:@[dict]];
            } else {
                if ([dict[@"subscriptions"] isKindOfClass:NSArray.class]) {
                    subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:dict];
                }
                if ([dict[@"networkRules"] isKindOfClass:NSArray.class] ||
                    [dict[@"localRules"] isKindOfClass:NSArray.class] ||
                    [dict[@"rules"] isKindOfClass:NSArray.class] ||
                    dict[@"pattern"] != nil || dict[@"type"] != nil) {
                    rules = FLEXingNetworkRulesFromJSONObject(dict);
                }
            }
        } else if ([json isKindOfClass:NSArray.class]) {
            NSMutableArray *ruleItems = [NSMutableArray array];
            NSMutableArray *subItems = [NSMutableArray array];
            for (id item in (NSArray *)json) {
                if ([item isKindOfClass:NSDictionary.class]) {
                    NSDictionary *d = item;
                    BOOL looksLikeSubscription = d[@"url"] != nil && d[@"pattern"] == nil && d[@"type"] == nil;
                    if (looksLikeSubscription) [subItems addObject:d];
                    else [ruleItems addObject:d];
                }
            }
            if (ruleItems.count > 0) rules = FLEXingNetworkRulesFromJSONObject(ruleItems);
            if (subItems.count > 0) subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:subItems];
        }
        if (rules.count == 0 && subs.count == 0) {
            rules = FLEXingNetworkRulesFromText(trimmed, NULL);
        }
    } else {
        rules = FLEXingNetworkRulesFromText(trimmed, nil);
    }
    if (outRules) *outRules = rules ?: @[];
    if (outSubs) *outSubs = subs ?: @[];
}
