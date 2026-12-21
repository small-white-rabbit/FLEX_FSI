//
//  FLEXingSmartCenterController.m
//  FlexPatch — 统一「智能识别中心」
//

#import "FLEXingSmartCenterController.h"
#import "FLEXingSmartReport.h"
#import "FLEXingOcclusionAnalyzer.h"
#import "FLEXingElementScorer.h"
#import "FLEXingAdSDKPresets.h"
#import "FLEXingRuleStore.h"
#import "FLEXingViewEngine.h"
#import "FLEXingAdVerification.h"
#import "FLEXingAdCaseStore.h"
#import "FLEXingAdEvidenceModel.h"
#import "FLEXingAdControlChainAnalyzer.h"
#import "FLEXingNetworkProbe.h"
#import "FLEXingNetworkFilterRuntime.h"
#import "FLEXingNoticePanel.h"
#import "Shared/FLEXingNetworkRuleStore.h"
#import "Shared/FLEXingNetworkRuleModel.h"

typedef NS_ENUM(NSInteger, FLEXingSmartCenterSection) {
    FLEXingSmartCenterSectionOverview = 0,
    FLEXingSmartCenterSectionMap,
    FLEXingSmartCenterSectionControlChain,
    FLEXingSmartCenterSectionMethods,
    FLEXingSmartCenterSectionGlobalClasses,
    FLEXingSmartCenterSectionSDK,
    FLEXingSmartCenterSectionNetwork,
    FLEXingSmartCenterSectionCount,
};

@interface FLEXingSmartCenterController ()

@property (nonatomic, strong) UIView *targetView;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong, nullable) FLEXingSmartReport *report;
@property (nonatomic) BOOL loading;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *mapRows;
@property (nonatomic, strong) NSMutableSet<NSValue *> *expandedViews;
/// 当前 bundle / 版本 / 目标视图命中的「已验证通过」历史案例，用于复用提示。
@property (nonatomic, strong, nullable) FLEXingAdCase *reusableCase;
@property (nonatomic, strong, nullable) FLEXingNavigationObservationSession *behaviorSession;
@property (nonatomic, strong, nullable) UIBarButtonItem *behaviorScanItem;
@property (nonatomic) BOOL pageDismissed;
/// 当前 App 的网络侧实时探测（只读内存快照）：探测到的域名 / URL 与当前生效网络规则。
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *networkEntries;
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *networkRules;
@property (nonatomic, strong, nullable) NSTimer *networkTimer;
@property (nonatomic, copy) NSString *networkFingerprint;
- (void)_startBehaviorObservation;
- (void)_reloadReusableCase;
- (void)_reloadNetworkSnapshot;
- (void)_networkDidChange:(nullable NSNotification *)notification;
- (void)_startNetworkTimer;
- (void)_stopNetworkTimer;
- (void)_configureNetworkCell:(UITableViewCell *)cell row:(NSInteger)row;
- (void)_handleNetworkSelectionAtIndexPath:(NSIndexPath *)indexPath;
- (nullable NSString *)_networkVerdictForEntry:(FLEXingNetworkProbeEntry *)entry
                                        matcher:(FLEXingNetworkMatcher *)matcher
                                      outColor:(UIColor * _Nullable * _Nullable)outColor;
- (void)_addNetworkRuleWithType:(FLEXingNetworkRuleType)type
                         action:(FLEXingNetworkRuleAction)action
                        pattern:(NSString *)pattern;
- (void)_confirmFalsePositiveForNode:(FLEXingElementMapNode *)node;
- (nullable FLEXingAdCase *)_recordCaseForRule:(FLEXingRule *)rule
                                          view:(UIView *)view
                                  verification:(FLEXingAdVerificationReport *)report;

@end

@implementation FLEXingSmartCenterController

- (instancetype)initWithView:(UIView *)view bundleID:(NSString *)bundleID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _targetView = view;
        _bundleID = [bundleID copy] ?: @"";
        _loading = YES;
        _mapRows = @[];
        _expandedViews = [NSMutableSet set];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"智能识别中心";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 62.0;
    self.behaviorScanItem = [[UIBarButtonItem alloc] initWithTitle:@"深度扫描"
        style:UIBarButtonItemStylePlain target:self action:@selector(_startBehaviorObservation)];
    self.navigationItem.rightBarButtonItem = self.behaviorScanItem;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidChange)
                                                 name:FLEXingRuleStoreDidReloadNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_rulesDidChange)
                                                 name:FLEXingRulesChangedNotification
                                               object:nil];
    // 网络规则变化（FLEX 面板添加 / 开关 / 管理端同步）时刷新网络分区。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_networkDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];

    [self _reloadNetworkSnapshot];
    [self _startBuild];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.pageDismissed = NO;
    [self _reloadNetworkSnapshot];
    [self _startNetworkTimer];
    if (self.isViewLoaded && self.tableView.numberOfSections > FLEXingSmartCenterSectionNetwork) {
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:FLEXingSmartCenterSectionNetwork]
                      withRowAnimation:UITableViewRowAnimationNone];
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self _stopNetworkTimer];
    if (self.isMovingFromParentViewController || self.isBeingDismissed ||
        self.navigationController.isBeingDismissed) {
        self.pageDismissed = YES;
        [self.behaviorSession stop];
    }
}

- (void)_startNetworkTimer {
    if (self.networkTimer) return;
    __weak typeof(self) weakSelf = self;
    self.networkTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.pageDismissed) {
            [timer invalidate];
            return;
        }
        [self _networkDidChange:nil];
    }];
}

- (void)_stopNetworkTimer {
    [self.networkTimer invalidate];
    self.networkTimer = nil;
}

- (NSString *)_networkFingerprintForEntries:(NSArray<FLEXingNetworkProbeEntry *> *)entries
                                      rules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSMutableString *fp = [NSMutableString stringWithFormat:@"%lu|", (unsigned long)entries.count];
    NSUInteger limit = MIN(entries.count, (NSUInteger)8);
    for (NSUInteger i = 0; i < limit; i++) {
        FLEXingNetworkProbeEntry *entry = entries[i];
        [fp appendFormat:@"%@:%lu:%ld|", entry.host, (unsigned long)entry.count, (long)entry.lastSeenAt];
    }
    [fp appendFormat:@"#%lu|", (unsigned long)rules.count];
    for (FLEXingNetworkRule *rule in rules) {
        [fp appendFormat:@"%@:%d:%d|", [rule dedupeKey], rule.enabled ? 1 : 0, rule.action];
    }
    return fp;
}

- (void)_reloadNetworkSnapshot {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    self.networkRules = [store effectiveRulesForBundle:bundle] ?: @[];
    self.networkEntries = [FLEXingNetworkProbe entries] ?: @[];
    self.networkFingerprint = [self _networkFingerprintForEntries:self.networkEntries rules:self.networkRules];
}

- (void)_networkDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self _networkDidChange:nil]; });
        return;
    }
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    NSArray<FLEXingNetworkRule *> *rules = [store effectiveRulesForBundle:bundle] ?: @[];
    NSArray<FLEXingNetworkProbeEntry *> *entries = [FLEXingNetworkProbe entries] ?: @[];
    NSString *fingerprint = [self _networkFingerprintForEntries:entries rules:rules];
    if ([fingerprint isEqualToString:self.networkFingerprint]) return;
    self.networkRules = rules;
    self.networkEntries = entries;
    self.networkFingerprint = fingerprint;
    if (!self.isViewLoaded || !self.view.window) return;
    if (self.loading || !self.report) return;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:FLEXingSmartCenterSectionNetwork]
                  withRowAnimation:UITableViewRowAnimationNone];
}

