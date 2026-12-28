//
//  FLEXingNetworkMonitorController.m
//  FlexPatch — FLEX 底部工具栏「net」网络监控 / 状态页
//

#import "FLEXingNetworkMonitorController.h"
#import "FLEXingNetworkProbe.h"
#import "FLEXingNetworkFilterRuntime.h"
#import "Shared/FLEXingNetworkRuleStore.h"
#import "Shared/FLEXingConfig.h"
#import "Shared/FLEXingNetworkRuleModel.h"
#import "FLEXingUIStyle.h"
#import "FLEXingNoticePanel.h"
#import <CoreFoundation/CoreFoundation.h>

@interface FLEXingNetworkMonitorController () <UISearchResultsUpdating, UISearchControllerDelegate>
@property (nonatomic, copy) NSString *bundleID;
/// 全部探测记录（状态头统计口径）。
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *entries;
/// 按搜索词过滤后的记录（表格展示 / 多选操作对象）。
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *filteredEntries;
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *startupEntries;
@property (nonatomic, assign) BOOL selectionLayoutMigrationPending;
@property (nonatomic, copy) NSString *searchQuery;
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *effectiveRules;
/// 规则变化时重建的缓存匹配器：搜索过滤 / 命中统计 / cellForRow 共用，避免重复排序校验编译正则。
@property (nonatomic, strong, nullable) FLEXingNetworkMatcher *matcher;
/// 上次刷新时的 store 版本号与探测版本号：两者都没变就直接返回，不拷贝规则 / 记录、不 reloadData。
@property (nonatomic, assign) NSUInteger lastStoreRevision;
@property (nonatomic, assign) uint64_t lastProbeVersion;
/// 本页可见期间才开启探测采集（与网络规则页共用引用计数）。
@property (nonatomic, assign) BOOL observingProbe;
@property (nonatomic) NSUInteger diagnosticReloadCount;
/// 每次重算缓存的命中统计：@{@"block": N, @"allow": N, @"miss": N}。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *verdictCounts;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic) CGFloat lastHeaderWidth;
@property (nonatomic) CGFloat lastHeaderHeight;

@property (nonatomic, strong) UISearchController *searchController;
@property (nonatomic, strong) UIBarButtonItem *closeItem;
@property (nonatomic, strong) UIBarButtonItem *rulesItem;
@property (nonatomic, strong) UIBarButtonItem *selectItem;
@property (nonatomic, strong) UIBarButtonItem *doneItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *blockSelectedItem;
@property (nonatomic, strong) UIBarButtonItem *allowSelectedItem;
@property (nonatomic, strong) UIBarButtonItem *clipboardItem;
@property (nonatomic, copy) NSArray<UIBarButtonItem *> *normalRightItems;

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
- (void)applySearchFilter;
- (BOOL)entry:(FLEXingNetworkProbeEntry *)entry
 matchesTokens:(NSArray<NSString *> *)tokens
       matcher:(FLEXingNetworkMatcher *)matcher;
- (nullable FLEXingNetworkProbeEntry *)entryAtIndexPath:(NSIndexPath *)indexPath;
- (void)reloadTablePreservingSelection;
- (void)enterSelectMode;
- (BOOL)enterSelectModeAnimated:(BOOL)animated reload:(BOOL)reload;
- (void)exitSelectMode;
- (void)toggleSelectAll;
- (void)updateSelectionToolbar;
- (NSArray<FLEXingNetworkProbeEntry *> *)selectedEntries;
- (void)blockSelectedEntries;
- (void)allowSelectedEntries;
- (void)copySelectedEntries;
- (void)addRulesForSelectedAction:(FLEXingNetworkRuleAction)action;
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

static NSString *FLEXingMonitorFormatTime(NSTimeInterval timestamp) {
    if (timestamp <= 0) return @"-";
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss";
    });
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

@implementation FLEXingNetworkMonitorController

