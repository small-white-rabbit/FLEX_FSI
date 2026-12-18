#import "FLEXingStartupReportBuilder.h"
#import "FLEXingStartupProtocol.h"
#import <math.h>

@interface FLEXingStartupTimelineItem : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *text;
@property (nonatomic) double time;
@property (nonatomic) NSUInteger order;
@end

@implementation FLEXingStartupTimelineItem
@end

@interface FLEXingStartupViewCluster : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy) NSString *frame;
@property (nonatomic, copy) NSString *controllerClass;
@property (nonatomic) double firstTime;
@property (nonatomic) double lastTime;
@property (nonatomic) NSUInteger count;
@property (nonatomic) BOOL fullScreenLike;
@property (nonatomic) BOOL nameHint;
@end

@implementation FLEXingStartupViewCluster
@end

static NSString *FSIString(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if (value) return [value description];
    return @"";
}

static double FSIDouble(id value, double fallback) {
    if ([value isKindOfClass:NSNumber.class]) return [(NSNumber *)value doubleValue];
    return fallback;
}

static BOOL FSIBool(id value) {
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value boolValue] : NO;
}

static NSDictionary *FSIPayload(NSDictionary *event) {
    id payload = event[FLEXingStartupEventKeyPayload];
    return [payload isKindOfClass:NSDictionary.class] ? payload : @{};
}

static NSString *FSISession(NSDictionary *event) {
    NSString *session = FSIString(event[FLEXingStartupEventKeySessionID]);
    if (session.length) return session;
    NSString *process = FSIString(event[FLEXingStartupEventKeyProcessStartID]);
    return process.length ? process : @"(unknown-session)";
}

static double FSIEventTime(NSDictionary *event) {
    id value = event[@"elapsedNS"];
    if (!value) value = event[FLEXingStartupEventKeyMonotonicNS];
    return FSIDouble(value, 0.0) / 1000000000.0;
}

static NSString *FSITimeText(double time) {
    return [NSString stringWithFormat:@"%.3fs", time];
}

static NSString *FSIWallClock(NSDictionary *event) {
    id value = event[FLEXingStartupEventKeyWallTime];
    if (![value isKindOfClass:NSNumber.class]) return @"";
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"HH:mm:ss";
    });
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:[(NSNumber *)value doubleValue]]];
}

static NSString *FSIShortSession(NSString *sessionID) {
    if (sessionID.length <= 8) return sessionID;
    return [sessionID substringFromIndex:sessionID.length - 8];
}

static BOOL FSINameHint(NSString *className) {
    NSString *lower = className.lowercaseString;
    return [lower containsString:@"splash"] || [lower containsString:@"launch"] ||
           [lower containsString:@"advert"] || [lower containsString:@"adview"] ||
           [lower containsString:@"adpage"] || [lower containsString:@"banner"];
}

static BOOL FSISystemClass(NSString *className) {
    if (className.length == 0) return YES;
    NSArray *prefixes = @[@"UI", @"_UI", @"NS", @"CA", @"Kingfisher"];
    for (NSString *prefix in prefixes) {
        if ([className hasPrefix:prefix]) return YES;
    }
    return NO;
}

static NSArray<NSNumber *> *FSIFrameNumbers(NSString *raw) {
    if (raw.length == 0) return @[];
    NSScanner *scanner = [NSScanner scannerWithString:raw];
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"{} ,"];
    NSMutableArray<NSNumber *> *numbers = [NSMutableArray array];
    while (![scanner isAtEnd]) {
        [scanner scanCharactersFromSet:separators intoString:NULL];
        double value = 0.0;
        if ([scanner scanDouble:&value]) [numbers addObject:@(value)];
        else break;
    }
    return numbers;
}

static NSString *FSIRoundedFrame(NSString *raw) {
    NSArray<NSNumber *> *numbers = FSIFrameNumbers(raw);
    if (numbers.count < 4) return raw.length ? raw : @"";
    double x = round(numbers[0].doubleValue / 4.0) * 4.0;
    double y = round(numbers[1].doubleValue / 4.0) * 4.0;
    double width = round(fabs(numbers[2].doubleValue) / 4.0) * 4.0;
    double height = round(fabs(numbers[3].doubleValue) / 4.0) * 4.0;
    return [NSString stringWithFormat:@"{{%.0f, %.0f}, {%.0f, %.0f}}", x, y, width, height];
}