- (void)_startBehaviorObservation {
    if (self.behaviorSession.active) {
        [self.behaviorSession stop];
        self.behaviorScanItem.title = @"深度扫描";
        return;
    }
    self.pageDismissed = NO;
    FLEXingNavigationObservationSession *session =
        [[FLEXingNavigationObservationSession alloc] initWithDuration:45.0];
    self.behaviorSession = session;
    self.behaviorScanItem.title = @"停止观察";
    self.behaviorScanItem.enabled = NO;
    __weak typeof(self) weakSelf = self;
    [session startWithSampleInterval:0.5 tick:^(FLEXingNavigationObservationSession *running) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.pageDismissed) { [running stop]; return; }
        self.behaviorScanItem.title = [NSString stringWithFormat:@"观察 %ld/90", (long)running.sampleCount];
        if (running.sampleCount % 4 == 0) {
            self.navigationItem.prompt = [NSString stringWithFormat:
                @"行为观察：%ld 轮 · %ld 个宿主页面 · %ld 种视图指纹",
                (long)running.sampleCount, (long)running.observedHostPageCount,
                (long)running.observedFingerprintCount];
        }
    } completion:^(FLEXingNavigationObservationSession *finished) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.behaviorScanItem.title = @"深度扫描";
        self.behaviorScanItem.enabled = YES;
        self.navigationItem.prompt = [finished summaryText];
        if (self.pageDismissed) return;
        [self _startBuild];
    }];
    self.behaviorScanItem.enabled = YES;
}

- (void)dealloc {
    [self.networkTimer invalidate];
    self.networkTimer = nil;
    [self.behaviorSession stop];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// ─── 构建 / 刷新 ─────────────────────────────────────────────────────────────

- (void)_startBuild {
    self.loading = YES;
    __weak typeof(self) weakSelf = self;
    // 报告构建会遍历 UIView / CALayer、读取列表 dataSource / delegate，并通过 KVC
    // 调用宿主 getter，整条链必须主线程隔离。后台访问会与宿主布局 / cell 复用竞态，
    // 在部分 App 中直接闪退。延到下一轮主 RunLoop，先让 loading 页面完成首帧绘制。
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingSmartReport *report =
            [FLEXingSmartReportBuilder buildReportForView:strongSelf.targetView
                                                 bundleID:strongSelf.bundleID
                                          behaviorSession:strongSelf.behaviorSession];
        strongSelf.report = report;
        strongSelf.loading = NO;
        [strongSelf _rebuildMapRows];
        [strongSelf _reloadReusableCase];
        [strongSelf.tableView reloadData];
    });
}

- (void)_rulesDidChange {
    // 规则热重载后只刷新联动标识与 SDK 集成信息，不重建整棵地图。
    NSString *bundleID = self.bundleID;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary<NSString *, FLEXingRule *> *rulesByKey =
            [FLEXingRuleLookup rulesByDeduplicationKeyForBundle:bundleID];
        NSArray<FLEXingSDKPresence *> *presences =
            [FLEXingAdSDKPresets detectPresencesForBundle:bundleID];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.report) return;
            strongSelf.report.rulesByKey = rulesByKey;
            strongSelf.report.sdkPresences = presences;
            [strongSelf _refreshLinkageWithRules:rulesByKey];
            [strongSelf _rebuildMapRows];
            [strongSelf.tableView reloadData];
        });
    });
}

- (void)_refreshLinkageWithRules:(NSDictionary<NSString *, FLEXingRule *> *)rulesByKey {
    FLEXingElementScorer *scorer = [FLEXingElementScorer sharedScorer];

    NSMutableArray<FLEXingElementMapNode *> *nodes = [NSMutableArray array];
    [nodes addObjectsFromArray:self.report.ancestorNodes];
    [self _collectNodes:self.report.descendantRoots into:nodes];

    for (FLEXingElementMapNode *node in nodes) {
        UIView *view = node.view;
        if (!view) continue;
        NSString *key = [scorer deduplicationKeyForView:view bundleID:self.bundleID];
        FLEXingRule *rule = key.length > 0 ? rulesByKey[key] : nil;
        if (rule && ![[FLEXingViewEngine sharedEngine] rule:rule matchesView:view]) rule = nil;
        if (!rule) {
            NSString *classKey = [NSString stringWithFormat:@"%@|L2:%@",
                                  self.bundleID, NSStringFromClass(view.class) ?: @""];
            rule = rulesByKey[classKey];
        }
        if (!rule) {
            NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@",
                               self.bundleID, NSStringFromClass(view.class)];
            rule = rulesByKey[l3Key];
        }
        node.hasRule = (rule != nil);
        node.ruleUUID = rule.ruleUUID;
        node.ruleEnabled = rule.enabled;
        node.ruleActionText = rule ? [self _actionTextForRule:rule] : nil;
    }

    for (FLEXingMethodCandidate *candidate in self.report.methodCandidates) {
        FLEXingRule *probe = [FLEXingRule newLocalRuleForBundle:self.bundleID];
        probe.layer = FLEXingRuleLayerL1;
        probe.className = candidate.className;
        probe.selector = candidate.selector;
        probe.isClassMethod = candidate.isClassMethod;
        FLEXingRule *rule = probe.deduplicationKey.length > 0
            ? rulesByKey[probe.deduplicationKey] : nil;
        candidate.hasRule = (rule != nil);
        candidate.ruleEnabled = rule.enabled;
        candidate.ruleUUID = rule.ruleUUID;
    }
}

- (void)_collectNodes:(NSArray<FLEXingElementMapNode *> *)nodes
                 into:(NSMutableArray<FLEXingElementMapNode *> *)result {
    for (FLEXingElementMapNode *node in nodes) {
        [result addObject:node];
        [self _collectNodes:node.children into:result];
    }
}

- (NSString *)_actionTextForRule:(FLEXingRule *)rule {
    switch (rule.action) {
        case FLEXingRuleActionHidden:              return @"隐藏";
        case FLEXingRuleActionAlphaZero:           return @"透明";
        case FLEXingRuleActionDisableInteraction:  return @"禁用交互";
        case FLEXingRuleActionRemoveFromSuperview: return @"从父级移除";
        case FLEXingRuleActionPersistentHidden:    return @"持久隐藏";
        case FLEXingRuleActionReclaimConstraints:  return @"回收约束";
        case FLEXingRuleActionReclaimFrame:        return @"回收 frame";
        case FLEXingRuleActionReturnValue:         return @"返回值";
        case FLEXingRuleActionSetArgument:         return @"修改参数";
        case FLEXingRuleActionSkip:                return @"跳过调用";
        case FLEXingRuleActionFilterAdItems:       return @"过滤广告条目";
        case FLEXingRuleActionAutoCleanAdSubviews: return @"自动清扫";
        case FLEXingRuleActionBlockAdHosts:        return @"域名拦截";
        case FLEXingRuleActionHideWebAd:           return @"网页广告隐藏";
        default:                                   return @"处理";
    }
}

// ─── 地图行 ──────────────────────────────────────────────────────────────────

- (void)_rebuildMapRows {
    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    FLEXingSmartReport *report = self.report;
    if (!report) {
        self.mapRows = rows;
        return;
    }

    NSArray<FLEXingElementMapNode *> *ancestors = report.ancestorNodes;
    for (NSUInteger i = 0; i < ancestors.count; i++) {
        [rows addObject:@{@"node": ancestors[i], @"indent": @(i)}];
    }
    if (ancestors.count == 0 && report.targetNode) {
        [rows addObject:@{@"node": report.targetNode, @"indent": @(0)}];
    }

    NSInteger childIndent = MAX(1, (NSInteger)ancestors.count);
    [self _appendNodes:report.descendantRoots indent:childIndent rows:rows];

    if (rows.count > 150) {
        NSArray *prefix = [rows subarrayWithRange:NSMakeRange(0, 150)];
        NSMutableArray *trimmed = [prefix mutableCopy];
        [trimmed addObject:@{@"capped": @YES}];
        self.mapRows = trimmed;
        return;
    }
    self.mapRows = rows;
}