- (instancetype)initForCurrentBundle {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        _bundleID = [bundle isKindOfClass:NSString.class] && bundle.length > 0 ? [bundle copy] : @"";
        _entries = @[];
        _filteredEntries = @[];
        _startupEntries = @[];
        _searchQuery = @"";
        _effectiveRules = @[];
        _verdictCounts = @{};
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
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelection = NO;

    self.searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.searchController.searchResultsUpdater = self;
    self.searchController.delegate = self;
    self.searchController.obscuresBackgroundDuringPresentation = NO;
    // 保持导航栏可见：搜索激活时收起导航栏会盖住左右两侧的「关闭 / 规则 / 选择」按钮。
    self.searchController.hidesNavigationBarDuringPresentation = NO;
    self.searchController.searchBar.placeholder = @"搜索域名 / URL / 命中状态";
    self.navigationItem.searchController = self.searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;

    self.closeItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self action:@selector(closeTapped)];
    self.rulesItem = [[UIBarButtonItem alloc]
        initWithTitle:@"规则" style:UIBarButtonItemStylePlain
               target:self action:@selector(openRulesPage)];
    self.selectItem = [[UIBarButtonItem alloc]
        initWithTitle:@"选择" style:UIBarButtonItemStylePlain
               target:self action:@selector(enterSelectMode)];
    self.doneItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(exitSelectMode)];
    self.normalRightItems = @[self.rulesItem, self.selectItem];
    self.navigationItem.leftBarButtonItem = self.closeItem;
    self.navigationItem.rightBarButtonItems = self.normalRightItems;

    // 多选工具栏：全选 / 拦截 / 允许 / 复制（对所选域名批量生效）。
    self.selectAllItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
               target:self action:@selector(toggleSelectAll)];
    self.blockSelectedItem = [[UIBarButtonItem alloc]
        initWithTitle:@"拦截" style:UIBarButtonItemStylePlain
               target:self action:@selector(blockSelectedEntries)];
    self.allowSelectedItem = [[UIBarButtonItem alloc]
        initWithTitle:@"允许" style:UIBarButtonItemStylePlain
               target:self action:@selector(allowSelectedEntries)];
    self.clipboardItem = [[UIBarButtonItem alloc]
        initWithTitle:@"复制" style:UIBarButtonItemStylePlain
               target:self action:@selector(copySelectedEntries)];
    UIBarButtonItem *flex1 = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *flex2 = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[
        self.selectAllItem, flex1,
        self.blockSelectedItem, self.allowSelectedItem, self.clipboardItem, flex2,
    ];
    [self.navigationController setToolbarHidden:YES animated:NO];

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
    FLEXingApplyUniformAppearance(self);
    [self reloadFromDiskAndRefresh];
}

- (void)dealloc {
    [self stopTimer];
    if (self.observingProbe) {
        self.observingProbe = NO;
        [FLEXingNetworkProbe endObserving];
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)(self),
                                       (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                       NULL);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!self.tableView.isEditing) {
        [self.navigationController setToolbarHidden:YES animated:NO];
    }
    FLEXingApplyUniformAppearance(self);
    if (!self.observingProbe) {
        self.observingProbe = YES;
        [FLEXingNetworkProbe beginObserving];
    }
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
    if (self.observingProbe) {
        self.observingProbe = NO;
        [FLEXingNetworkProbe endObserving];
    }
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
    FLEXingTraceLaunch(@"panel.action.close", @"panel=net");
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)openRulesPage {
    FLEXingTraceLaunch(@"panel.action.rules", @"panel=net");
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
    NSUInteger attempt = self.diagnosticReloadCount;
    if (attempt < 2) self.diagnosticReloadCount++;
    BOOL trace = attempt < 2;
    CFTimeInterval start = trace ? NSProcessInfo.processInfo.systemUptime : 0;
    if (trace) FLEXingTraceLaunch(@"panel.net.reload.begin", @"");
    [[FLEXingNetworkRuleStore sharedStore] reloadFromDisk];
    if (trace) FLEXingTraceLaunch(@"panel.net.reload.disk.done", [NSString stringWithFormat:@"ms=%.0f",
        (NSProcessInfo.processInfo.systemUptime - start) * 1000.0]);
    [self refreshSnapshotReloadRules:NO];
    if (trace) FLEXingTraceLaunch(@"panel.net.reload.done", [NSString stringWithFormat:@"ms=%.0f rules=%lu entries=%lu",
        (NSProcessInfo.processInfo.systemUptime - start) * 1000.0,
        (unsigned long)self.effectiveRules.count, (unsigned long)self.entries.count]);
}

