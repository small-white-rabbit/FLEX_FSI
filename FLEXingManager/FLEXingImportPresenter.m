//
//  FLEXingImportPresenter.m
//  FLEXingManager
//

#import "FLEXingImportPresenter.h"
#import "FLEXingImportPreviewViewController.h"
#import "FLEXingPackViewController.h"
#import "FLEXingRuleExporter.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingNavigationController.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingNetworkRuleStore.h"

static NSString * const FLEXingExternalImportAutoCommitKey = @"FLEXingExternalImportAutoCommit";

@implementation FLEXingImportPresenter

+ (BOOL)externalImportAutoCommit {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // 默认先进入导入预览逐条确认，不直接把外部文件写进规则库；
    // 设置页打开「用 FLEXing 打开自动落盘」后才自动合并。
    if ([defaults objectForKey:FLEXingExternalImportAutoCommitKey] == nil) return NO;
    return [defaults boolForKey:FLEXingExternalImportAutoCommitKey];
}

+ (void)setExternalImportAutoCommit:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:FLEXingExternalImportAutoCommitKey];
}

+ (NSDictionary<NSString *, NSNumber *> *)commitMethodRules:(NSArray<FLEXingRule *> *)rules
                                             disableNewRules:(BOOL)disableNewRules
                                                       error:(NSError **)outError {
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store reloadFromDisk];
    NSMutableArray<FLEXingRule *> *merged = [[store allLocalRules] mutableCopy] ?: [NSMutableArray array];
    NSUInteger added = 0, updated = 0;

    for (FLEXingRule *rule in rules) {
        NSInteger existingIndex = FLEXingIndexOfMatchingRule(rule, merged);
        if (existingIndex >= 0) {
            FLEXingRule *existing = merged[(NSUInteger)existingIndex];
            // 同 UUID 或同目标视为更新：保留原 UUID、名称与本地启停 / 置顶状态。
            rule.ruleUUID = existing.ruleUUID;
            if (rule.name.length == 0) rule.name = existing.name;
            rule.enabled = existing.enabled;
            rule.pinned = existing.pinned;
            merged[(NSUInteger)existingIndex] = rule;
            updated += 1;
        } else {
            if (disableNewRules) rule.enabled = NO;
            [merged addObject:rule];
            added += 1;
        }
    }

    NSError *saveError = nil;
    if (![store saveLocalRules:merged error:&saveError]) {
        if (outError) *outError = saveError;
        return nil;
    }
    return @{@"added": @(added), @"updated": @(updated)};
}

+ (NSDictionary<NSString *, NSNumber *> *)commitNetworkRules:(NSArray<FLEXingNetworkRule *> *)rules
                                                subscriptions:(NSArray<FLEXingNetworkSubscription *> *)subs {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSDictionary *ruleResult = [store mergeLocalRules:rules ?: @[]];
    NSDictionary *subResult = [store mergeSubscriptions:subs ?: @[]];
    return @{
        @"added": ruleResult[@"added"] ?: @0,
        @"updated": ruleResult[@"updated"] ?: @0,
        @"skipped": ruleResult[@"skipped"] ?: @0,
        @"subAdded": subResult[@"added"] ?: @0,
        @"subUpdated": subResult[@"updated"] ?: @0,
    };
}