- (void)_appendNodes:(NSArray<FLEXingElementMapNode *> *)nodes
              indent:(NSInteger)indent
                rows:(NSMutableArray<NSDictionary<NSString *, id> *> *)rows {
    if (rows.count > 150) return;
    for (FLEXingElementMapNode *node in nodes) {
        [rows addObject:@{@"node": node, @"indent": @(indent)}];
        if (node.children.count == 0) continue;
        UIView *view = node.view;
        if (!view) continue;
        NSValue *key = [NSValue valueWithNonretainedObject:view];
        if ([self.expandedViews containsObject:key]) {
            [self _appendNodes:node.children indent:indent + 1 rows:rows];
        }
    }
}

- (BOOL)_isExpandedNode:(FLEXingElementMapNode *)node {
    UIView *view = node.view;
    if (!view) return NO;
    return [self.expandedViews containsObject:[NSValue valueWithNonretainedObject:view]];
}

// ─── 案例库（§7.4）：验证后落盘 + 同版本复用 ──────────────────────────────

- (NSString *)_currentAppVersion {
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"];
    return version.length > 0 ? version : @"";
}

- (NSString *)_currentIOSVersion {
    return UIDevice.currentDevice.systemVersion ?: @"";
}

/// 从策略等级 / 动作推断广告场景；推不出来就返回 None，由调用方决定是否放弃复用。
- (FLEXingAdType)_adTypeForRank:(FLEXingAdStrategyRank)rank
                         action:(FLEXingRuleAction)action {
    switch (rank) {
        case FLEXingAdStrategyRankS0:
        case FLEXingAdStrategyRankS1:
        case FLEXingAdStrategyRankS2:
        case FLEXingAdStrategyRankS3:
        case FLEXingAdStrategyRankS4:
            return FLEXingAdTypeLaunch;
        case FLEXingAdStrategyRankF0:
        case FLEXingAdStrategyRankF1:
        case FLEXingAdStrategyRankF2:
        case FLEXingAdStrategyRankF3:
        case FLEXingAdStrategyRankF4:
        case FLEXingAdStrategyRankF5:
        case FLEXingAdStrategyRankF6:
            return FLEXingAdTypeFeed;
        default:
            break;
    }
    if (action == FLEXingRuleActionInvokeAdFinish) return FLEXingAdTypeLaunch;
    if (action == FLEXingRuleActionSkipAdInsertion ||
        action == FLEXingRuleActionCollapseAdCell) return FLEXingAdTypeFeed;
    return FLEXingAdTypeNone;
}

/// 报告级场景推断：只认明确识别出的启动控制对象 / 信息流容器，不猜测。
- (FLEXingAdType)_reportAdType {
    if (self.report.launchControlObjectClassName.length > 0) return FLEXingAdTypeLaunch;
    NSString *container = self.report.containerTypeText;
    if (container.length > 0 && ![container isEqualToString:@"未识别"]) return FLEXingAdTypeFeed;
    return FLEXingAdTypeNone;
}

/// 按 §7.4 查同 bundle + 同场景 + 同版本 + 验证通过的案例。
- (void)_reloadReusableCase {
    self.reusableCase = nil;
    if (!self.report || self.bundleID.length == 0) return;

    FLEXingAdType adType = [self _reportAdType];
    if (adType == FLEXingAdTypeNone) return;

    NSString *appVersion = [self _currentAppVersion];
    NSString *iosVersion = [self _currentIOSVersion];
    NSMutableArray<NSString *> *anchors = [NSMutableArray array];

    // 规则可能挂在选中视图本身，也可能挂在某个父容器/控制对象上；逐个作为
    // modelClassName 锚点查询，任一命中即复用（版本等其余维度仍严格匹配）。
    UIView *view = self.report.targetView;
    NSInteger depth = 0;
    while (view && depth < 8) {
        NSString *name = NSStringFromClass(view.class);
        if (name.length > 0 && ![anchors containsObject:name]) [anchors addObject:name];
        view = view.superview;
        depth++;
    }
    if (self.report.launchControlObjectClassName.length > 0) {
        [anchors addObject:self.report.launchControlObjectClassName];
    }

    FLEXingAdCaseStore *store = [FLEXingAdCaseStore sharedStore];
    for (NSString *anchor in anchors) {
        FLEXingAdCase *adCase = [store reusableCaseForBundle:self.bundleID
                                                      adType:adType
                                              modelClassName:anchor
                                                  appVersion:appVersion
                                                  iosVersion:iosVersion];
        if (adCase) {
            self.reusableCase = adCase;
            return;
        }
    }
}

- (nullable NSString *)_sdkKeyForRule:(FLEXingRule *)rule view:(UIView *)view {
    NSString *className = rule.className ?: (view ? NSStringFromClass(view.class) : nil);
    if (className.length == 0) return nil;
    for (FLEXingSDKPresence *presence in self.report.sdkPresences) {
        if (!presence.isIntegrated) continue;
        if ([presence.matchedClasses containsObject:className]) return presence.sdkKey;
    }
    return nil;
}

/// 验证结束后写入 / 更新案例。写入案例库不会发规则变更通知，也不影响验证结论。
- (nullable FLEXingAdCase *)_recordCaseForRule:(FLEXingRule *)rule
                                          view:(UIView *)view
                                  verification:(FLEXingAdVerificationReport *)report {
    if (!rule || !report) return nil;

    FLEXingAdCaseStore *store = [FLEXingAdCaseStore sharedStore];
    FLEXingAdCase *adCase = nil;
    for (FLEXingAdCase *existing in [store allCases]) {
        if (rule.ruleUUID.length > 0 &&
            [existing.strategyRuleUUID isEqualToString:rule.ruleUUID]) {
            adCase = existing;
            break;
        }
    }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!adCase) {
        adCase = [FLEXingAdCase newCaseForBundle:self.bundleID];
        adCase.createdAt = now;
    }

    adCase.strategyRuleUUID = rule.ruleUUID;
    adCase.appVersion = [self _currentAppVersion];
    adCase.iosVersion = [self _currentIOSVersion];
    adCase.sdkKey = [self _sdkKeyForRule:rule view:view];
    adCase.adType = [self _adTypeForRank:rule.strategyRank action:rule.action];
    if (adCase.adType == FLEXingAdTypeNone) adCase.adType = [self _reportAdType];
    adCase.viewClassName = view ? NSStringFromClass(view.class) : nil;
    adCase.modelClassName = rule.className ?: adCase.viewClassName;
    adCase.adMarkerKeys = rule.adFilterKeys;
    adCase.insertionSelector = rule.action == FLEXingRuleActionSkipAdInsertion
        ? rule.selector : nil;
    adCase.strategyRank = rule.strategyRank;
    adCase.strategyAction = rule.action;
    adCase.strategySelector = rule.selector;
    adCase.detectionConfidence = rule.detectionConfidence;
    adCase.executionSafety = rule.executionSafety;
    adCase.verificationResult = report.overallResult;
    adCase.lastVerifiedAt = now;

    if (report.overallResult == FLEXingAdVerificationResultFail ||
        report.overallResult == FLEXingAdVerificationResultCrashed) {
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        for (FLEXingAdVerificationItem *item in report.items) {
            if (item.result == FLEXingAdVerificationResultFail ||
                item.result == FLEXingAdVerificationResultCrashed) {
                [failures addObject:[NSString stringWithFormat:@"%@：%@",
                                     item.title, item.detailText ?: @""]];
            }
        }
        adCase.failureReason = failures.count > 0
            ? [failures componentsJoinedByString:@"；"] : @"验证未通过";
    } else {
        adCase.failureReason = nil;
    }

    NSError *error = nil;
    if (![store saveCase:adCase error:&error]) {
        NSLog(@"[FlexPatch] 案例库写入失败：%@", error.localizedDescription ?: @"未知错误");
        return nil;
    }
    return adCase;
}

