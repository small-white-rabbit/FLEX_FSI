//
//  FLEXingNetworkMonitorController.m
//  FlexPatch — FLEX 底部工具栏「net」网络监控 / 状态页
//

#import "FLEXingNetworkMonitorController.h"
#import "FLEXingNetworkProbe.h"
#import "FLEXingNetworkFilterRuntime.h"
#import "Shared/FLEXingNetworkRuleStore.h"
#import "Shared/FLEXingNetworkRuleModel.h"
#import "FLEXingUIStyle.h"
#import "FLEXingNoticePanel.h"
#import <CoreFoundation/CoreFoundation.h>

@interface FLEXingNetworkMonitorController ()
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *entries;
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *effectiveRules;
/// 探测记录与生效规则的指纹：没变化就不 reloadData / 重算命中统计。
@property (nonatomic, copy) NSString *fingerprint;
/// 每次重算缓存的命中统计：@{@"block": N, @"allow": N, @"miss": N}。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *verdictCounts;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic) CGFloat lastHeaderWidth;
@property (nonatomic) CGFloat lastHeaderHeight;

// 私有方法声明：Darwin 回调是 C 函数，位于 @implementation 之前，
// 必须在类扩展里先声明，否则编译报 no visible @interface declares the selector。
- (void)reloadFromDiskAndRefresh;
- (void)refreshSnapshotReloadRules:(BOOL)force;
- (void)startTimer;
- (void)stopTimer;
- (void)pullToRefresh;
- (void)storeDidChange:(NSNotification *)notification;
- (void)applicationDidBecomeActive:(NSNotification *)notification;
- (void)closeTapped;
- (void)openRulesPage;
- (void)recomputeVerdictCounts;
- (FLEXingNetworkMatchResult *)matchEntry:(FLEXingNetworkProbeEntry *)entry
                                  matcher:(FLEXingNetworkMatcher *)matcher;
- (NSString *)verdictForEntry:(FLEXingNetworkProbeEntry *)entry
                      matcher:(FLEXingNetworkMatcher *)matcher
                     outColor:(UIColor * _Nullable * _Nullable)outColor;
- (NSUInteger)enabledRuleCount;
- (void)updateStatusHeader;
- (void)layoutHeaderWithText:(NSString *)text;
- (UITableViewCell *)placeholderCellWithTitle:(NSString *)title detail:(NSString *)detail;
- (void)addRuleWithType:(FLEXingNetworkRuleType)type
                 action:(FLEXingNetworkRuleAction)action
                pattern:(NSString *)pattern;
@end

static void FLEXingMonitorDarwinCallback(CFNotificationCenterRef center,
                                         void *observer,
                                         CFStringRef name,
                                         const void *object,
                                         CFDictionaryRef userInfo) {
    if (!observer) return;
    FLEXingNetworkMonitorController *vc = (__bridge FLEXingNetworkMonitorController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc reloadFromDiskAndRefresh];
    });
}

@implementation FLEXingNetworkMonitorController

- (instancetype)initForCurrentBundle {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        _bundleID = [bundle isKindOfClass:NSString.class] && bundle.length > 0 ? [bundle copy] : @"";
        _entries = @[];
        _effectiveRules = @[];
        _verdictCounts = @{};
        _fingerprint = @"";
        _statusText = @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"网络监控";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;

    UIBarButtonItem *closeItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self action:@selector(closeTapped)];
    FLEXingStyleBarButtonItem(closeItem, nil);
    self.navigationItem.leftBarButtonItem = closeItem;

    UIBarButtonItem *rulesItem = [[UIBarButtonItem alloc]
        initWithTitle:@"规则" style:UIBarButtonItemStylePlain
               target:self action:@selector(openRulesPage)];
    FLEXingStyleBarButtonItem(rulesItem, nil);
    self.navigationItem.rightBarButtonItem = rulesItem;

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.tableView.bounds), 44)];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(16, 8, MAX(1.0, CGRectGetWidth(self.tableView.bounds) - 32), 28)];
    label.numberOfLines = 0;
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = UIColor.secondaryLabelColor;
    label.text = @"正在读取网络活动…";
    [header addSubview:label];
    self.statusLabel = label;
    self.tableView.tableHeaderView = header;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)(self),
                                    FLEXingMonitorDarwinCallback,
                                    (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    [self reloadFromDiskAndRefresh];
}

- (void)dealloc {
    [self stopTimer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)(self),
                                       (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                       NULL);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    FLEXingApplyUniformAppearance(self);
    [self reloadFromDiskAndRefresh];
    [self startTimer];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    FLEXingApplyUniformAppearance(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopTimer];
}

- (void)startTimer {
    if (self.refreshTimer) return;
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *timer) {
        [weakSelf refreshSnapshotReloadRules:NO];
    }];
}

- (void)stopTimer {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)pullToRefresh {
    [self reloadFromDiskAndRefresh];
    [self.refreshControl endRefreshing];
}