- (void)refreshSnapshotReloadRules:(BOOL)force {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSUInteger storeRevision = [store revision];
    uint64_t probeVersion = [FLEXingNetworkProbe activityVersion];
    // 1.5 秒定时器的高频路径：版本号都没变说明规则与探测记录都没动，直接返回，
    // 不深拷贝规则、不拼指纹字符串、不 reloadData。
    if (!force && storeRevision == self.lastStoreRevision && probeVersion == self.lastProbeVersion) return;
    self.lastStoreRevision = storeRevision;
    self.lastProbeVersion = probeVersion;

    NSString *bundle = self.bundleID.length > 0 ? self.bundleID : nil;
    NSArray<FLEXingNetworkRule *> *rules = [store effectiveRulesForBundle:bundle] ?: @[];
    NSArray<FLEXingNetworkProbeEntry *> *entries = [FLEXingNetworkProbe entries] ?: @[];
    NSMutableArray<FLEXingNetworkProbeEntry *> *startup = [NSMutableArray array];
    for (FLEXingNetworkProbeEntry *entry in entries) {
        if (entry.sawStartup) [startup addObject:entry];
    }
    self.startupEntries = startup;
    if (self.isViewLoaded && startup.count > 0 && self.tableView.isEditing && !self.selectionLayoutMigrationPending) {
        self.selectionLayoutMigrationPending = YES;
    }
    self.effectiveRules = rules;
    self.matcher = [[FLEXingNetworkMatcher alloc] initWithRules:rules];
    self.entries = entries;
    [self applySearchFilter];
    [self recomputeVerdictCounts];
    [self updateStatusHeader];
    if (self.isViewLoaded) [self reloadTablePreservingSelection];
}

- (FLEXingNetworkMatcher *)currentMatcher {
    if (!self.matcher) {
        self.matcher = [[FLEXingNetworkMatcher alloc] initWithRules:self.effectiveRules ?: @[]];
    }
    return self.matcher;
}

- (void)applySearchFilter {
    NSString *raw = self.searchController.searchBar.text ?: @"";
    NSString *query = [raw stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    self.searchQuery = query;
    if (query.length == 0) {
        NSMutableArray<FLEXingNetworkProbeEntry *> *realtime = [NSMutableArray array];
        for (FLEXingNetworkProbeEntry *entry in self.entries ?: @[]) {
            if (entry.realtimeCount > 0) [realtime addObject:entry];
        }
        self.filteredEntries = realtime;
        return;
    }
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *part in [query componentsSeparatedByCharactersInSet:
                            [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if (part.length > 0) [tokens addObject:part];
    }
    if (tokens.count == 0) {
        NSMutableArray<FLEXingNetworkProbeEntry *> *realtime = [NSMutableArray array];
        for (FLEXingNetworkProbeEntry *entry in self.entries ?: @[]) {
            if (entry.realtimeCount > 0) [realtime addObject:entry];
        }
        self.filteredEntries = realtime;
        return;
    }
    FLEXingNetworkMatcher *matcher = [self currentMatcher];
    NSMutableArray<FLEXingNetworkProbeEntry *> *filtered = [NSMutableArray array];
    for (FLEXingNetworkProbeEntry *entry in self.entries) {
        if (entry.realtimeCount > 0 && [self entry:entry matchesTokens:tokens matcher:matcher]) {
            [filtered addObject:entry];
        }
    }
    self.filteredEntries = filtered;
}

/// 空格分词、全部命中：匹配域名、URL 样本、命中状态文案（已拦截 / 允许 / 未命中）与来源。
- (BOOL)entry:(FLEXingNetworkProbeEntry *)entry
 matchesTokens:(NSArray<NSString *> *)tokens
       matcher:(FLEXingNetworkMatcher *)matcher {
    NSMutableString *haystack = [NSMutableString stringWithString:entry.host ?: @""];
    NSString *verdict = [self verdictForEntry:entry matcher:matcher outColor:NULL];
    if (verdict.length > 0) {
        [haystack appendString:@"\n"];
        [haystack appendString:verdict];
    }
    if (entry.sampleURLs.count > 0) {
        [haystack appendString:@"\n"];
        [haystack appendString:[entry.sampleURLs componentsJoinedByString:@"\n"]];
    }
    if (entry.lastSource.length > 0) {
        [haystack appendString:@"\n"];
        [haystack appendString:entry.lastSource];
    }
    for (NSString *token in tokens) {
        if ([haystack rangeOfString:token options:NSCaseInsensitiveSearch].location == NSNotFound) {
            return NO;
        }
    }
    return YES;
}

- (nullable FLEXingNetworkProbeEntry *)entryAtIndexPath:(NSIndexPath *)indexPath {
    if (!indexPath || indexPath.section != 1) return nil;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.filteredEntries.count) return nil;
    return self.filteredEntries[(NSUInteger)indexPath.row];
}

/// 自动刷新（1.5 秒）会整表 reloadData：多选态下按域名恢复勾选，避免刷新把已选记录清空。
- (void)reloadTablePreservingSelection {
    NSMutableSet<NSString *> *selectedHosts = nil;
    if (self.tableView.isEditing && !self.selectionLayoutMigrationPending) {
        selectedHosts = [NSMutableSet set];
        for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
            FLEXingNetworkProbeEntry *entry = [self entryAtIndexPath:indexPath];
            if (entry.host.length > 0) [selectedHosts addObject:entry.host];
        }
    }
    [self.tableView reloadData];
    if (self.selectionLayoutMigrationPending) {
        [self.tableView setEditing:NO animated:NO];
        self.navigationItem.leftBarButtonItem = self.closeItem;
        self.navigationItem.rightBarButtonItems = self.normalRightItems;
        [self.navigationController setToolbarHidden:YES animated:NO];
        self.selectionLayoutMigrationPending = NO;
    }
    if (selectedHosts.count > 0) {
        for (NSInteger row = 0; row < (NSInteger)self.filteredEntries.count; row++) {
            FLEXingNetworkProbeEntry *entry = self.filteredEntries[(NSUInteger)row];
            if ([selectedHosts containsObject:entry.host]) {
                [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:1]
                                            animated:NO
                                      scrollPosition:UITableViewScrollPositionNone];
            }
        }
    }
    [self updateSelectionToolbar];
}