/// 案例复用只针对视图层动作：它们只依赖类名，不需要重新推导 typeEncoding/参数。
- (BOOL)_canDraftFromReusableCase:(FLEXingAdCase *)adCase {
    if (adCase.viewClassName.length == 0 && adCase.modelClassName.length == 0) return NO;
    switch (adCase.strategyAction) {
        case FLEXingRuleActionHidden:
        case FLEXingRuleActionAlphaZero:
        case FLEXingRuleActionDisableInteraction:
        case FLEXingRuleActionRemoveFromSuperview:
        case FLEXingRuleActionPersistentHidden:
        case FLEXingRuleActionCollapseAdCell:
            return YES;
        default:
            return NO;
    }
}

- (void)_presentReusableCase:(FLEXingAdCase *)adCase {
    if (!adCase) return;

    NSString *details = [NSString stringWithFormat:
        @"场景：%@ · 策略：%@\n动作：%@\n置信度：%ld / 100\nApp %@ · iOS %@\n最近验证：%@",
        FLEXingAdTypeDisplayName(adCase.adType),
        FLEXingAdStrategyRankShortName(adCase.strategyRank),
        FLEXingRuleActionDisplayName(adCase.strategyAction),
        (long)adCase.detectionConfidence,
        adCase.appVersion.length > 0 ? adCase.appVersion : @"未知",
        adCase.iosVersion.length > 0 ? adCase.iosVersion : @"未知",
        FLEXingAdVerificationResultDisplayName(adCase.verificationResult)];

    if (![self _canDraftFromReusableCase:adCase]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"历史案例（已验证通过）"
                             message:[details stringByAppendingString:
                                 @"\n\n该动作属于方法层，复用前需要在「方法候选」里重新确认签名，"
                                 @"因此这里只展示、不自动生成草稿。"]
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                   style:UIAlertActionStyleCancel
                                                 handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"复用历史案例？"
                         message:[details stringByAppendingString:
                             @"\n\n将按此案例生成一条「禁用」状态的类级规则草稿，"
                             @"可能作用于同类元素；请核对后再到规则列表手动启用。"]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"生成草稿" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf _saveDraftFromReusableCase:adCase];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_saveDraftFromReusableCase:(FLEXingAdCase *)adCase {
    FLEXingRule *rule = [FLEXingRule newLocalRuleForBundle:self.bundleID];
    rule.layer = FLEXingRuleLayerL2;
    rule.action = adCase.strategyAction;
    rule.className = adCase.modelClassName.length > 0
        ? adCase.modelClassName : adCase.viewClassName;
    rule.selector = adCase.strategySelector;
    if (rule.action == FLEXingRuleActionPersistentHidden && rule.selector.length == 0) {
        rule.selector = @"layoutSubviews";
    }
    rule.strategyRank = adCase.strategyRank;
    rule.adType = adCase.adType;
    rule.detectionConfidence = adCase.detectionConfidence;
    rule.executionSafety = adCase.executionSafety == FLEXingAdExecutionSafetyBlocked
        ? FLEXingAdExecutionSafetyConditional : adCase.executionSafety;
    rule.verificationResult = adCase.verificationResult;
    rule.caseID = adCase.caseID;
    rule.recoverable = YES;
    rule.enabled = NO;
    rule.name = [NSString stringWithFormat:@"复用案例 %@ · %@",
                 FLEXingAdStrategyRankShortName(adCase.strategyRank),
                 FLEXingRuleActionDisplayName(adCase.strategyAction)];

    NSString *message = nil;
    NSString *validation = [rule validationError];
    if (validation.length > 0) {
        message = [NSString stringWithFormat:@"案例无法生成规则：%@", validation];
    } else {
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        message = ok
            ? @"已生成「禁用」状态的规则草稿；请到规则列表核对后手动启用。"
            : [NSString stringWithFormat:@"保存失败：%@", error.localizedDescription ?: @"未知错误"];
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"案例复用"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
    // 来自上一个 alert 的动作回调，等其完全收起再弹结果。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

// ─── 表格数据源 ─────────────────────────────────────────────────────────

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return FLEXingSmartCenterSectionCount;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case FLEXingSmartCenterSectionOverview: return @"概览";
        case FLEXingSmartCenterSectionMap:      return @"元素地图（父链 → 当前 → 子树）";
        case FLEXingSmartCenterSectionControlChain:
            return self.report.controlChainCandidates.count > 0
                ? @"广告控制链（控件 → Target → Action）" : nil;
        case FLEXingSmartCenterSectionMethods:  return @"方法候选";
        case FLEXingSmartCenterSectionGlobalClasses: return @"全局类";
        case FLEXingSmartCenterSectionSDK:      return [self _integratedPresences].count > 0 ? @"广告 SDK" : nil;
        case FLEXingSmartCenterSectionNetwork:
            if (self.loading || !self.report) return nil;
            return [NSString stringWithFormat:@"网络活动（探测 %lu · 生效规则 %lu）",
                    (unsigned long)self.networkEntries.count,
                    (unsigned long)self.networkRules.count];
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == FLEXingSmartCenterSectionMap && self.report) {
        return @"点击行可为该元素添加规则；右侧 ⓘ 展开 / 折叠子节点。";
    }
    if (section == FLEXingSmartCenterSectionControlChain && self.report.controlChainCandidates.count > 0) {
        return @"只读枚举 UIControl 的 target/action，不模拟点击、不执行方法。选择候选后可将控件交给规则编辑器进一步确认。";
    }
    if (section == FLEXingSmartCenterSectionMethods && self.report) {
        return [NSString stringWithFormat:
            @"按相关度排序，只展示前 8 条；「查看全部」是同一份完整候选（共 %lu 条），前 8 条排在最前。",
            (unsigned long)self.report.methodCandidates.count];
    }
    if (section == FLEXingSmartCenterSectionNetwork) {
        return @"实时监控当前 App 的网络侧（DNS 解析 + NSURLSession / NSURLConnection 请求，1.5 秒自动刷新），只保存在本进程内存，不写盘、不上传。点域名可一键添加拦截 / 允许规则（默认仅当前 App 生效）；在完整页面里可查看 URL 样本并独立开关每条规则。";
    }
    return nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.loading) return section == 0 ? 1 : 0;
    FLEXingSmartReport *report = self.report;
    if (!report) return section == 0 ? 1 : 0;

    switch (section) {
        case FLEXingSmartCenterSectionOverview:
            return 5 + (self.reusableCase ? 1 : 0);
        case FLEXingSmartCenterSectionMap:
            return self.mapRows.count > 0 ? (NSInteger)self.mapRows.count : 1;
        case FLEXingSmartCenterSectionControlChain:
            return (NSInteger)report.controlChainCandidates.count;
        case FLEXingSmartCenterSectionMethods:
            return (NSInteger)MIN((NSUInteger)8, report.methodCandidates.count) + 1;
        case FLEXingSmartCenterSectionGlobalClasses:
            return 1;
        case FLEXingSmartCenterSectionSDK: {
            return (NSInteger)[self _integratedPresences].count;
        }
        case FLEXingSmartCenterSectionNetwork:
            return 1 + (self.networkEntries.count > 0 ? (NSInteger)MIN((NSUInteger)8, self.networkEntries.count) : 1);
        default:
            return 0;
    }
}