/// 无法识别时的兜底：让用户指定按方法规则或网络规则强行解析，而不是直接失败。
+ (void)showUnrecognizedFallbackWithRawData:(NSData *)rawData
                                sourceName:(NSString *)sourceName
                                autoCommit:(BOOL)autoCommit
                               onPresented:(void (^)(BOOL))onPresented {
    UIViewController *host = FLEXingShareResolveHost(nil);
    if (!host) {
        FLEXingShowNotice(@"无法识别的文件",
            [NSString stringWithFormat:@"「%@」既不是规则 JSON / Flex3 plist，也不是可识别的网络规则或订阅配置。",
             sourceName ?: @"文件"]);
        onPresented(NO);
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"无法识别的文件"
                                                                   message:[NSString stringWithFormat:
        @"「%@」未能自动判断类型，可手动指定导入方式：", sourceName ?: @"文件"]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"按方法规则导入"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentRawData:rawData sourceName:sourceName forcedKind:FLEXingExternalImportKindMethodRules
                  autoCommit:autoCommit onPresented:onPresented];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"按网络规则导入"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentRawData:rawData sourceName:sourceName forcedKind:FLEXingExternalImportKindNetworkRules
                  autoCommit:autoCommit onPresented:onPresented];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = host.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(host.view.bounds), CGRectGetMidY(host.view.bounds), 1, 1);
    [host presentViewController:sheet animated:YES completion:^{ onPresented(YES); }];
}

+ (void)presentRawData:(NSData *)rawData
            sourceName:(NSString *)sourceName
            autoCommit:(BOOL)autoCommit
           onPresented:(void (^)(BOOL))onPresented {
    [self presentRawData:rawData sourceName:sourceName forcedKind:FLEXingExternalImportKindUnknown
              autoCommit:autoCommit onPresented:onPresented];
}

