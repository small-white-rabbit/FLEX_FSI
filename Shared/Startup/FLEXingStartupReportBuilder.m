#import "FLEXingStartupReportBuilder.h"
#import "FLEXingStartupProtocol.h"

@implementation FLEXingStartupReportBuilder

+ (NSString *)summaryForEvents:(NSArray<NSDictionary *> *)events bundleIdentifier:(NSString *)bundleIdentifier {
    if (events.count == 0) return @"尚无可分析事件。启动目标 App 后，这里会显示候选视图、控制器、数字倒计时和生命周期变化的关联摘要。";

    NSMutableSet<NSString *> *sessions = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSNumber *> *viewClasses = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *controllerClasses = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *countdownValues = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *countdownClasses = [NSMutableDictionary dictionary];
    NSUInteger candidateViews = 0, viewLeft = 0, controllerAppears = 0, controllerDisappears = 0;
    NSUInteger probeStarts = 0, probeFinishes = 0;

    for (NSDictionary *event in events) {
        NSString *sessionID = event[FLEXingStartupEventKeySessionID];
        if (sessionID.length) [sessions addObject:sessionID];
        NSString *type = event[FLEXingStartupEventKeyType] ?: @"";
        NSString *className = event[FLEXingStartupEventKeyClassName] ?: @"";
        NSDictionary *payload = [event[FLEXingStartupEventKeyPayload] isKindOfClass:NSDictionary.class] ? event[FLEXingStartupEventKeyPayload] : @{};

        if ([type isEqualToString:@"PROBE_STARTED"]) probeStarts++;
        else if ([type isEqualToString:@"PROBE_FINISHED"]) probeFinishes++;
        else if ([type isEqualToString:@"CANDIDATE_VIEW_VISIBLE"]) {
            candidateViews++;
            NSString *key = className.length ? className : @"(unknown view)";
            viewClasses[key] = @([viewClasses[key] unsignedIntegerValue] + 1);
        } else if ([type isEqualToString:@"CANDIDATE_VIEW_LEFT_WINDOW"]) {
            viewLeft++;
        } else if ([type isEqualToString:@"VIEW_DID_APPEAR"]) {
            controllerAppears++;
            NSString *key = className.length ? className : @"(unknown controller)";
            controllerClasses[key] = @([controllerClasses[key] unsignedIntegerValue] + 1);
        } else if ([type isEqualToString:@"CANDIDATE_CONTROLLER_DID_DISAPPEAR"]) {
            controllerDisappears++;
        } else if ([type isEqualToString:@"NUMERIC_LABEL_CHANGED"]) {
            NSString *token = event[FLEXingStartupEventKeyObjectToken] ?: @"";
            NSNumber *value = payload[@"numericValue"];
            if (token.length && [value isKindOfClass:NSNumber.class]) {
                if (!countdownValues[token]) countdownValues[token] = [NSMutableArray array];
                [countdownValues[token] addObject:value];
                countdownClasses[token] = className.length ? className : @"UILabel";
            }
        }
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"目标：%@", bundleIdentifier ?: @""]];
    [lines addObject:[NSString stringWithFormat:@"启动会话：%lu 个　探针启动：%lu 次　探针结束：%lu 次",
                      (unsigned long)sessions.count, (unsigned long)probeStarts, (unsigned long)probeFinishes]];
    [lines addObject:[NSString stringWithFormat:@"候选视图：%lu 个　离开窗口：%lu 次　控制器出现：%lu 次　候选控制器消失：%lu 次",
                      (unsigned long)candidateViews, (unsigned long)viewLeft,
                      (unsigned long)controllerAppears, (unsigned long)controllerDisappears]];

    NSArray *sortedViews = [viewClasses keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [b compare:a];
    }];
    if (sortedViews.count) {
        [lines addObject:@"视图候选类："];
        for (NSString *name in [sortedViews subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, sortedViews.count))]) {
            [lines addObject:[NSString stringWithFormat:@"  • %@ × %@", name, viewClasses[name]]];
        }
    }

    NSArray *sortedControllers = [controllerClasses keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [b compare:a];
    }];
    if (sortedControllers.count) {
        [lines addObject:@"控制器候选类："];
        for (NSString *name in [sortedControllers subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, sortedControllers.count))]) {
            [lines addObject:[NSString stringWithFormat:@"  • %@ × %@", name, controllerClasses[name]]];
        }
    }

    NSUInteger countdownCandidates = 0;
    [lines addObject:@"数字计时证据："];
    for (NSString *token in countdownValues) {
        NSArray<NSNumber *> *values = countdownValues[token];
        if (values.count < 2) continue;
        BOOL descending = YES;
        for (NSUInteger i = 1; i < values.count; i++) {
            if (values[i].integerValue > values[i - 1].integerValue) { descending = NO; break; }
        }
        countdownCandidates++;
        NSMutableArray<NSString *> *valueStrings = [NSMutableArray array];
        for (NSNumber *number in values) [valueStrings addObject:number.stringValue];
        [lines addObject:[NSString stringWithFormat:@"  • %@：%@（%@）",
                          countdownClasses[token], [valueStrings componentsJoinedByString:@" → "],
                          descending ? @"持续递减候选" : @"数字变化，非单调"]];
    }
    if (countdownCandidates == 0) [lines addObject:@"  • 尚未观察到同一 Label 连续变化的数字序列。"];

    [lines addObject:@"结论边界：全屏/广告命名视图仅是候选；数字递减仅证明显示值变化。当前版本不调用宿主方法，也不把候选对象认定为广告控制器。需要结合多次冷启动及自然退出事件人工验证。"];
    return [lines componentsJoinedByString:@"\n"];
}

@end