- (NSArray<FLEXingSDKPresence *> *)_integratedPresences {
    NSMutableArray<FLEXingSDKPresence *> *result = [NSMutableArray array];
    for (FLEXingSDKPresence *presence in self.report.sdkPresences) {
        if (presence.isIntegrated) [result addObject:presence];
    }
    return result;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                   reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.numberOfLines =
        (indexPath.section == FLEXingSmartCenterSectionOverview && indexPath.row == 5 && self.reusableCase) ? 0 : 3;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.textLabel.textColor = UIColor.labelColor;

    if (self.loading) {
        cell.textLabel.text = @"正在识别当前元素…";
        cell.detailTextLabel.text = @"构建父链、子树关键点、方法候选与 SDK 集成情况";
        return cell;
    }
    if (!self.report) {
        cell.textLabel.text = @"无法分析当前元素";
        cell.detailTextLabel.text = @"视图可能已释放，请重新选择一个元素";
        return cell;
    }

    switch (indexPath.section) {
        case FLEXingSmartCenterSectionOverview:
            [self _configureOverviewCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionMap:
            [self _configureMapCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionControlChain:
            [self _configureControlChainCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionMethods:
            [self _configureMethodCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionGlobalClasses:
            [self _configureGlobalClassCell:cell];
            break;
        case FLEXingSmartCenterSectionSDK:
            [self _configureSDKCell:cell row:indexPath.row];
            break;
        case FLEXingSmartCenterSectionNetwork:
            [self _configureNetworkCell:cell row:indexPath.row];
            break;
        default:
            break;
    }
    return cell;
}

- (void)_configureOverviewCell:(UITableViewCell *)cell row:(NSInteger)row {
    FLEXingSmartReport *report = self.report;
    UIView *view = report.targetView;
    if (!view) {
        cell.textLabel.text = @"目标视图已释放";
        cell.detailTextLabel.text = @"无法继续分析";
        return;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (row == 0) {
        cell.textLabel.text = NSStringFromClass(view.class);
        cell.detailTextLabel.text = [NSString stringWithFormat:@"父级：%@ · %.0f×%.0f",
                                     view.superview ? NSStringFromClass(view.superview.class) : @"（窗口）",
                                     CGRectGetWidth(view.bounds), CGRectGetHeight(view.bounds)];
    } else if (row == 1) {
        FLEXingElementScore *score = report.selfScore;
        NSString *reason = score.reasons.firstObject;
        cell.textLabel.text = [NSString stringWithFormat:@"自身评分：%.0f / 100%@%@",
                               score.totalScore, score.isProtected ? @"（系统保护）" : @"",
                               score.behaviorEvidenceCollected ? @" · 含深度扫描行为证据" : @""];
        cell.detailTextLabel.text = reason.length > 0 ? reason
            : @"按结构 / 行为 / 语义 / 交互 / 历史多维证据综合评分";
    } else if (row == 2) {
        FLEXingSiblingRelation *relation = report.siblingRelation;
        cell.textLabel.text = @"兄弟关系";
        cell.detailTextLabel.text = relation.sameClassHideAffectsSiblings
            ? relation.summaryText
            : @"父级内没有同类兄弟，按类隐藏不会误伤其它元素";
    } else if (row == 3) {
        FLEXingRule *rule = [self _targetRule];
        if (rule) {
            cell.textLabel.text = [NSString stringWithFormat:@"已有规则：%@（%@）",
                                   rule.name ?: @"规则", rule.enabled ? @"启用中" : @"已停用"];
            cell.detailTextLabel.text = @"点此查看 / 编辑已有规则";
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = @"规则：尚未添加";
            cell.detailTextLabel.text = @"可从下方元素地图或动态方法候选生成规则";
        }
    } else if (row == 4) {
        cell.textLabel.text = [NSString stringWithFormat:@"关键点：%lu 个",
                               (unsigned long)[report keyPointCount]];
        NSInteger integrated = (NSInteger)[self _integratedPresences].count;
        cell.detailTextLabel.text = integrated > 0
            ? [NSString stringWithFormat:@"检测到 %ld 个已集成广告 SDK；可查看运行时方法候选", (long)integrated]
            : @"未检测到已知 SDK 类指纹；仍可通过运行时方法候选发现广告控件";
    } else if (row == 5 && self.reusableCase) {
        FLEXingAdCase *adCase = self.reusableCase;
        cell.textLabel.text = [NSString stringWithFormat:
            @"历史案例（已验证通过）：%@ %@",
            FLEXingAdStrategyRankShortName(adCase.strategyRank),
            FLEXingRuleActionDisplayName(adCase.strategyAction)];
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"%@ · 置信度 %ld · iOS %@ / App %@ · 点此按案例生成禁用草稿",
            FLEXingAdTypeDisplayName(adCase.adType),
            (long)adCase.detectionConfidence,
            adCase.iosVersion.length > 0 ? adCase.iosVersion : @"未知",
            adCase.appVersion.length > 0 ? adCase.appVersion : @"未知"];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
}

- (FLEXingRule *)_targetRule {
    UIView *view = self.report.targetView;
    if (!view) return nil;
    FLEXingRule *rule = [FLEXingRuleLookup ruleForView:view bundleID:self.bundleID];
    if (rule) return rule;
    NSString *l3Key = [NSString stringWithFormat:@"%@|L3:%@", self.bundleID,
                       NSStringFromClass(view.class) ?: @""];
    return self.report.rulesByKey[l3Key];
}

- (void)_configureMapCell:(UITableViewCell *)cell row:(NSInteger)row {
    if (row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)row];
    if ([entry[@"capped"] boolValue]) {
        cell.textLabel.text = @"地图较大，仅显示前 150 个节点";
        cell.detailTextLabel.text = @"可回到 FLEX 中逐个选中子元素再打开智能识别中心";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return;
    }

    FLEXingElementMapNode *node = entry[@"node"];
    NSInteger indent = [entry[@"indent"] integerValue];
    cell.indentationLevel = MIN(indent, 10);
    cell.indentationWidth = 10.0;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    UIView *view = node.view;
    if (!view) {
        cell.textLabel.text = @"（已释放）";
        cell.detailTextLabel.text = @"视图已释放，无法再操作";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return;
    }

    NSString *icon = @"⚪";
    if (node.relation == FLEXingElementMapRelationSelf) {
        icon = @"📍";
    } else if (node.relation == FLEXingElementMapRelationAncestor) {
        icon = @"↑";
    } else if (node.protectedElement) {
        icon = @"🔒";
    } else if (node.score >= 70) {
        icon = @"🔴";
    } else if (node.score >= 40) {
        icon = @"🟠";
    }

    NSString *scoreText = node.score > 0 ? [NSString stringWithFormat:@" %.0f", node.score] : @"";
    NSString *ruleTag = @"";
    if (node.hasRule) {
        ruleTag = node.ruleEnabled
            ? [NSString stringWithFormat:@"  ✅已添加·%@", node.ruleActionText ?: @"规则"]
            : @"  ⚠️已添加（已停用）";
    }
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %@%@%@",
                           icon, NSStringFromClass(view.class), scoreText, ruleTag];
    cell.textLabel.textColor = node.hasRule ? UIColor.secondaryLabelColor : UIColor.labelColor;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (node.relation == FLEXingElementMapRelationAncestor) [parts addObject:@"父级"];
    if (node.relation == FLEXingElementMapRelationSelf) [parts addObject:@"当前"];
    if (node.roleText.length > 0) [parts addObject:node.roleText];
    if (node.recommendationText.length > 0) [parts addObject:node.recommendationText];
    if (node.sdkName.length > 0) [parts addObject:[NSString stringWithFormat:@"SDK:%@", node.sdkName]];
    if (node.interactionSummary.length > 0) [parts addObject:node.interactionSummary];
    NSString *reason = node.reasons.firstObject;
    if (reason.length > 0) [parts addObject:reason];
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];

    cell.accessoryType = node.children.count > 0
        ? UITableViewCellAccessoryDetailButton
        : UITableViewCellAccessoryDisclosureIndicator;
}

- (void)_configureControlChainCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<FLEXingAdControlChainCandidate *> *items = self.report.controlChainCandidates ?: @[];
    if (row < 0 || (NSUInteger)row >= items.count) return;
    FLEXingAdControlChainCandidate *candidate = items[(NSUInteger)row];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ · %.0f分%@",
        candidate.title, candidate.score, candidate.strongSignal ? @" · 强线索" : @""];
    NSString *hint = candidate.readOnlyEvidence
        ? @"只读证据，仅用于定位点击 / 取值入口，不送入规则编辑器"
        : (candidate.view ? @"点击后可将该控件送入规则编辑器" : @"控件已离开视图树");
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@\n%@\n%@",
        candidate.chainSummary, candidate.reason, hint];
    cell.accessoryType = candidate.view ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    cell.selectionStyle = candidate.view ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
}