static BOOL FSISizableFrame(NSString *raw, double minWidth, double minHeight) {
    NSArray<NSNumber *> *numbers = FSIFrameNumbers(raw);
    if (numbers.count < 4) return NO;
    return fabs(numbers[2].doubleValue) >= minWidth && fabs(numbers[3].doubleValue) >= minHeight;
}

static NSString *FSIJoinFirst(id values, NSUInteger limit, NSString *separator) {
    if (![values isKindOfClass:NSArray.class]) return @"";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (id value in (NSArray *)values) {
        if (parts.count >= limit) break;
        NSString *text = FSIString(value);
        if (text.length) [parts addObject:text];
    }
    return [parts componentsJoinedByString:separator];
}

static NSUInteger FSIClusterScore(FLEXingStartupViewCluster *cluster) {
    NSUInteger score = cluster.count;
    if (cluster.fullScreenLike) score += 1000;
    if (cluster.nameHint) score += 500;
    if (cluster.controllerClass.length) score += 100;
    return score;
}

static NSArray<NSString *> *FSIHookSelectorHits(id metadata) {
    if (![metadata isKindOfClass:NSArray.class]) return @[];
    NSArray *keywords = @[@"dismiss", @"close", @"hide", @"remove", @"stop", @"finish",
                          @"skip", @"viewdid", @"viewwill", @"didmove", @"willmove",
                          @"countdown", @"timer", @"splash"];
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)metadata) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *selector = FSIString(((NSDictionary *)item)[@"selector"]);
        if (selector.length == 0 || [seen containsObject:selector]) continue;
        NSString *lower = selector.lowercaseString;
        BOOL match = NO;
        for (NSString *keyword in keywords) {
            if ([lower containsString:keyword]) { match = YES; break; }
        }
        if (!match) continue;
        [seen addObject:selector];
        NSString *owner = FSIString(((NSDictionary *)item)[@"owner"]);
        [hits addObject:owner.length ? [NSString stringWithFormat:@"%@ %@", owner, selector] : selector];
    }
    return hits;
}

@implementation FLEXingStartupReportBuilder