- (void)recomputeVerdictCounts {
    NSUInteger blockCount = 0, allowCount = 0, missCount = 0;
    if (self.entries.count > 0 && self.effectiveRules.count > 0) {
        FLEXingNetworkMatcher *matcher = [self currentMatcher];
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
        @"已拦截 %lu · 允许 %lu · 未命中 %lu · 每 1.5 秒自动刷新\n"
        @"%@",
        (unsigned long)self.entries.count, (unsigned long)self.effectiveRules.count,
        (unsigned long)enabled, (unsigned long)blockCount, (unsigned long)allowCount,
        (unsigned long)missCount,
        [FLEXingNetworkFilterRuntime diagnosticsSummary]];
    [self layoutHeaderWithText:text];
}

- (void)layoutHeaderWithText:(NSString *)text {
    UILabel *label = self.statusLabel;
    UIView *container = label.superview;
    if (!label || !container) return;
    CGFloat safeWidth = CGRectGetWidth(self.tableView.bounds);
    if (safeWidth <= 0) return;
    CGFloat textWidth = MAX(1.0, safeWidth - 32.0);
    BOOL textChanged = ![label.text isEqualToString:text];
    if (textChanged) label.text = text;
    CGSize fit = [label sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)];
    CGFloat labelHeight = MAX(20.0, ceil(fit.height));
    CGFloat containerHeight = labelHeight + 16.0;
    if (!textChanged &&
        fabs(safeWidth - self.lastHeaderWidth) < 0.5 &&
        fabs(containerHeight - self.lastHeaderHeight) < 0.5) {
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

#pragma mark - 搜索

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self applySearchFilter];
    // 过滤会改变行索引，保留旧选择会让批量操作作用到错的记录：先清空已选。
    if (self.tableView.isEditing) {
        for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    if (self.isViewLoaded) [self.tableView reloadData];
    [self updateSelectionToolbar];
}

- (void)didDismissSearchController:(UISearchController *)searchController {
    [self applySearchFilter];
    if (self.isViewLoaded) [self.tableView reloadData];
    [self updateSelectionToolbar];
}

#pragma mark - 多选批量操作

- (void)enterSelectMode {
    [self enterSelectModeAnimated:YES reload:YES];
}