- (void)storeDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromDiskAndRefresh]; });
        return;
    }
    [self reloadFromDiskAndRefresh];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self reloadFromDiskAndRefresh];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)openRulesPage {
    FLEXingNetworkProbeViewController *probe = [[FLEXingNetworkProbeViewController alloc] initForCurrentBundle];
    if (self.navigationController) {
        [self.navigationController pushViewController:probe animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:probe];
        [self presentViewController:nav animated:YES completion:nil];
    }
}

#pragma mark - 数据

- (void)reloadFromDiskAndRefresh {
    [[FLEXingNetworkRuleStore sharedStore] reloadFromDisk];
    [self refreshSnapshotReloadRules:NO];
}

- (void)refreshSnapshotReloadRules:(BOOL)force {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    NSArray<FLEXingNetworkRule *> *rules = [store effectiveRulesForBundle:bundle] ?: @[];
    NSArray<FLEXingNetworkProbeEntry *> *entries = [FLEXingNetworkProbe entries] ?: @[];

    NSMutableString *fp = [NSMutableString stringWithFormat:@"%lu|", (unsigned long)entries.count];
    for (FLEXingNetworkProbeEntry *entry in entries) {
        [fp appendFormat:@"%@:%lu:%ld|", entry.host, (unsigned long)entry.count, (long)entry.lastSeenAt];
    }
    [fp appendFormat:@"#%lu|", (unsigned long)rules.count];
    for (FLEXingNetworkRule *rule in rules) {
        [fp appendFormat:@"%@:%d:%d|", [rule dedupeKey], rule.enabled ? 1 : 0, rule.action];
    }
    NSString *fingerprint = [fp copy];
    if (!force && [fingerprint isEqualToString:self.fingerprint]) return;

    self.fingerprint = fingerprint;
    self.effectiveRules = rules;
    self.entries = entries;
    [self recomputeVerdictCounts];
    [self updateStatusHeader];
    if (self.isViewLoaded) [self.tableView reloadData];
}

- (void)recomputeVerdictCounts {
    NSUInteger blockCount = 0, allowCount = 0, missCount = 0;
    if (self.entries.count > 0 && self.effectiveRules.count > 0) {
        FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:self.effectiveRules];
        for (FLEXingNetworkProbeEntry *entry in self.entries) {
            FLEXingNetworkMatchResult *result = [self matchEntry:entry matcher:matcher];
            if (result.matched && result.rule) {
                if (result.action == FLEXingNetworkRuleActionBlock) blockCount += 1;
                else allowCount += 1;
            } else {
                missCount += 1;
            }
        }
    } else {
        missCount = self.entries.count;
    }
    self.verdictCounts = @{@"block": @(blockCount), @"allow": @(allowCount), @"miss": @(missCount)};
}

- (FLEXingNetworkMatchResult *)matchEntry:(FLEXingNetworkProbeEntry *)entry
                                  matcher:(FLEXingNetworkMatcher *)matcher {
    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    if (entry.sampleURLs.count == 0) {
        return [matcher matchHost:entry.host URLString:nil resolvedIP:nil
                 includeURLRules:NO bundleID:bundle];
    }
    FLEXingNetworkMatchResult *fallback = nil;
    for (NSString *sample in entry.sampleURLs) {
        FLEXingNetworkMatchResult *result =
            [matcher matchHost:entry.host URLString:sample resolvedIP:nil
              includeURLRules:YES bundleID:bundle];
        if (result.matched) return result;
        if (!fallback) fallback = result;
    }
    return fallback ?: [matcher matchHost:entry.host URLString:nil resolvedIP:nil
                         includeURLRules:NO bundleID:bundle];
}