- (void)_configureMethodCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<FLEXingMethodCandidate *> *candidates = self.report.methodCandidates;
    NSInteger shown = (NSInteger)MIN((NSUInteger)8, candidates.count);

    if (row >= shown) {
        cell.textLabel.text = [NSString stringWithFormat:
            @"查看全部方法候选（%lu 条）…", (unsigned long)candidates.count];
        cell.detailTextLabel.text = @"与上方同源同序，前 8 条排在最前 · 支持批量选择添加";
        cell.textLabel.textColor = UIColor.linkColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return;
    }

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)row];
    NSString *badge = candidate.score >= 70 ? @"🔴" : (candidate.score >= 40 ? @"🟠" : @"⚪");
    NSString *ruleTag = candidate.hasRule
        ? (candidate.ruleEnabled ? @"  ✅已添加" : @"  ⚠️已停用")
        : @"";
    cell.textLabel.text = [NSString stringWithFormat:@"%@ %.0f · %@%@%@",
                           badge, candidate.score,
                           candidate.isClassMethod ? @"+" : @"-",
                           candidate.selector, ruleTag];
    cell.textLabel.textColor = candidate.hasRule ? UIColor.secondaryLabelColor : UIColor.labelColor;

    NSString *suggestion = [self _suggestionTextForCandidate:candidate];
    NSString *groupTag = candidate.groupTitle.length > 0
        ? [NSString stringWithFormat:@"[%@] ", candidate.groupTitle] : @"";
    NSString *element = candidate.bindingText.length > 0 ? candidate.bindingText : @"选中元素自身";
    NSString *effect = candidate.effectText.length > 0 ? candidate.effectText : @"用途未分类";
    NSString *control = candidate.controlText.length > 0 ? candidate.controlText : @"控制力未评估";
    // 三行：① 绑定到哪个元素、能干什么；② 控制力 + 建议动作；③ 类名 + 命中原因。
    cell.detailTextLabel.text = [NSString stringWithFormat:
        @"元素：%@ · 用途：%@\n控制力：%@ · %@\n%@%@ · %@",
        element, effect, control, suggestion, groupTag,
        candidate.ownerClassName ?: candidate.className,
        candidate.reasonText ?: @""];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (NSString *)_suggestionTextForCandidate:(FLEXingMethodCandidate *)candidate {
    if (candidate.suggestedAction == FLEXingRuleActionReturnValue) {
        return [candidate.returnTypeName isEqualToString:@"BOOL"]
            ? [NSString stringWithFormat:@"建议：返回值 %@",
               [candidate.suggestedValue boolValue] ? @"YES" : @"NO"]
            : @"建议：返回值 0";
    }
    if (candidate.suggestedAction == FLEXingRuleActionSetArgument) {
        return [NSString stringWithFormat:@"建议：强制参数 = %@",
                [candidate.suggestedValue boolValue] ? @"YES" : @"NO"];
    }
    if (candidate.suggestedAction == FLEXingRuleActionFilterAdItems) {
        return @"建议：过滤广告条目";
    }
    return @"建议：跳过调用";
}

- (void)_configureGlobalClassCell:(UITableViewCell *)cell {
    cell.textLabel.text = @"全局类深度扫描…";
    cell.detailTextLabel.text = @"主程序 / 内嵌 Framework / SDK 类指纹；不内置第三方 selector Hook 规则";
    cell.textLabel.textColor = UIColor.linkColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (void)_configureSDKCell:(UITableViewCell *)cell row:(NSInteger)row {
    NSArray<FLEXingSDKPresence *> *presences = [self _integratedPresences];
    if (row < 0 || (NSUInteger)row >= presences.count) return;

    FLEXingSDKPresence *presence = presences[(NSUInteger)row];
    NSString *title = [NSString stringWithFormat:@"%@（%@）",
                       presence.displayName, [presence confidenceText]];
    NSString *state = [NSString stringWithFormat:@"运行时命中 %ld 个类 · 不内置第三方 selector 规则 · 请查看方法候选",
                       (long)presence.classCount];
    cell.textLabel.text = title;
    cell.detailTextLabel.text = state;
    cell.textLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

// ─── 交互 ────────────────────────────────────────────────────────────────────

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != FLEXingSmartCenterSectionMap) return;
    if (indexPath.row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)indexPath.row];
    FLEXingElementMapNode *node = entry[@"node"];
    UIView *view = node.view;
    if (!view) return;

    NSValue *key = [NSValue valueWithNonretainedObject:view];
    if ([self.expandedViews containsObject:key]) {
        [self.expandedViews removeObject:key];
    } else {
        [self.expandedViews addObject:key];
    }
    [self _rebuildMapRows];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:FLEXingSmartCenterSectionMap]
                  withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (self.loading || !self.report) return;

    switch (indexPath.section) {
        case FLEXingSmartCenterSectionOverview: {
            if (indexPath.row == 3 && [self _targetRule]) {
                if (self.onRequestRuleList) self.onRequestRuleList();
            } else if (indexPath.row == 5 && self.reusableCase) {
                [self _presentReusableCase:self.reusableCase];
            }
            break;
        }
        case FLEXingSmartCenterSectionMap:
            [self _handleMapSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionControlChain:
            [self _handleControlChainSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionMethods:
            [self _handleMethodSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionGlobalClasses:
            if (self.onPresentGlobalClasses) self.onPresentGlobalClasses();
            break;
        case FLEXingSmartCenterSectionSDK:
            [self _handleSDKSelectionAtIndexPath:indexPath];
            break;
        case FLEXingSmartCenterSectionNetwork:
            [self _handleNetworkSelectionAtIndexPath:indexPath];
            break;
        default:
            break;
    }
}

- (void)_handleControlChainSelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row < 0 || (NSUInteger)indexPath.row >= self.report.controlChainCandidates.count) return;
    FLEXingAdControlChainCandidate *candidate = self.report.controlChainCandidates[(NSUInteger)indexPath.row];
    UIView *view = candidate.view;
    if (!view) return;
    if (candidate.readOnlyEvidence) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"列表点击链（只读）"
            message:[NSString stringWithFormat:@"%@\n\n%@", candidate.chainSummary, candidate.reason]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"控制链候选"
        message:[NSString stringWithFormat:@"%@\n\n%@\n\n%@\n\n该控件的实际行为尚未验证。是否交给规则编辑器进一步配置？",
            candidate.chainSummary, candidate.reason, candidate.title]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"打开规则编辑器" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.onQuickAdd) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.onQuickAdd(view);
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)_handleMapSelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.mapRows.count) return;
    NSDictionary *entry = self.mapRows[(NSUInteger)indexPath.row];
    if ([entry[@"capped"] boolValue]) return;

    FLEXingElementMapNode *node = entry[@"node"];
    UIView *view = node.view;
    if (!view) return;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:NSStringFromClass(view.class)
                         message:[NSString stringWithFormat:@"%@%@",
                                  node.roleText ?: @"",
                                  node.recommendationText.length > 0
                                      ? [NSString stringWithFormat:@" · %@", node.recommendationText]
                                      : @""]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"为此元素添加 / 修改规则…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 当前 action sheet 还没完全收起，立刻 present 会被 Bridge 的
        // “已有 presentedViewController” 守卫挡掉，表现为点了没反应。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (strongSelf.onQuickAdd) strongSelf.onQuickAdd(view);
        });
    }]];
    if (node.hasRule) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"查看已有规则…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf.onRequestRuleList) strongSelf.onRequestRuleList();
        }]];
        // 批次 3 新增：验证（只读观察，不执行任何新动作）。
        [sheet addAction:[UIAlertAction actionWithTitle:@"运行验证（§10.1，只读观察）…"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _verifyRuleForNode:node view:view];
        }]];
        // 批次 3 新增：一键撤销（仅 L2/L3，L1 规则仍走规则编辑器禁用流程）。
        [sheet addAction:[UIAlertAction actionWithTitle:@"撤销此规则（尝试恢复原状）…"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf _revertRuleForNode:node view:view];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"明确标记为误判（仅记录反馈）…"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf _confirmFalsePositiveForNode:node];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