/// reload=NO 用于两指拖动自动进入：手势进行中不整表 reloadData，否则行位移会打断拖动多选。
- (BOOL)enterSelectModeAnimated:(BOOL)animated reload:(BOOL)reload {
    if (self.selectionLayoutMigrationPending) return NO;
    if (self.tableView.isEditing) return YES;
    if (self.filteredEntries.count == 0) {
        if (reload) {
            FLEXingShowNotice(@"暂无可选择的记录",
                self.searchQuery.length > 0
                    ? @"当前搜索词下没有网络活动，请调整或清空搜索词后再试。"
                    : @"还没有探测到网络活动，先在目标 App 里触发网络请求。");
        }
        return NO;
    }
    [self.tableView setEditing:YES animated:animated];
    self.navigationItem.leftBarButtonItem = nil;
    self.navigationItem.rightBarButtonItems = @[self.doneItem];
    [self.navigationController setToolbarHidden:NO animated:animated];
    self.title = @"选择网络活动";
    if (reload) {
        [self.tableView reloadData];
    } else {
        // setEditing 不会重新走 cellForRow：已显示行的右侧箭头仍在，这里就地隐藏，
        // 避免重新布局打乱正在进行的拖动多选。
        for (UITableViewCell *cell in self.tableView.visibleCells) {
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.editingAccessoryType = UITableViewCellAccessoryNone;
        }
    }
    [self updateSelectionToolbar];
    FLEXingApplyUniformAppearance(self);
    return YES;
}

- (void)exitSelectMode {
    if (!self.tableView.isEditing) return;
    for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
        [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
    }
    [self.tableView setEditing:NO animated:YES];
    self.navigationItem.leftBarButtonItem = self.closeItem;
    self.navigationItem.rightBarButtonItems = self.normalRightItems;
    [self.navigationController setToolbarHidden:YES animated:YES];
    self.title = @"网络监控";
    [self.tableView reloadData];
    [self updateSelectionToolbar];
    FLEXingApplyUniformAppearance(self);
}

- (void)updateSelectionToolbar {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    NSUInteger selectableCount = self.filteredEntries.count;
    BOOL editing = self.tableView.isEditing;
    BOOL allSelected = (selectableCount > 0 && selectedCount >= selectableCount);
    self.selectAllItem.title = allSelected ? @"全不选" : @"全选";
    self.selectAllItem.enabled = (editing && selectableCount > 0);
    BOOL hasSelection = (selectedCount > 0);
    self.blockSelectedItem.enabled = hasSelection;
    self.allowSelectedItem.enabled = hasSelection;
    self.clipboardItem.enabled = hasSelection;
}