+ (NSString *)summaryForEvents:(NSArray<NSDictionary *> *)events bundleIdentifier:(NSString *)bundleIdentifier {
    if (events.count == 0) return @"尚无可分析事件。启动目标 App 后，这里会按时间顺序显示控制器、候选视图、生命周期和倒计时证据。";

    NSArray<NSDictionary *> *ordered = [events sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSNumber *wallA = a[FLEXingStartupEventKeyWallTime];
        NSNumber *wallB = b[FLEXingStartupEventKeyWallTime];
        if ([wallA isKindOfClass:NSNumber.class] && [wallB isKindOfClass:NSNumber.class]) {
            NSComparisonResult result = [wallA compare:wallB];
            if (result != NSOrderedSame) return result;
        }
        NSComparisonResult byTime = [@(FSIEventTime(a)) compare:@(FSIEventTime(b))];
        if (byTime != NSOrderedSame) return byTime;
        return [FSIString(a[FLEXingStartupEventKeySequence]) compare:FSIString(b[FLEXingStartupEventKeySequence])];
    }];

    NSMutableSet<NSString *> *sessions = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSNumber *> *sessionOrder = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *sessionClock = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *sessionPID = [NSMutableDictionary dictionary];
    NSString *previousSession = nil;
    NSUInteger orderIndex = 0;
    for (NSDictionary *event in ordered) {
        NSString *sessionID = FSISession(event);
        [sessions addObject:sessionID];
        if (![sessionID isEqualToString:previousSession]) {
            sessionOrder[sessionID] = @(orderIndex++);
            previousSession = sessionID;
        }
        if (!sessionClock[sessionID]) sessionClock[sessionID] = FSIWallClock(event);
        NSString *pid = FSIString(event[FLEXingStartupEventKeyPID]);
        if (pid.length && !sessionPID[sessionID]) sessionPID[sessionID] = pid;
    }

    NSMutableArray<FLEXingStartupTimelineItem *> *timeline = [NSMutableArray array];
    __block NSUInteger itemOrder = 0;
    void (^addItem)(NSString *, NSString *, double) = ^(NSString *sessionID, NSString *text, double time) {
        if (text.length == 0) return;
        FLEXingStartupTimelineItem *item = [FLEXingStartupTimelineItem new];
        item.sessionID = sessionID ?: @"";
        item.text = text;
        item.time = time;
        item.order = itemOrder++;
        [timeline addObject:item];
    };

    NSMutableDictionary<NSString *, NSNumber *> *viewClasses = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *controllerClasses = [NSMutableDictionary dictionary];
    NSMutableArray<FLEXingStartupViewCluster *> *clusters = [NSMutableArray array];
    NSMutableDictionary<NSString *, FLEXingStartupViewCluster *> *lastClusterByKey = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *controllerSpans = [NSMutableDictionary dictionary];
    NSMutableArray<NSMutableDictionary *> *spanList = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *leftGroups = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *countdowns = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *countdownOrder = [NSMutableArray array];

    NSUInteger candidateViews = 0, viewLeft = 0, controllerAppears = 0, controllerDisappears = 0;
    NSUInteger probeStarts = 0, probeFinishes = 0;

    for (NSDictionary *event in ordered) {
        NSString *sessionID = FSISession(event);
        NSString *type = FSIString(event[FLEXingStartupEventKeyType]);
        NSString *category = FSIString(event[FLEXingStartupEventKeyCategory]);
        NSString *className = FSIString(event[FLEXingStartupEventKeyClassName]);
        NSString *token = FSIString(event[FLEXingStartupEventKeyObjectToken]);
        NSDictionary *payload = FSIPayload(event);
        double time = FSIEventTime(event);
        NSString *objectKey = [NSString stringWithFormat:@"%@|%@", sessionID, token.length ? token : @"(anonymous)"];

        if ([type isEqualToString:@"PROBE_STARTED"]) {
            probeStarts++;
            NSString *mode = FSIString(payload[@"mode"]);
            NSString *duration = FSIString(payload[@"captureDuration"]);
            BOOL deep = FSIBool(payload[@"deepCapture"]);
            addItem(sessionID, [NSString stringWithFormat:@"探针启动 mode=%@ duration=%@s deep=%@",
                               mode.length ? mode : @"unknown", duration.length ? duration : @"?",
                               deep ? @"YES" : @"NO"], time);
        } else if ([type isEqualToString:@"PROBE_FINISHED"]) {
            probeFinishes++;
            NSString *reason = FSIString(payload[@"reason"]);
            addItem(sessionID, [NSString stringWithFormat:@"探针结束 reason=%@", reason.length ? reason : @"unknown"], time);
        } else if ([category isEqualToString:@"APP_LIFECYCLE"]) {
            NSDictionary *labels = @{
                @"DID_FINISH_LAUNCHING": @"UIApplication didFinishLaunching",
                @"DID_BECOME_ACTIVE": @"UIApplication didBecomeActive",
                @"WILL_RESIGN_ACTIVE": @"UIApplication willResignActive",
                @"DID_ENTER_BACKGROUND": @"UIApplication didEnterBackground"
            };
            NSString *label = labels[type] ?: type;
            addItem(sessionID, [NSString stringWithFormat:@"生命周期 %@", label], time);
        } else if ([type isEqualToString:@"VIEW_DID_APPEAR"]) {
            controllerAppears++;
            NSString *key = className.length ? className : @"(unknown controller)";
            controllerClasses[key] = @([controllerClasses[key] unsignedIntegerValue] + 1);
            NSMutableDictionary *span = [@{@"session": sessionID,
                                           @"class": key,
                                           @"token": token,
                                           @"appear": @(time),
                                           @"payload": payload} mutableCopy];
            controllerSpans[objectKey] = span;
            [spanList addObject:span];
            NSString *chain = FSIJoinFirst(payload[@"classChain"], 4, @" > ");
            NSUInteger selectorCount = [payload[@"selectorCandidates"] isKindOfClass:NSArray.class]
                ? ((NSArray *)payload[@"selectorCandidates"]).count : 0;
            BOOL hot = FSINameHint(className) || FSIBool(payload[@"presented"]);
            NSString *detail = chain.length
                ? [NSString stringWithFormat:@"类链 %@，候选方法 %lu 个", chain, (unsigned long)selectorCount]
                : [NSString stringWithFormat:@"候选方法 %lu 个", (unsigned long)selectorCount];
            addItem(sessionID, [NSString stringWithFormat:@"%@控制器出现 %@（%@）",
                               hot ? @"★ " : @"", key, detail], time);
        } else if ([type isEqualToString:@"CANDIDATE_CONTROLLER_DID_DISAPPEAR"]) {
            controllerDisappears++;
            NSMutableDictionary *span = controllerSpans[objectKey];
            NSString *spanClass = className.length ? className : FSIString(span[@"class"]);
            NSString *durationText = @"";
            if (span && !span[@"disappear"]) {
                span[@"disappear"] = @(time);
                double appeared = FSIDouble(span[@"appear"], time);
                durationText = [NSString stringWithFormat:@"，持续 %@", FSITimeText(time - appeared)];
            }
            addItem(sessionID, [NSString stringWithFormat:@"候选控制器消失 %@%@", spanClass, durationText], time);
        } else if ([type isEqualToString:@"CANDIDATE_VIEW_VISIBLE"]) {
            candidateViews++;
            NSString *key = className.length ? className : @"(unknown view)";
            viewClasses[key] = @([viewClasses[key] unsignedIntegerValue] + 1);
            NSString *rawFrame = FSIString(payload[@"frame"]);
            BOOL full = FSIBool(payload[@"fullScreenLike"]) || FSIBool(payload[@"nameHint"]);
            BOOL hint = FSINameHint(className) || FSIString(payload[@"candidateAncestorClass"]).length > 0;
            BOOL sizable = FSISizableFrame(rawFrame, 100.0, 36.0);
            BOOL notableSize = FSISizableFrame(rawFrame, 240.0, 48.0);
            if (!full && !(hint && sizable) && !notableSize) continue;
            if (FSISystemClass(className)) continue;

            NSString *frame = FSIRoundedFrame(rawFrame);
            NSString *clusterKey = [NSString stringWithFormat:@"%@|%@|%@", sessionID, key, frame];
            FLEXingStartupViewCluster *cluster = lastClusterByKey[clusterKey];
            if (cluster && time - cluster.lastTime > 0.35) cluster = nil;
            if (!cluster) {
                cluster = [FLEXingStartupViewCluster new];
                cluster.sessionID = sessionID;
                cluster.className = key;
                cluster.frame = frame;
                cluster.firstTime = time;
                cluster.fullScreenLike = full;
                cluster.nameHint = FSINameHint(className);
                lastClusterByKey[clusterKey] = cluster;
                [clusters addObject:cluster];
            }
            cluster.lastTime = time;
            cluster.count++;
            NSString *controller = FSIString(payload[@"responderControllerClass"]);
            if (controller.length) cluster.controllerClass = controller;
        } else if ([type isEqualToString:@"CANDIDATE_VIEW_LEFT_WINDOW"]) {
            viewLeft++;
            NSString *bucketKey = [NSString stringWithFormat:@"%@|%.2f", sessionID, floor(time / 0.05)];
            NSMutableDictionary *group = leftGroups[bucketKey];
            if (!group) {
                group = [@{@"session": sessionID,
                           @"time": @(time),
                           @"count": @0,
                           @"classes": [NSMutableArray array]} mutableCopy];
                leftGroups[bucketKey] = group;
            }
            group[@"count"] = @([group[@"count"] unsignedIntegerValue] + 1);
            if (className.length) {
                NSMutableArray *classList = group[@"classes"];
                if (![classList containsObject:className]) [classList addObject:className];
            }
        } else if ([type isEqualToString:@"NUMERIC_LABEL_CHANGED"]) {
            NSString *countdownKey = [NSString stringWithFormat:@"%@|%@", sessionID, objectKey];
            NSMutableDictionary *countdown = countdowns[countdownKey];
            if (!countdown) {
                countdown = [@{@"session": sessionID,
                               @"token": token,
                               @"class": className.length ? className : @"UILabel",
                               @"values": [NSMutableArray array],
                               @"times": [NSMutableArray array]} mutableCopy];
                countdowns[countdownKey] = countdown;
                [countdownOrder addObject:countdownKey];
            }
            id value = payload[@"numericValue"];
            if ([value isKindOfClass:NSNumber.class]) [(NSMutableArray *)countdown[@"values"] addObject:value];
            [(NSMutableArray *)countdown[@"times"] addObject:@(time)];
            addItem(sessionID, [NSString stringWithFormat:@"数字变化 %@ = %@",
                               className.length ? className : @"UILabel", FSIString(value)], time);
        }
    }

    for (FLEXingStartupViewCluster *cluster in clusters) {
        NSString *marker = (cluster.fullScreenLike || cluster.nameHint) ? @"★" : @"·";
        NSString *range = cluster.lastTime - cluster.firstTime > 0.05
            ? [NSString stringWithFormat:@" %@→%@", FSITimeText(cluster.firstTime), FSITimeText(cluster.lastTime)] : @"";
        NSString *owner = cluster.controllerClass.length
            ? [NSString stringWithFormat:@" 归属VC=%@", cluster.controllerClass] : @"";
        addItem(cluster.sessionID,
                [NSString stringWithFormat:@"%@ 视图簇 %@ ×%lu frame=%@%@%@",
                 marker, cluster.className, (unsigned long)cluster.count, cluster.frame, range, owner],
                cluster.firstTime);
    }

    NSArray<NSMutableDictionary *> *sortedLeftGroups = [[leftGroups allValues] sortedArrayUsingComparator:^NSComparisonResult(NSMutableDictionary *a, NSMutableDictionary *b) {
        return [a[@"time"] compare:b[@"time"]];
    }];
    for (NSMutableDictionary *group in sortedLeftGroups) {
        NSString *classes = FSIJoinFirst(group[@"classes"], 3, @"、");
        addItem(group[@"session"],
                [NSString stringWithFormat:@"视图离窗 ×%lu：%@",
                 [group[@"count"] unsignedIntegerValue], classes.length ? classes : @"未知类"],
                FSIDouble(group[@"time"], 0.0));
    }

    NSArray<FLEXingStartupTimelineItem *> *sortedItems = [timeline sortedArrayUsingComparator:^NSComparisonResult(FLEXingStartupTimelineItem *a, FLEXingStartupTimelineItem *b) {
        NSNumber *orderA = sessionOrder[a.sessionID] ?: @(NSUIntegerMax);
        NSNumber *orderB = sessionOrder[b.sessionID] ?: @(NSUIntegerMax);
        NSComparisonResult bySession = [orderA compare:orderB];
        if (bySession != NSOrderedSame) return bySession;
        if (fabs(a.time - b.time) > 0.0005) return a.time < b.time ? NSOrderedAscending : NSOrderedDescending;
        return a.order > b.order ? NSOrderedDescending : NSOrderedAscending;
    }];

    NSString *primarySession = FSISession(ordered.lastObject);
    NSMutableDictionary *primarySpan = nil;
    NSMutableDictionary *fallbackSpan = nil;
    for (NSMutableDictionary *span in spanList) {
        if (![span[@"session"] isEqualToString:primarySession]) continue;
        NSString *spanClass = FSIString(span[@"class"]);
        NSDictionary *spanPayload = span[@"payload"];
        NSArray *selectors = spanPayload[@"selectorCandidates"];
        BOOL hot = FSINameHint(spanClass) || [selectors isKindOfClass:NSArray.class];
        if (hot) { primarySpan = span; break; }
        if (!fallbackSpan) fallbackSpan = span;
    }
    if (!primarySpan) primarySpan = fallbackSpan;

    NSMutableArray<FLEXingStartupViewCluster *> *primaryClusters = [NSMutableArray array];
    for (FLEXingStartupViewCluster *cluster in clusters) {
        if ([cluster.sessionID isEqualToString:primarySession] &&
            (cluster.fullScreenLike || cluster.nameHint)) [primaryClusters addObject:cluster];
    }
    [primaryClusters sortUsingComparator:^NSComparisonResult(FLEXingStartupViewCluster *a, FLEXingStartupViewCluster *b) {
        NSUInteger scoreA = FSIClusterScore(a);
        NSUInteger scoreB = FSIClusterScore(b);
        if (scoreA == scoreB) return NSOrderedSame;
        return scoreA > scoreB ? NSOrderedAscending : NSOrderedDescending;
    }];

    double cutoff = primarySpan ? FSIDouble(primarySpan[@"disappear"], FSIDouble(primarySpan[@"appear"], 0.0)) : 0.0;
    NSMutableArray<FLEXingStartupViewCluster *> *landingClusters = [NSMutableArray array];
    for (FLEXingStartupViewCluster *cluster in clusters) {
        if ([cluster.sessionID isEqualToString:primarySession] && cluster.firstTime > cutoff + 0.05) {
            [landingClusters addObject:cluster];
        }
    }
    [landingClusters sortUsingComparator:^NSComparisonResult(FLEXingStartupViewCluster *a, FLEXingStartupViewCluster *b) {
        if (fabs(a.firstTime - b.firstTime) < 0.0005) return NSOrderedSame;
        return a.firstTime > b.firstTime ? NSOrderedAscending : NSOrderedDescending;
    }];

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"目标：%@", bundleIdentifier.length ? bundleIdentifier : @""]];
    NSString *startClock = FSIWallClock(ordered.firstObject);
    NSString *endClock = FSIWallClock(ordered.lastObject);
    [lines addObject:[NSString stringWithFormat:@"事件 %lu 条　会话 %lu 个　采集窗口 %@ → %@",
                      (unsigned long)ordered.count, (unsigned long)sessions.count,
                      startClock.length ? startClock : @"?", endClock.length ? endClock : @"?"]];
    [lines addObject:[NSString stringWithFormat:@"候选视图 %lu 次　离窗 %lu 次　控制器出现 %lu 次　候选控制器消失 %lu 次　探针 %lu/%lu",
                      (unsigned long)candidateViews, (unsigned long)viewLeft,
                      (unsigned long)controllerAppears, (unsigned long)controllerDisappears,
                      (unsigned long)probeStarts, (unsigned long)probeFinishes]];

    [lines addObject:@"关键发现："];
    if (primarySpan) {
        NSString *spanClass = FSIString(primarySpan[@"class"]);
        double appeared = FSIDouble(primarySpan[@"appear"], 0.0);
        id disappearedValue = primarySpan[@"disappear"];
        NSString *state = disappearedValue
            ? [NSString stringWithFormat:@"%@ 消失，持续 %@", FSITimeText(FSIDouble(disappearedValue, appeared)),
               FSITimeText(FSIDouble(disappearedValue, appeared) - appeared)]
            : @"仍在窗口内";
        [lines addObject:[NSString stringWithFormat:@"  • 主广告控制器：%@（%@ 出现 → %@）",
                          spanClass, FSITimeText(appeared), state]];
    } else {
        [lines addObject:@"  • 未观察到带名称线索或方法元数据的控制器；可查看下方时间线里的普通控制器。"];
    }
    if (primaryClusters.count) {
        [lines addObject:@"  • 广告视图骨架："];
        for (FLEXingStartupViewCluster *cluster in [primaryClusters subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)3, primaryClusters.count))]) {
            [lines addObject:[NSString stringWithFormat:@"      - %@ ×%lu frame=%@%@",
                              cluster.className, (unsigned long)cluster.count, cluster.frame,
                              cluster.controllerClass.length ? [NSString stringWithFormat:@" 归属VC=%@", cluster.controllerClass] : @""]];
        }
    }
    if (landingClusters.count) {
        FLEXingStartupViewCluster *landing = landingClusters.firstObject;
        [lines addObject:[NSString stringWithFormat:@"  • 收尾/落地候选：%@（%@ 出现，×%lu）",
                          landing.className, FSITimeText(landing.firstTime), (unsigned long)landing.count]];
    }

    NSUInteger countdownShown = 0;
    for (NSString *key in countdownOrder) {
        NSMutableDictionary *countdown = countdowns[key];
        NSArray *values = countdown[@"values"];
        if (values.count < 2 || countdownShown >= 3) continue;
        BOOL descending = YES;
        for (NSUInteger i = 1; i < values.count; i++) {
            if ([values[i] integerValue] > [values[i - 1] integerValue]) { descending = NO; break; }
        }
        if (!descending) continue;
        NSString *sequence = FSIJoinFirst(values, 10, @" → ");
        [lines addObject:[NSString stringWithFormat:@"  • 倒计时证据：%@ %@（会话 %@）",
                          FSIString(countdown[@"class"]), sequence,
                          FSIShortSession(FSIString(countdown[@"session"]))]];
        countdownShown++;
    }
    if (countdownShown == 0) [lines addObject:@"  • 未观察到同一对象在单会话内连续递减的纯数字序列。"];

    [lines addObject:@"建议优先尝试的 Hook 点（线索，非结论）："];
    NSMutableArray<NSString *> *hookTargets = [NSMutableArray array];
    if (primarySpan) [hookTargets addObject:FSIString(primarySpan[@"class"])];
    for (FLEXingStartupViewCluster *cluster in primaryClusters) {
        if (hookTargets.count >= 4) break;
        if (![hookTargets containsObject:cluster.className]) [hookTargets addObject:cluster.className];
    }
    for (FLEXingStartupViewCluster *cluster in landingClusters) {
        if (hookTargets.count >= 4) break;
        if (![hookTargets containsObject:cluster.className]) [hookTargets addObject:cluster.className];
    }
    for (NSString *target in hookTargets) {
        NSArray *methods = FSINameHint(target)
            ? @[@"viewDidAppear:", @"viewWillDisappear:", @"didMoveToWindow", @"removeFromSuperview"]
            : @[@"didMoveToWindow", @"removeFromSuperview"];
        [lines addObject:[NSString stringWithFormat:@"  • %@ → %@", target, [methods componentsJoinedByString:@", "]]];
    }
    if (primarySpan) {
        NSDictionary *primaryPayload = primarySpan[@"payload"];
        NSArray *hits = FSIHookSelectorHits(primaryPayload[@"selectorCandidates"]);
        if (hits.count) {
            [lines addObject:[NSString stringWithFormat:@"  • %@ 已记录的相关方法：%@",
                              FSIString(primarySpan[@"class"]), FSIJoinFirst(hits, 6, @"、")]];
        }
    }

    [lines addObject:@"时间线（同会话按时间正序，视图事件已按类+位置聚类）："];
    NSString *currentSession = nil;
    NSUInteger timelineLimit = 48;
    NSUInteger shown = 0;
    for (FLEXingStartupTimelineItem *item in sortedItems) {
        if (shown >= timelineLimit) continue;
        if (![item.sessionID isEqualToString:currentSession]) {
            currentSession = item.sessionID;
            NSString *clock = sessionClock[currentSession] ?: @"?";
            NSString *pid = sessionPID[currentSession] ?: @"?";
            [lines addObject:[NSString stringWithFormat:@"  【会话 %@ · PID %@ · %@】",
                              FSIShortSession(currentSession), pid, clock]];
        }
        [lines addObject:[NSString stringWithFormat:@"  %@  %@", FSITimeText(item.time), item.text]];
        shown++;
    }
    if (sortedItems.count > shown) {
        [lines addObject:[NSString stringWithFormat:@"  …… 另有 %lu 条已折叠，请查看下方原始事件或用过滤关键字定位。",
                          (unsigned long)(sortedItems.count - shown)]];
    }

    [lines addObject:@"候选类频次（跨会话，仅作线索）："];
    NSArray *sortedViews = [viewClasses keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [b compare:a];
    }];
    if (sortedViews.count) {
        NSMutableArray<NSString *> *summaries = [NSMutableArray array];
        for (NSString *name in [sortedViews subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)8, sortedViews.count))]) {
            [summaries addObject:[NSString stringWithFormat:@"%@ ×%lu", name,
                                  [viewClasses[name] unsignedIntegerValue]]];
        }
        [lines addObject:[NSString stringWithFormat:@"  视图：%@", [summaries componentsJoinedByString:@"、"]]];
    }
    NSArray *sortedControllers = [controllerClasses keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [b compare:a];
    }];
    if (sortedControllers.count) {
        NSMutableArray<NSString *> *summaries = [NSMutableArray array];
        for (NSString *name in [sortedControllers subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)6, sortedControllers.count))]) {
            [summaries addObject:[NSString stringWithFormat:@"%@ ×%lu", name,
                                  [controllerClasses[name] unsignedIntegerValue]]];
        }
        [lines addObject:[NSString stringWithFormat:@"  控制器：%@", [summaries componentsJoinedByString:@"、"]]];
    }

    [lines addObject:@"结论边界：带 ★ 的控制器/视图是名称或全屏特征命中的候选，Hook 建议只是下一步验证方向；探针不调用宿主方法，也不自动移除广告。对象地址 token 仅在同一会话内有意义，跨会话的同地址不能拼接为同一对象。"];
    return [lines componentsJoinedByString:@"\n"];
}

@end