- (NSString *)verdictForEntry:(FLEXingNetworkProbeEntry *)entry
                      matcher:(FLEXingNetworkMatcher *)matcher
                     outColor:(UIColor * _Nullable * _Nullable)outColor {
    FLEXingNetworkMatchResult *result = [self matchEntry:entry matcher:matcher];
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

- (NSUInteger)enabledRuleCount {
    NSUInteger enabled = 0;
    for (FLEXingNetworkRule *rule in self.effectiveRules) {
        if (rule.enabled) enabled += 1;
    }
    return enabled;
}

- (void)updateStatusHeader {
    NSUInteger enabled = [self enabledRuleCount];
    NSUInteger blockCount = [self.verdictCounts[@"block"] unsignedIntegerValue];
    NSUInteger allowCount = [self.verdictCounts[@"allow"] unsignedIntegerValue];
    NSUInteger missCount = [self.verdictCounts[@"miss"] unsignedIntegerValue];
    NSString *text = [NSString stringWithFormat:
        @"网络监控中 · 已探测 %lu 个域名 · 生效规则 %lu 条（启用 %lu）\n"
        @"已拦截 %lu · 允许 %lu · 未命中 %lu · 每 1.5 秒自动刷新",
        (unsigned long)self.entries.count, (unsigned long)self.effectiveRules.count,
        (unsigned long)enabled, (unsigned long)blockCount, (unsigned long)allowCount,
        (unsigned long)missCount];
    self.statusText = [text copy];
    [self layoutHeaderWithText:text];
}

- (void)layoutHeaderWithText:(NSString *)text {
    UILabel *label = self.statusLabel;
    UIView *container = label.superview;
    if (!label || !container) return;
    CGFloat safeWidth = CGRectGetWidth(self.tableView.bounds);
    if (safeWidth <= 0) return;
    CGFloat textWidth = MAX(1.0, safeWidth - 32.0);
    if (![label.text isEqualToString:text]) label.text = text;
    CGSize fit = [label sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    CGFloat labelHeight = MAX(20.0, ceil(fit.height));
    CGFloat containerHeight = labelHeight + 16.0;
    if (fabs(safeWidth - self.lastHeaderWidth) < 0.5 &&
        fabs(containerHeight - self.lastHeaderHeight) < 0.5 &&
        [self.statusText isEqualToString:text]) {
        return;
    }
    self.statusText = [text copy];
    self.lastHeaderWidth = safeWidth;
    self.lastHeaderHeight = containerHeight;
    label.frame = CGRectMake(16, 8, textWidth, labelHeight);
    container.frame = CGRectMake(0, 0, safeWidth, containerHeight);
    self.tableView.tableHeaderView = container;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.statusText.length > 0) [self layoutHeaderWithText:self.statusText];
}
#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.entries.count > 0 ? (NSInteger)self.entries.count : 1;
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) {
        return [NSString stringWithFormat:@"实时网络活动（%lu）", (unsigned long)self.entries.count];
    }
    return @"网络规则";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"DNS 解析（getaddrinfo）与 NSURLSession / NSURLConnection 请求只记录在当前 App 内存（最多 400 条），不写盘、不上传；点一条记录可一键添加拦截 / 允许规则。";
    }
    return @"这里只展示当前 App 生效的网络规则数量；点上方行进入完整网络规则页，可查看 URL 样本、逐条独立开关（仅影响当前 App）或新增规则。";
}

- (UITableViewCell *)placeholderCellWithTitle:(NSString *)title detail:(NSString *)detail {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    cell.textLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MonitorRulesCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MonitorRulesCell"];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        NSUInteger enabled = [self enabledRuleCount];
        cell.textLabel.text = @"查看全部网络规则与规则管理";
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.textLabel.textColor = UIColor.labelColor;
        cell.detailTextLabel.numberOfLines = 2;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"生效 %lu 条（启用 %lu）· 可逐条独立开关（仅影响当前 App）\n也可查看 URL 样本、编辑或新增网络规则",
            (unsigned long)self.effectiveRules.count, (unsigned long)enabled];
        return cell;
    }

    if (self.entries.count == 0) {
        return [self placeholderCellWithTitle:@"还没有探测到网络活动"
                                       detail:@"在目标 App 里刷新页面 / 滚动内容触发网络请求后会自动出现"];
    }
    NSUInteger index = (NSUInteger)indexPath.row;
    if (index >= self.entries.count) return [UITableViewCell new];
    FLEXingNetworkProbeEntry *entry = self.entries[index];
    FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:self.effectiveRules];
    UIColor *verdictColor = nil;
    NSString *verdict = [self verdictForEntry:entry matcher:matcher outColor:&verdictColor];

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MonitorEntryCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MonitorEntryCell"];
    }
    cell.textLabel.text = entry.host;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 次数 %lu\n%@",
                                 verdict ?: @"", (unsigned long)entry.count,
                                 entry.sampleURLs.firstObject ?: @"仅观测到 DNS 解析"];
    cell.detailTextLabel.textColor = verdictColor ?: UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        [self openRulesPage];
        return;
    }
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.entries.count) return;
    FLEXingNetworkProbeEntry *entry = self.entries[(NSUInteger)indexPath.row];
    NSString *sampleURL = entry.sampleURLs.firstObject;
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:entry.host
                         message:sampleURL.length > 0 ? sampleURL : @"仅观测到 DNS 解析"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"拦截此域名（仅当前 App）"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomain
                           action:FLEXingNetworkRuleActionBlock pattern:entry.host];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"拦截此域名后缀（含子域名，仅当前 App）"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomainSuffix
                           action:FLEXingNetworkRuleActionBlock pattern:entry.host];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"允许此域名（白名单，仅当前 App）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomain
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
            [weakSelf addRuleWithType:FLEXingNetworkRuleTypeURLRegex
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

- (void)addRuleWithType:(FLEXingNetworkRuleType)type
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
    rule.note = @"网络监控添加";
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
    [self refreshSnapshotReloadRules:YES];
    FLEXingShowNotice(@"已添加网络规则",
        [NSString stringWithFormat:@"%@ · %@（仅当前 App）\n已立即生效，并同步到 FLEXing 管理端。",
         FLEXingNetworkRuleActionDisplayName(toSave.action), toSave.pattern ?: @""]);
}

@end