- (void)toggleSelectAll {
    if (!self.tableView.isEditing) return;
    NSInteger count = (NSInteger)self.filteredEntries.count;
    if (count <= 0) return;
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows ?: @[];
    if ((NSInteger)selected.count >= count) {
        for (NSIndexPath *indexPath in [selected copy]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    } else {
        for (NSInteger row = 0; row < count; row++) {
            [self.tableView selectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:1]
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self updateSelectionToolbar];
}

- (NSArray<FLEXingNetworkProbeEntry *> *)selectedEntries {
    NSMutableArray<FLEXingNetworkProbeEntry *> *result = [NSMutableArray array];
    NSArray<NSIndexPath *> *rows =
        [(self.tableView.indexPathsForSelectedRows ?: @[]) sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *indexPath in rows) {
        FLEXingNetworkProbeEntry *entry = [self entryAtIndexPath:indexPath];
        if (entry) [result addObject:entry];
    }
    return result;
}

- (void)blockSelectedEntries {
    [self addRulesForSelectedAction:FLEXingNetworkRuleActionBlock];
}

- (void)allowSelectedEntries {
    [self addRulesForSelectedAction:FLEXingNetworkRuleActionAllow];
}

- (void)addRulesForSelectedAction:(FLEXingNetworkRuleAction)action {
    // 入口文案承诺「仅当前 App」：bundleID 为空时 appScope 空串会退化成全局规则，直接拒绝。
    if (self.bundleID.length == 0) {
        FLEXingShowNotice(@"无法添加规则",
                          @"未识别到当前 App 的 Bundle ID，无法创建仅当前 App 生效的规则。请在 FLEXing 管理端添加全局规则。");
        return;
    }
    NSArray<FLEXingNetworkProbeEntry *> *selected = [self selectedEntries];
    if (selected.count == 0) return;

    NSMutableArray<FLEXingNetworkRule *> *rules = [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    for (FLEXingNetworkProbeEntry *entry in selected) {
        NSString *host = [(entry.host ?: @"") stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (host.length == 0) continue;
        FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:FLEXingNetworkRuleTypeDomain
                                                             action:action
                                                            pattern:host];
        // 只作用于当前 App，避免误伤其它 App；管理端可再改成全部 App。
        rule.appScope = self.bundleID ?: @"";
        rule.priority = 100;
        rule.enabled = YES;
        rule.note = @"网络监控批量添加";
        rule.source = @"local";
        rule.subscriptionID = nil;
        rule.subscriptionName = nil;
        if ([rule validationError].length > 0) continue;
        NSString *key = [rule dedupeKey];
        if ([seenKeys containsObject:key]) continue;
        [seenKeys addObject:key];
        [rules addObject:rule];
    }
    if (rules.count == 0) {
        FLEXingShowNotice(@"没有可添加的域名", @"所选记录没有有效域名，请重新选择。");
        return;
    }

    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    // 按 dedupeKey 合并：已有同键规则保留 UUID 与启停状态，一次落盘、一次广播。
    NSDictionary<NSString *, NSNumber *> *result = [store mergeLocalRules:rules];
    if (![result[@"ok"] boolValue]) {
        FLEXingShowNotice(@"保存失败", @"无法写入网络规则文件，请稍后重试。");
        return;
    }
    [FLEXingNetworkFilterRuntime reload];
    [self exitSelectMode];
    [self refreshSnapshotReloadRules:YES];

    NSUInteger added = [result[@"added"] unsignedIntegerValue];
    NSUInteger updated = [result[@"updated"] unsignedIntegerValue];
    NSUInteger skipped = [result[@"skipped"] unsignedIntegerValue];
    NSString *title = action == FLEXingNetworkRuleActionBlock
        ? @"已批量添加拦截规则" : @"已批量添加允许规则";
    NSMutableString *message = [NSMutableString stringWithFormat:
        @"新增 %lu 条 · 更新 %lu 条（仅当前 App）",
        (unsigned long)added, (unsigned long)updated];
    if (skipped > 0) [message appendFormat:@" · 跳过 %lu 条", (unsigned long)skipped];
    [message appendString:@"\n已立即生效，并同步到 FLEXing 管理端。"];
    FLEXingShowNotice(title, message);
}

- (void)copySelectedEntries {
    NSArray<FLEXingNetworkProbeEntry *> *selected = [self selectedEntries];
    if (selected.count == 0) return;
    NSMutableArray<NSString *> *hosts = [NSMutableArray array];
    for (FLEXingNetworkProbeEntry *entry in selected) {
        if (entry.host.length > 0 && ![hosts containsObject:entry.host]) {
            [hosts addObject:entry.host];
        }
    }
    if (hosts.count == 0) return;
    UIPasteboard.generalPasteboard.string = [hosts componentsJoinedByString:@"\n"];
    [self exitSelectMode];
    FLEXingShowNotice(@"已复制域名",
        [NSString stringWithFormat:@"已复制 %lu 个域名到剪贴板。", (unsigned long)hosts.count]);
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.startupEntries.count > 0 ? (NSInteger)self.startupEntries.count : 1;
    if (section == 1) return self.filteredEntries.count > 0 ? (NSInteger)self.filteredEntries.count : 1;
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return [NSString stringWithFormat:@"启动网络快照（%lu）", (unsigned long)self.startupEntries.count];
    if (section == 1) {
        if (self.searchQuery.length > 0) {
            return [NSString stringWithFormat:@"实时网络活动（匹配 %lu / 共 %lu）",
                    (unsigned long)self.filteredEntries.count, (unsigned long)self.entries.count];
        }
        return [NSString stringWithFormat:@"实时网络活动（%lu）", (unsigned long)self.entries.count];
    }
    return @"网络规则";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"授权后启动前 20 秒采集的主机、次数、时间与来源摘要；不保留 URL/请求内容、不写盘。受已安装钩子覆盖范围限制，部分系统或 WKWebView 子进程流量不可见。";
    if (section == 1) {
        return @"实时活动仅统计监控页打开期间的 DNS 解析与 NSURLSession / NSURLConnection；与启动快照分开，不写盘，点记录可添加规则。";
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
    BOOL editing = tableView.isEditing;
    if (indexPath.section == 2) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MonitorRulesCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MonitorRulesCell"];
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
        cell.selectionStyle = editing ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        cell.accessoryType = editing ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (indexPath.section == 0) {
        if (self.startupEntries.count == 0) {
            return [self placeholderCellWithTitle:@"尚无启动快照"
                                           detail:@"启动网络钩子可能未就绪，或 App 在快照窗口内没有匹配到的 DNS/URL 请求。"];
        }
        FLEXingNetworkProbeEntry *entry = self.startupEntries[(NSUInteger)indexPath.row];
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"MonitorStartupCell"];
        if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"MonitorStartupCell"];
        cell.textLabel.text = entry.host;
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightMedium];
        cell.detailTextLabel.numberOfLines = 2;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"启动窗口次数 %lu · %@ 至 %@ · %@",
            (unsigned long)entry.startupCount, FLEXingMonitorFormatTime(entry.startupFirstSeenAt),
            FLEXingMonitorFormatTime(entry.startupLastSeenAt), entry.startupLastSource ?: @"未知来源"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    if (self.filteredEntries.count == 0) {
        if (self.searchQuery.length > 0) {
            return [self placeholderCellWithTitle:@"没有匹配的网络活动"
                                           detail:@"可搜索域名、URL 样本或命中状态（已拦截 / 允许 / 未命中），多个关键词用空格分隔"];
        }
        return [self placeholderCellWithTitle:@"还没有探测到网络活动"
                                       detail:@"在目标 App 里刷新页面 / 滚动内容触发网络请求后会自动出现"];
    }
    NSUInteger index = (NSUInteger)indexPath.row;
    if (index >= self.filteredEntries.count) return [UITableViewCell new];
    FLEXingNetworkProbeEntry *entry = self.filteredEntries[index];
    FLEXingNetworkMatcher *matcher = [self currentMatcher];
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
                                 verdict ?: @"", (unsigned long)entry.realtimeCount,
                                 entry.sampleURLs.firstObject ?: @"仅观测到 DNS 解析"];
    cell.detailTextLabel.textColor = verdictColor ?: UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = editing ? UITableViewCellAccessoryNone : UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 多选态只做勾选，不显示删除 / 插入控件。
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // 只有实时网络活动行可以勾选；「查看全部网络规则」行与空态占位行不出现勾选框。
    return [self entryAtIndexPath:indexPath] != nil;
}

- (BOOL)tableView:(UITableView *)tableView
shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self entryAtIndexPath:indexPath] != nil;
}