+ (void)presentRawData:(NSData *)rawData
            sourceName:(NSString *)sourceName
            forcedKind:(FLEXingExternalImportKind)forcedKind
            autoCommit:(BOOL)autoCommit
           onPresented:(void (^)(BOOL))onPresented {
    void (^done)(BOOL) = onPresented ?: ^(BOOL presented) {};
    if (rawData.length == 0) {
        FLEXingShowNotice(@"无法导入", @"文件内容为空。");
        done(YES);
        return;
    }

    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(rawData, &gunzipError);
    if (!payload) {
        FLEXingShowNotice(@"解压失败", gunzipError.localizedDescription ?: @"压缩文件损坏。");
        done(YES);
        return;
    }

    FLEXingExternalImportKind kind = forcedKind;
    if (kind == FLEXingExternalImportKindUnknown) {
        kind = FLEXingClassifyImportedPayload(payload);
    }
    if (kind == FLEXingExternalImportKindSmartPack) {
        // .fxpack 与明文扩展包统一走三选一安装确认，绝不静默安装。
        [FLEXingPackViewController presentImportPreviewForData:rawData
                                                    sourceName:sourceName
                                                          host:nil
                                                    onInstalled:nil];
        done(YES);
        return;
    }

    if (kind == FLEXingExternalImportKindMethodRules || forcedKind == FLEXingExternalImportKindMethodRules) {
        NSUInteger skipped = 0;
        NSString *errorTitle = nil;
        NSString *errorMessage = nil;
        NSArray<FLEXingRule *> *rules = FLEXingParseMethodRulesData(payload, &skipped, &errorTitle, &errorMessage);
        if (rules.count == 0) {
            if (rules) {
                FLEXingShowNotice(@"没有可导入的规则",
                    [NSString stringWithFormat:@"%@ 中没有包含 bundleIdentifier 的规则（跳过 %lu 条）。",
                     sourceName ?: @"文件", (unsigned long)skipped]);
            } else {
                FLEXingShowNotice(errorTitle ?: @"解析失败", errorMessage ?: @"无法解析方法规则。");
            }
            done(YES);
            return;
        }
        if (autoCommit) {
            NSError *saveError = nil;
            NSDictionary *result = [self commitMethodRules:rules disableNewRules:YES error:&saveError];
            if (!result) {
                FLEXingShowNotice(@"导入失败", saveError.localizedDescription ?: @"规则文件写入失败。");
                done(YES);
                return;
            }
            NSUInteger added = [result[@"added"] unsignedIntegerValue];
            NSUInteger updated = [result[@"updated"] unsignedIntegerValue];
            NSString *skippedPart = skipped > 0
                ? [NSString stringWithFormat:@"，跳过 %lu 条无效规则", (unsigned long)skipped] : @"";
            FLEXingShowNotice(@"导入完成",
                [NSString stringWithFormat:@"方法规则新增 %lu 条（默认关闭，可在测试台开启），覆盖 %lu 条%@。\n来源：%@",
                 added, updated, skippedPart, sourceName ?: @"文件"]);
            done(YES);
            return;
        }

        FLEXingImportPreviewViewController *preview =
            [[FLEXingImportPreviewViewController alloc] initWithRules:rules
                                                           sourceName:sourceName
                                                         skippedCount:skipped];
        UINavigationController *nav = [[FLEXingNavigationController alloc] initWithRootViewController:preview];
        nav.modalPresentationStyle = UIModalPresentationFullScreen;
        UIViewController *host = FLEXingShareResolveHost(nil);
        if (!host) {
            FLEXingShowNotice(@"无法打开导入预览", @"界面尚未就绪，请稍后重试。");
            done(NO);
            return;
        }
        __weak typeof(nav) weakNav = nav;
        preview.onDismiss = ^{
            __strong typeof(weakNav) strongNav = weakNav;
            if (strongNav.presentingViewController) {
                [strongNav dismissViewControllerAnimated:YES completion:nil];
            }
        };
        [host presentViewController:nav animated:YES completion:^{ done(YES); }];
        return;
    }

    if (kind == FLEXingExternalImportKindNetworkRules || forcedKind == FLEXingExternalImportKindNetworkRules) {
        NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
        if (!text) {
            NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
            text = [[NSString alloc] initWithData:payload encoding:gb];
        }
        if (text.length == 0) {
            FLEXingShowNotice(@"读取失败", @"无法识别文件编码。");
            done(YES);
            return;
        }
        NSArray<FLEXingNetworkRule *> *rules = @[];
        NSArray<FLEXingNetworkSubscription *> *subs = @[];
        BOOL isPack = NO;
        FLEXingParseNetworkImportText(text, &rules, &subs, &isPack);
        if (isPack) {
            [FLEXingPackViewController presentImportPreviewForData:rawData
                                                        sourceName:sourceName
                                                              host:nil
                                                        onInstalled:nil];
            done(YES);
            return;
        }
        if (rules.count == 0 && subs.count == 0) {
            FLEXingShowNotice(@"解析失败",
                @"未识别到网络规则或订阅配置。支持 Loon / Surge / Shadowrocket / Quantumult X / Clash / AdGuard / hosts / sing-box 文本与 JSON，以及 FLEXing 网络规则导出包。");
            done(YES);
            return;
        }
        void (^apply)(void) = ^{
            NSDictionary *result = [self commitNetworkRules:rules subscriptions:subs];
            FLEXingShowNotice(@"导入完成",
                [NSString stringWithFormat:@"本地规则：新增 %@ 条，合并 %@ 条，跳过 %@ 条\n订阅源：新增 %@ 个，合并 %@ 个。\n来源：%@",
                 result[@"added"] ?: @0, result[@"updated"] ?: @0, result[@"skipped"] ?: @0,
                 result[@"subAdded"] ?: @0, result[@"subUpdated"] ?: @0, sourceName ?: @"文件"]);
        };
        if (autoCommit) {
            apply();
            done(YES);
            return;
        }
        NSString *message = [NSString stringWithFormat:
            @"网络规则 %lu 条\n订阅源 %lu 个\n\n导入后按规则去重键合并，保留既有本地规则的 UUID 与启停状态；订阅按 URL 去重合并。",
            (unsigned long)rules.count, (unsigned long)subs.count];
        FLEXingShowConfirm([NSString stringWithFormat:@"导入自 %@", sourceName ?: @"文件"],
                           message, @"导入", @"取消", NO, apply);
        done(YES);
        return;
    }

    [self showUnrecognizedFallbackWithRawData:rawData
                                  sourceName:sourceName
                                  autoCommit:autoCommit
                                 onPresented:done];
}

@end