// ─── 批次 3 新增：验证 + 一键撤销（§10.1 / §10.3），均不生成新规则 ──────────

- (nullable FLEXingRule *)_ruleForUUID:(NSString *)uuid {
    if (uuid.length == 0) return nil;
    for (FLEXingRule *r in self.report.rulesByKey.allValues) {
        if ([r.ruleUUID isEqualToString:uuid]) return r;
    }
    return nil;
}

- (void)_confirmFalsePositiveForNode:(FLEXingElementMapNode *)node {
    FLEXingRule *rule = [self _ruleForUUID:node.ruleUUID];
    NSString *key = rule.deduplicationKey;
    UIView *view = node.view;
    if (key.length == 0 && view) {
        key = [[FLEXingElementScorer sharedScorer]
            deduplicationKeyForView:view bundleID:self.bundleID ?: @""];
    }
    if (key.length == 0) return;
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:@"确认这是误判？"
                         message:@"只有在你确认该元素不是广告、而是正常业务内容时才记录。此反馈会降低同一定位规则的历史采纳率；不会自动删除或停用规则。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:@"确认误判" style:UIAlertActionStyleDestructive
                                              handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [[FLEXingRuleStore sharedStore]
            recordOutcomeForDeduplicationKey:key
                                    bundleID:strongSelf.bundleID
                                       event:FLEXingRuleOutcomeEventConfirmFalsePositive];
        UIAlertController *done = [UIAlertController
            alertControllerWithTitle:@"反馈已记录"
                             message:@"历史评分将在达到至少 2 条反馈样本后参与计算。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [done addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (strongSelf.presentedViewController == nil) {
                [strongSelf presentViewController:done animated:YES completion:nil];
            }
        });
    }]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.presentedViewController == nil) [self presentViewController:confirm animated:YES completion:nil];
    });
}

- (void)_verifyRuleForNode:(FLEXingElementMapNode *)node view:(UIView *)view {
    FLEXingRule *rule = [self _ruleForUUID:node.ruleUUID];
    if (!rule) return;
    FLEXingAdVerificationReport *report =
        [FLEXingAdVerification verifyRule:rule appliedToView:view bundleID:self.bundleID];

    // §7.4：验证结果写入案例库（独立文件，不发规则变更通知）；Pass 的案例
    // 之后可在同版本环境里直接复用。
    FLEXingAdCase *savedCase = [self _recordCaseForRule:rule view:view verification:report];
    [self _reloadReusableCase];
    [self.tableView reloadData];

    NSMutableString *message = [NSMutableString string];
    for (FLEXingAdVerificationItem *item in report.items) {
        [message appendFormat:@"%@：%@\n   %@\n\n",
         item.title, FLEXingAdVerificationResultDisplayName(item.result), item.detailText];
    }
    [message appendString:report.summaryText ?: @""];
    if (savedCase) {
        [message appendFormat:@"\n\n已写入案例库：%@ %@（%@）",
         FLEXingAdStrategyRankShortName(savedCase.strategyRank),
         FLEXingRuleActionDisplayName(savedCase.strategyAction),
         FLEXingAdVerificationResultDisplayName(savedCase.verificationResult)];
    } else {
        [message appendString:@"\n\n案例库写入失败（不影响本次验证结果）。"];
    }

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"验证结果：%@",
                                  FLEXingAdVerificationResultDisplayName(report.overallResult)]
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)_revertRuleForNode:(FLEXingElementMapNode *)node view:(UIView *)view {
    FLEXingRule *rule = [self _ruleForUUID:node.ruleUUID];
    if (!rule) return;

    if (rule.layer == FLEXingRuleLayerL1) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"该规则是方法层（L1）规则"
                             message:@"一键撤销目前仅支持视图层（L2/L3）规则；"
                                     @"请在规则编辑器中禁用这条规则。"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self presentViewController:alert animated:YES completion:nil];
        });
        return;
    }

    BOOL needsReboot = NO;
    BOOL ok = [[FLEXingViewEngine sharedEngine] revertRule:rule forView:view needsReboot:&needsReboot];

    NSString *message;
    if (!ok) {
        message = needsReboot
            ? @"该动作不可恢复（例如已从视图树移除），需要重启目标 App 才能看到原状。"
            : @"撤销未成功，规则可能并未真正生效。";
    } else {
        // 撤销成功后禁用规则，避免视图下次出现/下次热重载时再次被应用。
        rule.enabled = NO;
        NSError *error = nil;
        [[FLEXingRuleStore sharedStore] saveLocalRule:rule error:&error];
        message = needsReboot
            ? @"已撤销当前视图上的改动并停用该规则；部分效果可能需要重启目标 App 才能完全恢复。"
            : @"已撤销当前视图上的改动并停用该规则。";
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"撤销结果"
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentViewController:alert animated:YES completion:nil];
    });
}

/// 「查看全部方法候选」统一走这里：传的是 report.methodCandidates 原数组，
/// 不再重新分析一次，保证完整列表的前 8 条就是首页看到的那 8 条。
- (void)_presentAllMethodCandidates {
    NSArray<FLEXingMethodCandidate *> *all = self.report.methodCandidates ?: @[];
    if (all.count == 0) return;
    if (self.onPresentAllMethodCandidates) {
        self.onPresentAllMethodCandidates(all);
        return;
    }
    // 兼容未接新回调的旧调用方。
    if (self.onPresentMethodPicker && self.targetView) {
        self.onPresentMethodPicker(self.targetView);
    }
}

- (void)_handleMethodSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<FLEXingMethodCandidate *> *candidates = self.report.methodCandidates;
    NSInteger shown = (NSInteger)MIN((NSUInteger)8, candidates.count);
    if (indexPath.row >= shown) {
        [self _presentAllMethodCandidates];
        return;
    }

    FLEXingMethodCandidate *candidate = candidates[(NSUInteger)indexPath.row];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"%@%@",
                                  candidate.isClassMethod ? @"+" : @"-", candidate.selector]
                         message:candidate.reasonText
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:[self _suggestionTextForCandidate:candidate]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onCommitMethodCandidates) {
            strongSelf.onCommitMethodCandidates(@[candidate]);
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看全部方法候选…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [strongSelf _presentAllMethodCandidates];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_handleSDKSelectionAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<FLEXingSDKPresence *> *presences = [self _integratedPresences];
    if (indexPath.row < 0 || (NSUInteger)indexPath.row >= presences.count) return;

    FLEXingSDKPresence *presence = presences[(NSUInteger)indexPath.row];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:presence.displayName
                         message:[NSString stringWithFormat:@"%@ · 运行时命中 %ld 个类。插件只识别 SDK 集成，不内置该 SDK 的第三方 selector Hook 规则。",
                                  [presence confidenceText], (long)presence.classCount]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看动态方法候选…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onPresentAllMethodCandidates) {
            strongSelf.onPresentAllMethodCandidates(strongSelf.report.methodCandidates ?: @[]);
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"查看类与 Framework 详情…"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.onPresentGlobalClasses) strongSelf.onPresentGlobalClasses();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - 网络活动（当前 App 网络侧探测监控 + 快速加规则）