#pragma mark - 两指拖动多选（与网络规则页 / 方法规则列表一致）

- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    // 仅真实记录行允许两指拖动进入多选；占位行 / 规则入口行不响应。
    return [self entryAtIndexPath:indexPath] != nil;
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.tableView.isEditing) {
        // 手势进行中不整表重建、不做动画，避免行位移导致漏选。
        [self enterSelectModeAnimated:NO reload:NO];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self updateSelectionToolbar];
}

- (NSIndexPath *)tableView:(UITableView *)tableView
  willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        return [self entryAtIndexPath:indexPath] ? indexPath : nil;
    }
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) {
        [self updateSelectionToolbar];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) {
        [self openRulesPage];
        return;
    }
    FLEXingNetworkProbeEntry *entry = [self entryAtIndexPath:indexPath];
    if (!entry) return;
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
    // 「域名后缀」按基域名（eTLD+1）拦截：123456.xxx.com → xxx.com，
    // 这样同一广告域下任意随机前缀子域名（123456 / 789012 / …）都会被拦截。
    NSString *suffixPattern = FLEXingNetworkSuffixPatternForHost(entry.host) ?: entry.host;
    NSString *suffixTitle = [suffixPattern isEqualToString:entry.host]
        ? @"拦截此域名后缀（含子域名，仅当前 App）"
        : [NSString stringWithFormat:@"拦截 %@ 后缀（含全部子域名，仅当前 App）", suffixPattern];
    [sheet addAction:[UIAlertAction actionWithTitle:suffixTitle
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomainSuffix
                           action:FLEXingNetworkRuleActionBlock pattern:suffixPattern];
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

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (tableView.isEditing) [self updateSelectionToolbar];
}

- (void)addRuleWithType:(FLEXingNetworkRuleType)type
                 action:(FLEXingNetworkRuleAction)action
                pattern:(NSString *)pattern {
    if (self.bundleID.length == 0) {
        FLEXingShowNotice(@"无法添加规则",
                          @"未识别到当前 App 的 Bundle ID，无法创建仅当前 App 生效的规则。请在 FLEXing 管理端添加全局规则。");
        return;
    }
    NSString *trimmed = [(pattern ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;
    FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:type action:action pattern:trimmed];
    // 只作用于当前 App，避免误伤其它 App；管理端可再改成全部 App。
    rule.appScope = self.bundleID;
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