- (void)_configureNetworkCell:(UITableViewCell *)cell row:(NSInteger)row {
    if (row == 0) {
        NSUInteger enabled = 0;
        for (FLEXingNetworkRule *rule in self.networkRules) {
            if (rule.enabled) enabled += 1;
        }
        cell.textLabel.text = @"查看全部网络活动与规则";
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.detailTextLabel.numberOfLines = 2;
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"已探测 %lu 个域名 · 当前 App 生效网络规则 %lu 条（启用 %lu）\n可查看 URL 样本、逐条独立开关（仅影响当前 App）",
            (unsigned long)self.networkEntries.count,
            (unsigned long)self.networkRules.count,
            (unsigned long)enabled];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return;
    }
    if (self.networkEntries.count == 0) {
        cell.textLabel.text = @"还没有探测到网络活动";
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"在目标 App 里刷新页面 / 滚动内容触发网络请求后会自动出现";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return;
    }
    NSUInteger index = (NSUInteger)(row - 1);
    if (index >= self.networkEntries.count) return;
    FLEXingNetworkProbeEntry *entry = self.networkEntries[index];
    FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:self.networkRules];
    UIColor *verdictColor = nil;
    NSString *verdict = [self _networkVerdictForEntry:entry matcher:matcher outColor:&verdictColor];
    cell.textLabel.text = entry.host;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 次数 %lu\n%@",
                                 verdict ?: @"", (unsigned long)entry.count,
                                 entry.sampleURLs.firstObject ?: @"仅观测到 DNS 解析"];
    cell.detailTextLabel.textColor = verdictColor ?: UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

- (NSString *)_networkVerdictForEntry:(FLEXingNetworkProbeEntry *)entry
                               matcher:(FLEXingNetworkMatcher *)matcher
                             outColor:(UIColor **)outColor {
    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    FLEXingNetworkMatchResult *result = nil;
    if (entry.sampleURLs.count == 0) {
        result = [matcher matchHost:entry.host URLString:nil resolvedIP:nil
                    includeURLRules:NO bundleID:bundle];
    } else {
        for (NSString *sample in entry.sampleURLs) {
            FLEXingNetworkMatchResult *candidate =
                [matcher matchHost:entry.host URLString:sample resolvedIP:nil
                  includeURLRules:YES bundleID:bundle];
            if (candidate.matched) { result = candidate; break; }
            if (!result) result = candidate;
        }
        if (!result) {
            result = [matcher matchHost:entry.host URLString:nil resolvedIP:nil
                        includeURLRules:NO bundleID:bundle];
        }
    }
    if (result.matched && result.rule) {
        FLEXingNetworkRule *hit = result.rule;
        if (result.action == FLEXingNetworkRuleActionBlock) {
            if (outColor) *outColor = UIColor.systemRedColor;
            return [NSString stringWithFormat:@"已拦截（%@ %@）",
                    FLEXingNetworkRuleTypeDisplayName(hit.type), hit.pattern ?: @""];
        }
        if (outColor) *outColor = UIColor.systemGreenColor;
        return [NSString stringWithFormat:@"允许（%@ %@）",
                FLEXingNetworkRuleTypeDisplayName(hit.type), hit.pattern ?: @""];
    }
    if (outColor) *outColor = UIColor.secondaryLabelColor;
    return @"未命中规则（放行）";
}

- (void)_handleNetworkSelectionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row == 0) {
        FLEXingNetworkProbeViewController *probe = [[FLEXingNetworkProbeViewController alloc] initForCurrentBundle];
        if (self.navigationController) {
            [self.navigationController pushViewController:probe animated:YES];
        } else {
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:probe];
            nav.modalPresentationStyle = UIModalPresentationFormSheet;
            [self presentViewController:nav animated:YES completion:nil];
        }
        return;
    }
    NSUInteger index = (NSUInteger)(indexPath.row - 1);
    if (index >= self.networkEntries.count) return;
    FLEXingNetworkProbeEntry *entry = self.networkEntries[index];
    NSString *sampleURL = entry.sampleURLs.firstObject;
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:entry.host
                         message:sampleURL.length > 0 ? sampleURL : @"仅观测到 DNS 解析"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"拦截此域名（仅当前 App）"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf _addNetworkRuleWithType:FLEXingNetworkRuleTypeDomain
                                   action:FLEXingNetworkRuleActionBlock pattern:entry.host];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"拦截此域名后缀（含子域名，仅当前 App）"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf _addNetworkRuleWithType:FLEXingNetworkRuleTypeDomainSuffix
                                   action:FLEXingNetworkRuleActionBlock pattern:entry.host];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"允许此域名（白名单，仅当前 App）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf _addNetworkRuleWithType:FLEXingNetworkRuleTypeDomain
                                   action:FLEXingNetworkRuleActionAllow pattern:entry.host];
    }]];
    if (sampleURL.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"用 URL 正则拦截该请求（仅当前 App）"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            NSCharacterSet *meta = [NSCharacterSet characterSetWithCharactersInString:@"\\^$.|?*+()[]{}"];
            NSMutableString *escaped = [NSMutableString stringWithCapacity:sampleURL.length + 8];
            for (NSUInteger i = 0; i < sampleURL.length; i++) {
                unichar c = [sampleURL characterAtIndex:i];
                if ([meta characterIsMember:c]) [escaped appendString:@"\\"];
                [escaped appendFormat:@"%C", c];
            }
            [weakSelf _addNetworkRuleWithType:FLEXingNetworkRuleTypeURLRegex
                                       action:FLEXingNetworkRuleActionBlock pattern:escaped];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制域名" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = entry.host ?: @"";
        FLEXingShowNotice(@"已复制域名", entry.host ?: @"");
    }]];
    if (sampleURL.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制 URL" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            UIPasteboard.generalPasteboard.string = sampleURL;
            FLEXingShowNotice(@"已复制 URL", sampleURL);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_addNetworkRuleWithType:(FLEXingNetworkRuleType)type
                         action:(FLEXingNetworkRuleAction)action
                        pattern:(NSString *)pattern {
    NSString *trimmed = [(pattern ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:type action:action pattern:trimmed];
    // 只作用于当前 App，避免误伤其它 App；管理端可再改成全部 App。
    rule.appScope = self.bundleID ?: @"";
    rule.priority = 100;
    rule.enabled = YES;
    rule.note = @"智能识别中心网络探测添加";
    NSString *validation = [rule validationError];
    if (validation.length > 0) {
        FLEXingShowNotice(@"规则无效", validation);
        return;
    }
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    FLEXingNetworkRule *toSave = [rule copy];
    toSave.source = @"local";
    toSave.subscriptionID = nil;
    toSave.subscriptionName = nil;
    NSString *key = [toSave dedupeKey];
    for (FLEXingNetworkRule *existing in [store localRules]) {
        if ([[existing dedupeKey] isEqualToString:key]) {
            toSave.ruleUUID = existing.ruleUUID;
            break;
        }
    }
    NSError *error = nil;
    if (![store saveLocalRule:toSave error:&error]) {
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [FLEXingNetworkFilterRuntime reload];
    [self _reloadNetworkSnapshot];
    if (self.isViewLoaded && self.view.window && !self.loading && self.report) {
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:FLEXingSmartCenterSectionNetwork]
                      withRowAnimation:UITableViewRowAnimationNone];
    }
    FLEXingShowNotice(@"已添加网络规则",
        [NSString stringWithFormat:@"%@ · %@（仅当前 App）\n已立即生效，并同步到 FLEXing 管理端。",
         FLEXingNetworkRuleActionDisplayName(toSave.action), toSave.pattern ?: @""]);
}

@end
