//
//  FLEXingNetworkProbe.m
//  FlexPatch — FLEX 侧网络规则探测与添加
//

#import "FLEXingNetworkProbe.h"
#import "FLEXingNetworkFilterRuntime.h"
#import "Shared/FLEXingNetworkRuleStore.h"
#import "Shared/FLEXingNetworkRuleModel.h"
#import "Shared/FLEXingConfig.h"
#import "FLEXingUIStyle.h"
#import "FLEXingNoticePanel.h"
#import <CoreFoundation/CoreFoundation.h>
#import <float.h>

static const NSUInteger kFLEXingProbeMaxEntries = 400;
static const NSUInteger kFLEXingProbeMaxSamples = 3;

static NSMutableDictionary<NSString *, FLEXingNetworkProbeEntry *> *gProbeEntries;
static NSLock *gProbeLock;
/// 观测页引用计数（页面 viewWillAppear / viewWillDisappear 成对增减）与变化版本号。
static volatile int32_t gProbeObserverCount = 0;
static volatile uint64_t gProbeVersion = 0;
static volatile int32_t gStartupCaptureActive = 0;

static NSLock *FLEXingProbeLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gProbeLock = [NSLock new]; });
    return gProbeLock;
}

static BOOL FLEXingProbeIsNoiseHost(NSString *host) {
    return [host isEqualToString:@"localhost"] ||
           [host isEqualToString:@"127.0.0.1"] ||
           [host isEqualToString:@"::1"] ||
           [host isEqualToString:@"0.0.0.0"];
}

#pragma mark - FLEXingNetworkProbeEntry

@implementation FLEXingNetworkProbeEntry

- (id)copyWithZone:(NSZone *)zone {
    FLEXingNetworkProbeEntry *c = [[FLEXingNetworkProbeEntry allocWithZone:zone] init];
    c.host = self.host;
    c.count = self.count;
    c.realtimeCount = self.realtimeCount;
    c.firstSeenAt = self.firstSeenAt;
    c.lastSeenAt = self.lastSeenAt;
    c.sawDNS = self.sawDNS;
    c.sawURL = self.sawURL;
    c.sawStartup = self.sawStartup;
    c.startupCount = self.startupCount;
    c.startupFirstSeenAt = self.startupFirstSeenAt;
    c.startupLastSeenAt = self.startupLastSeenAt;
    c.startupLastSource = self.startupLastSource ?: @"";
    c.sampleURLs = self.sampleURLs ?: @[];
    c.lastSource = self.lastSource ?: @"";
    return c;
}

@end

#pragma mark - FLEXingNetworkProbe

@implementation FLEXingNetworkProbe

+ (void)beginObserving {
    __sync_fetch_and_add(&gProbeObserverCount, 1);
}

+ (void)beginStartupCapture {
    if (!__sync_bool_compare_and_swap(&gStartupCaptureActive, 0, 1)) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(timer, ^{
        __sync_lock_test_and_set(&gStartupCaptureActive, 0);
        dispatch_source_cancel(timer);
    });
    dispatch_resume(timer);
}

+ (BOOL)startupCaptureActive {
    return __sync_fetch_and_add(&gStartupCaptureActive, 0) != 0;
}

+ (void)endObserving {
    int32_t value = __sync_sub_and_fetch(&gProbeObserverCount, 1);
    if (value < 0) __sync_bool_compare_and_swap(&gProbeObserverCount, value, 0);
}

+ (BOOL)isObserving {
    return __sync_fetch_and_add(&gProbeObserverCount, 0) > 0;
}

+ (uint64_t)activityVersion {
    return __sync_fetch_and_add(&gProbeVersion, 0);
}

+ (void)recordHost:(NSString *)rawHost source:(NSString *)source {
    if (![self isObserving] && ![self startupCaptureActive]) return;
    NSString *host = FLEXingNetworkNormalizeHost(rawHost);
    if (host.length == 0 || FLEXingProbeIsNoiseHost(host)) return;
    [self _recordHost:host urlString:nil source:source ?: @"DNS" isURL:NO];
}

+ (void)recordURL:(NSURL *)url source:(NSString *)source {
    if (![self isObserving] && ![self startupCaptureActive]) return;
    if (![url isKindOfClass:NSURL.class]) return;
    NSString *host = FLEXingNetworkNormalizeHost(url.host);
    if (host.length == 0 || FLEXingProbeIsNoiseHost(host)) return;
    NSString *absolute = url.absoluteString;
    [self _recordHost:host urlString:absolute.length > 0 ? absolute : nil
               source:source ?: @"URL" isURL:YES];
}

+ (void)_recordHost:(NSString *)host
          urlString:(NSString *)urlString
             source:(NSString *)source
              isURL:(BOOL)isURL {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    if (!gProbeEntries) gProbeEntries = [NSMutableDictionary dictionary];
    FLEXingNetworkProbeEntry *entry = gProbeEntries[host];
    if (!entry) {
        if (gProbeEntries.count >= kFLEXingProbeMaxEntries) {
            // 淘汰最久未出现的条目，保证常驻内存有界。
            NSString *victim = nil;
            NSTimeInterval oldest = DBL_MAX;
            for (NSString *key in gProbeEntries) {
                FLEXingNetworkProbeEntry *candidate = gProbeEntries[key];
                if (candidate.lastSeenAt < oldest) {
                    oldest = candidate.lastSeenAt;
                    victim = key;
                }
            }
            if (victim) [gProbeEntries removeObjectForKey:victim];
        }
        entry = [FLEXingNetworkProbeEntry new];
        entry.host = host;
        entry.firstSeenAt = now;
        entry.sampleURLs = @[];
        gProbeEntries[host] = entry;
    }
    entry.count += 1;
    entry.lastSeenAt = now;
    entry.lastSource = source;
    if ([self isObserving]) entry.realtimeCount += 1;
    if ([self startupCaptureActive]) {
        entry.sawStartup = YES;
        entry.startupCount += 1;
        if (entry.startupFirstSeenAt <= 0) entry.startupFirstSeenAt = now;
        entry.startupLastSeenAt = now;
        entry.startupLastSource = source;
    }
    if (isURL) {
        entry.sawURL = YES;
        if (urlString.length > 0) {
            NSArray<NSString *> *existingSamples = entry.sampleURLs;
            // 同一 URL 重复请求是最常见情况：首项已相同时不重新分配数组。
            if (existingSamples.count == 0) {
                entry.sampleURLs = @[urlString];
            } else if (![existingSamples.firstObject isEqualToString:urlString]) {
                NSMutableArray<NSString *> *samples = [NSMutableArray arrayWithObject:urlString];
                for (NSString *existing in existingSamples) {
                    if (samples.count >= kFLEXingProbeMaxSamples) break;
                    if (![existing isEqualToString:urlString]) [samples addObject:existing];
                }
                entry.sampleURLs = samples;
            }
        }
    } else {
        entry.sawDNS = YES;
    }
    __sync_fetch_and_add(&gProbeVersion, 1);
    [lock unlock];
}

+ (NSArray<FLEXingNetworkProbeEntry *> *)entries {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    NSMutableArray<FLEXingNetworkProbeEntry *> *snapshot =
        [NSMutableArray arrayWithCapacity:gProbeEntries.count];
    for (FLEXingNetworkProbeEntry *entry in gProbeEntries.allValues) {
        [snapshot addObject:[entry copy]];
    }
    [lock unlock];
    [snapshot sortUsingComparator:^NSComparisonResult(FLEXingNetworkProbeEntry *a, FLEXingNetworkProbeEntry *b) {
        if (a.lastSeenAt != b.lastSeenAt) {
            return a.lastSeenAt > b.lastSeenAt ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.host compare:b.host];
    }];
    return snapshot;
}

+ (NSUInteger)entryCount {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    NSUInteger count = gProbeEntries.count;
    [lock unlock];
    return count;
}

+ (void)clear {
    NSLock *lock = FLEXingProbeLock();
    [lock lock];
    [gProbeEntries removeAllObjects];
    __sync_fetch_and_add(&gProbeVersion, 1);
    [lock unlock];
}

@end

#pragma mark - 工具

static NSString *FLEXingProbeFormatTime(NSTimeInterval timestamp) {
    if (timestamp <= 0) return @"-";
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"HH:mm:ss";
    });
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

/// 把字面量 URL 转义成可直接作为 URL 正则使用的模式（只匹配这一条请求）。
static NSString *FLEXingProbeRegexEscapedLiteral(NSString *literal) {
    if (literal.length == 0) return @"";
    NSCharacterSet *meta = [NSCharacterSet characterSetWithCharactersInString:@"\\^$.|?*+()[]{}"];
    NSMutableString *out = [NSMutableString stringWithCapacity:literal.length + 8];
    for (NSUInteger i = 0; i < literal.length; i++) {
        unichar c = [literal characterAtIndex:i];
        if ([meta characterIsMember:c]) [out appendString:@"\\"];
        [out appendFormat:@"%C", c];
    }
    return out;
}

#pragma mark - FLEXingNetworkProbeViewController

@interface FLEXingNetworkProbeViewController ()
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSArray<FLEXingNetworkProbeEntry *> *entries;
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *effectiveRules;
/// 规则变化时重建的缓存匹配器（避免每个 cell / 每次刷新都重新排序校验编译正则）。
@property (nonatomic, strong, nullable) FLEXingNetworkMatcher *matcher;
/// 上一次渲染的（entries + rules）指纹：定时器触发时没变化就不 reloadData。
@property (nonatomic, copy) NSString *snapshotFingerprint;
@property (nonatomic, assign) BOOL observingProbe;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;
// 多选编辑（批量启用 / 停用 / 删除，与测试台网络规则页同款）
@property (nonatomic, assign, readwrite, getter=isSelectionEditing) BOOL selectionEditing;
@property (nonatomic, strong) UIToolbar *selectionToolbar;
@property (nonatomic, strong) UIBarButtonItem *addItem;
@property (nonatomic, strong) UIBarButtonItem *selectItem;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *doneItem;
@property (nonatomic, strong) UIBarButtonItem *enableItem;
@property (nonatomic, strong) UIBarButtonItem *disableItem;
@property (nonatomic, strong) UIBarButtonItem *deleteItem;
@property (nonatomic, copy) NSArray<UIBarButtonItem *> *normalRightItems;
- (void)reloadProbeAndRules;
- (void)refreshSnapshotIfNeededForce:(BOOL)force;
- (FLEXingNetworkRule *)effectiveRuleMatchingRule:(FLEXingNetworkRule *)rule;
- (NSArray<FLEXingNetworkRule *> *)rulesNotMatchingEnabled:(BOOL)enabled
                                                       from:(NSArray<FLEXingNetworkRule *> *)targets;
- (BOOL)enterSelectionMode;
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload;
- (void)exitSelectionMode;
- (void)updateToolbarButtons;
@end

static void FLEXingProbeDarwinCallback(CFNotificationCenterRef center,
                                       void *observer,
                                       CFStringRef name,
                                       const void *object,
                                       CFDictionaryRef userInfo) {
    if (!observer) return;
    FLEXingNetworkProbeViewController *vc = (__bridge FLEXingNetworkProbeViewController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc reloadProbeAndRules];
    });
}

@implementation FLEXingNetworkProbeViewController

- (instancetype)initForCurrentBundle {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        _bundleID = [bundle isKindOfClass:NSString.class] && bundle.length > 0 ? [bundle copy] : @"";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"FlexPatch — 网络规则";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 与测试台网络规则页一致：允许编辑态多选，配合勾选框 / 两指拖动。
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = refresh;

    self.addItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                 target:self
                                                                 action:@selector(addRuleTapped)];
    self.selectItem = [[UIBarButtonItem alloc] initWithTitle:@"选择"
                                                       style:UIBarButtonItemStylePlain
                                                      target:self
                                                      action:@selector(selectTapped)];
    self.selectAllItem = [[UIBarButtonItem alloc] initWithTitle:@"全选"
                                                          style:UIBarButtonItemStylePlain
                                                         target:self
                                                         action:@selector(selectAllTapped)];
    self.doneItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                  target:self
                                                                  action:@selector(doneTapped)];
    FLEXingStyleBarButtonItems(@[self.addItem, self.selectItem, self.selectAllItem, self.doneItem]);
    self.normalRightItems = @[self.addItem, self.selectAllItem, self.selectItem];
    self.navigationItem.rightBarButtonItems = self.normalRightItems;
    [self setupSelectionToolbar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)(self),
                                    FLEXingProbeDarwinCallback,
                                    (__bridge CFStringRef)FLEXingNetworkRulesChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    [self reloadProbeAndRules];
}

#pragma mark - 多选编辑（批量启用 / 停用 / 删除）

- (void)setupSelectionToolbar {
    self.enableItem = [[UIBarButtonItem alloc] initWithTitle:@"启用"
                                                       style:UIBarButtonItemStylePlain
                                                      target:self
                                                      action:@selector(enableSelectedRules)];
    self.disableItem = [[UIBarButtonItem alloc] initWithTitle:@"停用"
                                                        style:UIBarButtonItemStylePlain
                                                       target:self
                                                       action:@selector(disableSelectedRules)];
    self.deleteItem = [[UIBarButtonItem alloc] initWithTitle:@"删除"
                                                       style:UIBarButtonItemStylePlain
                                                      target:self
                                                      action:@selector(deleteSelectedRules)];
    self.deleteItem.tintColor = FLEXingUIDestructiveColor();
    UIBarButtonItem *flex1 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                           target:nil action:nil];
    UIBarButtonItem *flex2 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                           target:nil action:nil];
    self.selectionToolbar = [[UIToolbar alloc] initWithFrame:CGRectZero];
    self.selectionToolbar.items = @[flex1, self.enableItem, self.disableItem, self.deleteItem, flex2];
    self.selectionToolbar.hidden = YES;
    FLEXingStyleToolbarView(self.selectionToolbar);
    [self updateToolbarButtons];
}

- (void)attachSelectionToolbarIfNeeded {
    UIView *host = self.navigationController.view ?: (self.view.superview ?: self.view);
    if (self.selectionToolbar.superview != host) {
        [host addSubview:self.selectionToolbar];
    }
    [host bringSubviewToFront:self.selectionToolbar];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.selectionToolbar) return;
    if (self.selectionEditing) [self attachSelectionToolbarIfNeeded];
    UIView *host = self.selectionToolbar.superview ?: self.view;
    CGRect viewInHost = [self.view convertRect:self.view.bounds toView:host];
    CGFloat bottomInset = host.safeAreaInsets.bottom;
    CGFloat height = 44.0;
    self.selectionToolbar.frame = CGRectMake(CGRectGetMinX(viewInHost),
                                             CGRectGetMaxY(viewInHost) - height - bottomInset,
                                             CGRectGetWidth(viewInHost),
                                             height);
    UIEdgeInsets inset = self.tableView.contentInset;
    CGFloat targetBottom = self.selectionEditing ? height : 0;
    if (fabs(inset.bottom - targetBottom) > 0.5) {
        inset.bottom = targetBottom;
        self.tableView.contentInset = inset;
        self.tableView.verticalScrollIndicatorInsets = inset;
    }
}

- (NSArray<FLEXingNetworkRule *> *)selectedRules {
    NSMutableArray<FLEXingNetworkRule *> *result = [NSMutableArray array];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
        if (indexPath.section != 2) continue;
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.effectiveRules.count) continue;
        [result addObject:self.effectiveRules[(NSUInteger)indexPath.row]];
    }
    return result;
}

- (void)updateToolbarButtons {
    NSUInteger selectedCount = [self selectedRules].count;
    NSUInteger totalCount = self.effectiveRules.count;
    BOOL hasSelection = selectedCount > 0;
    BOOL allSelected = totalCount > 0 && selectedCount >= totalCount;
    self.selectAllItem.title = allSelected ? @"取消全选" : @"全选";
    self.selectAllItem.enabled = totalCount > 0;
    self.enableItem.enabled = hasSelection;
    self.disableItem.enabled = hasSelection;
    self.deleteItem.enabled = hasSelection;
}

- (void)selectTapped {
    if (self.selectionEditing) return;
    if (![self enterSelectionMode]) {
        FLEXingShowNotice(@"没有可选择的规则", @"当前 App 还没有生效的网络规则。");
    }
}

- (void)selectAllTapped {
    if (!self.selectionEditing && ![self enterSelectionMode]) return;
    [self toggleSelectAllRules];
}

- (void)doneTapped {
    [self exitSelectionMode];
}

- (BOOL)enterSelectionMode {
    return [self enterSelectionModeAnimated:YES reload:YES];
}

/// reload=NO 用于两指拖动自动进入：手势进行中不要 reloadData，否则会打断拖动多选。
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload {
    if (self.selectionEditing) return YES;
    if (self.effectiveRules.count == 0) return NO;
    self.selectionEditing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:animated];
    if (reload) {
        [self.tableView reloadData];
    } else {
        // setEditing 不会重新走 cellForRow，已显示的规则行仍挂着 UISwitch，会拦截点击 / 滑选；
        // 这里只隐藏并禁用开关，不移除视图，避免重新布局打乱正在进行的拖动多选。
        for (UITableViewCell *cell in self.tableView.visibleCells) {
            if (![cell.accessoryView isKindOfClass:UISwitch.class]) continue;
            cell.accessoryView.hidden = YES;
            cell.accessoryView.userInteractionEnabled = NO;
        }
    }
    self.navigationItem.rightBarButtonItems = @[self.selectAllItem, self.doneItem];
    self.selectionToolbar.hidden = NO;
    [self attachSelectionToolbarIfNeeded];
    [self.view setNeedsLayout];
    [self updateToolbarButtons];
    return YES;
}

- (void)exitSelectionMode {
    if (!self.selectionEditing) return;
    self.selectionEditing = NO;
    for (NSIndexPath *indexPath in [self.tableView indexPathsForSelectedRows] ?: @[]) {
        [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
    }
    [self.tableView setEditing:NO animated:YES];
    self.selectionToolbar.hidden = YES;
    self.navigationItem.rightBarButtonItems = self.normalRightItems;
    [self.tableView reloadData];
    [self.view setNeedsLayout];
    [self updateToolbarButtons];
}

/// 全选当前生效规则列表；已全选时再点一次取消全选。
- (void)toggleSelectAllRules {
    if (!self.selectionEditing) return;
    NSUInteger totalCount = self.effectiveRules.count;
    if (totalCount == 0) {
        [self updateToolbarButtons];
        return;
    }
    BOOL allSelected = [self selectedRules].count >= totalCount;
    if (allSelected) {
        for (NSIndexPath *indexPath in [self.tableView indexPathsForSelectedRows] ?: @[]) {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    } else {
        for (NSInteger row = 0; row < (NSInteger)totalCount; row++) {
            NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row inSection:2];
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self updateToolbarButtons];
}

/// 返回 targets 中在当前 effectiveRules 里实际生效状态不等于期望值的规则。
- (NSArray<FLEXingNetworkRule *> *)rulesNotMatchingEnabled:(BOOL)enabled
                                                       from:(NSArray<FLEXingNetworkRule *> *)targets {
    NSMutableArray<FLEXingNetworkRule *> *mismatched = [NSMutableArray array];
    for (FLEXingNetworkRule *rule in targets) {
        FLEXingNetworkRule *after = [self effectiveRuleMatchingRule:rule];
        if (!after || after.enabled != enabled) [mismatched addObject:rule];
    }
    return mismatched;
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<FLEXingNetworkRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSError *error = nil;
    BOOL ok = [store setRulesEnabled:enabled
                            forRules:targets
                            bundleID:self.bundleID
                               error:&error];
    FLEXingTraceLaunch(@"netrules.batch",
        [NSString stringWithFormat:@"bundle=%@ want=%d count=%lu ok=%d err=%@",
            self.bundleID ?: @"", enabled ? 1 : 0, (unsigned long)targets.count,
            ok ? 1 : 0, error.localizedDescription ?: @"-"]);
    if (!ok) {
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [FLEXingNetworkFilterRuntime reload];
    [self reloadProbeAndRules];
    // 批量写入后逐条核对生效状态：若被另一份较新的快照（管理端写入 / 其它 App 镜像导入）覆盖，
    // 立刻重放一次（store 每次落盘 savedAt 严格递增，新快照必然比旧快照新）；
    // 仍不一致则保留诊断 trace 并提示，避免「显示已启用、重启后又变回关闭」无声发生。
    NSArray<FLEXingNetworkRule *> *mismatched = [self rulesNotMatchingEnabled:enabled from:targets];
    NSUInteger retried = 0;
    if (mismatched.count > 0) {
        NSError *retryError = nil;
        if ([store setRulesEnabled:enabled forRules:mismatched bundleID:self.bundleID error:&retryError]) {
            retried = mismatched.count;
            [FLEXingNetworkFilterRuntime reload];
            [self reloadProbeAndRules];
            mismatched = [self rulesNotMatchingEnabled:enabled from:targets];
        }
    }
    if (mismatched.count > 0) {
        FLEXingNetworkRule *first = mismatched.firstObject;
        NSString *key = [first dedupeKey];
        NSString *diag = [store diagnosticsSummaryForBundle:self.bundleID ruleKey:key];
        FLEXingTraceLaunch(@"netrules.batch.mismatch",
            [NSString stringWithFormat:@"bundle=%@ want=%d count=%lu retried=%lu firstKey=%@ %@",
                self.bundleID ?: @"", enabled ? 1 : 0, (unsigned long)mismatched.count,
                (unsigned long)retried, key ?: @"", diag ?: @"-"]);
        FLEXingShowNotice(@"部分规则启停未生效",
            [NSString stringWithFormat:@"%lu 条规则的状态被另一份较新的规则快照覆盖，请在管理端重新切换一次。",
                (unsigned long)mismatched.count]);
    } else {
        FLEXingShowNotice(enabled ? @"已启用所选规则" : @"已停用所选规则",
            [NSString stringWithFormat:@"共 %lu 条 · 仅对当前 App 生效", (unsigned long)targets.count]);
    }
    [self exitSelectionMode];
    [self reloadProbeAndRules];
}

- (void)enableSelectedRules  { [self setSelectedRulesEnabled:YES]; }
- (void)disableSelectedRules { [self setSelectedRulesEnabled:NO]; }

- (void)deleteSelectedRules {
    NSArray<FLEXingNetworkRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;
    NSMutableArray<FLEXingNetworkRule *> *localRules = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *subUUIDs = [NSMutableDictionary dictionary];
    for (FLEXingNetworkRule *rule in targets) {
        if (rule.ruleUUID.length == 0) continue;
        BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
        if (isLocal) {
            [localRules addObject:rule];
        } else if (rule.subscriptionID.length > 0) {
            NSMutableArray<NSString *> *list = subUUIDs[rule.subscriptionID];
            if (!list) {
                list = [NSMutableArray array];
                subUUIDs[rule.subscriptionID] = list;
            }
            [list addObject:rule.ruleUUID];
        }
    }
    NSUInteger subscriptionCount = 0;
    for (NSArray<NSString *> *list in subUUIDs.allValues) subscriptionCount += list.count;
    if (localRules.count == 0 && subscriptionCount == 0) return;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (localRules.count > 0) {
        [parts addObject:[NSString stringWithFormat:@"%lu 条本地规则（不可恢复）",
                          (unsigned long)localRules.count]];
    }
    if (subscriptionCount > 0) {
        [parts addObject:[NSString stringWithFormat:@"%lu 条订阅规则（后续订阅更新不会恢复）",
                          (unsigned long)subscriptionCount]];
    }
    NSString *message = [NSString stringWithFormat:@"将删除 %@。", [parts componentsJoinedByString:@"、"]];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"删除所选网络规则", message, @"删除", @"取消", YES, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
        NSError *lastError = nil;
        NSUInteger deletedLocal = 0, deletedSub = 0;
        for (FLEXingNetworkRule *rule in localRules) {
            NSError *error = nil;
            if ([store deleteLocalRuleWithUUID:rule.ruleUUID error:&error]) deletedLocal += 1;
            else lastError = error;
        }
        for (NSString *sid in subUUIDs) {
            NSArray<NSString *> *uuids = subUUIDs[sid];
            NSError *error = nil;
            if ([store deleteSubscriptionRulesWithUUIDs:uuids subscriptionID:sid error:&error]) {
                deletedSub += uuids.count;
            } else {
                lastError = error;
            }
        }
        [FLEXingNetworkFilterRuntime reload];
        [strongSelf exitSelectionMode];
        [strongSelf reloadProbeAndRules];
        NSUInteger totalDeleted = deletedLocal + deletedSub;
        if (totalDeleted == 0 && lastError) {
            FLEXingShowNotice(@"删除失败", lastError.localizedDescription ?: @"无法写入网络规则文件");
            return;
        }
        NSMutableString *detail = [NSMutableString stringWithFormat:@"共 %lu 条",
                                   (unsigned long)totalDeleted];
        if (deletedSub > 0) [detail appendString:@"；订阅规则后续更新不会恢复"];
        FLEXingShowNotice(@"已删除网络规则", detail);
    });
}

- (void)dealloc {
    [self stopTimer];
    [self.selectionToolbar removeFromSuperview];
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
    FLEXingApplyUniformAppearance(self);
    // 只有本页可见时才让 runtime 采集探测记录（viewWillDisappear / dealloc 成对释放）。
    if (!self.observingProbe) {
        self.observingProbe = YES;
        [FLEXingNetworkProbe beginObserving];
    }
    [self reloadProbeAndRules];
    [self startTimer];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    FLEXingApplyUniformAppearance(self);
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopTimer];
    if (self.selectionEditing) [self exitSelectionMode];
    if (self.observingProbe) {
        self.observingProbe = NO;
        [FLEXingNetworkProbe endObserving];
    }
}

- (void)startTimer {
    if (self.refreshTimer) return;
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *timer) {
        // 定时器只比对内存快照指纹；读盘由通知 / 下拉刷新 / 本地修改驱动，不再每 1.5 秒同步读盘。
        [weakSelf refreshSnapshotIfNeededForce:NO];
    }];
}

- (void)stopTimer {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)pullToRefresh {
    [self reloadProbeAndRules];
    [self.refreshControl endRefreshing];
}

- (void)storeDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadProbeAndRules]; });
        return;
    }
    [self reloadProbeAndRules];
}

- (void)reloadProbeAndRules {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSArray<FLEXingNetworkRule *> *rules =
        [store effectiveRulesForBundle:self.bundleID.length > 0 ? self.bundleID : nil] ?: @[];
    self.effectiveRules = rules;
    self.matcher = [[FLEXingNetworkMatcher alloc] initWithRules:rules];
    [self refreshSnapshotIfNeededForce:YES];
}

- (FLEXingNetworkMatcher *)currentMatcher {
    if (!self.matcher) {
        self.matcher = [[FLEXingNetworkMatcher alloc] initWithRules:self.effectiveRules ?: @[]];
    }
    return self.matcher;
}

- (NSString *)snapshotFingerprintForEntries:(NSArray<FLEXingNetworkProbeEntry *> *)entries {
    NSMutableString *fp = [NSMutableString stringWithFormat:@"%lu|", (unsigned long)entries.count];
    for (FLEXingNetworkProbeEntry *entry in entries) {
        [fp appendFormat:@"%@:%lu:%ld|", entry.host, (unsigned long)entry.count, (long)entry.lastSeenAt];
    }
    [fp appendFormat:@"#%lu|", (unsigned long)self.effectiveRules.count];
    for (FLEXingNetworkRule *rule in self.effectiveRules) {
        [fp appendFormat:@"%@:%d:%ld:%d|", [rule dedupeKey], rule.enabled ? 1 : 0,
         (long)rule.priority, rule.action];
    }
    return [fp copy];
}

- (void)refreshSnapshotIfNeededForce:(BOOL)force {
    NSArray<FLEXingNetworkProbeEntry *> *entries = [FLEXingNetworkProbe entries] ?: @[];
    NSString *fingerprint = [self snapshotFingerprintForEntries:entries];
    if (!force && [fingerprint isEqualToString:self.snapshotFingerprint]) return;
    self.snapshotFingerprint = fingerprint;
    self.entries = entries;
    [self.tableView reloadData];
    if (self.selectionEditing) {
        if (self.effectiveRules.count == 0) [self exitSelectionMode];
        else [self updateToolbarButtons];
    }
}

#pragma mark - 匹配状态

/// 用当前生效规则给一条探测记录判定状态：有 URL 样本时逐个样本匹配（覆盖 URL 正则），
/// 没有 URL 时按 DNS 层可覆盖的规则匹配。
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

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return self.entries.count > 0 ? (NSInteger)self.entries.count : 1;
    return self.effectiveRules.count > 0 ? (NSInteger)self.effectiveRules.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"当前 App";
    if (section == 1) {
        return [NSString stringWithFormat:@"探测到的网络活动（%lu）", (unsigned long)self.entries.count];
    }
    return [NSString stringWithFormat:@"当前生效的网络规则（%lu）", (unsigned long)self.effectiveRules.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return [NSString stringWithFormat:
            @"探测记录只保存在当前 App 进程内（最多 400 条），不写盘、不上传。在这里添加的规则会写入网络规则存储并立即生效，同时通过 Darwin 通知同步到 FLEXing 管理端。\n%@",
            [FLEXingNetworkFilterRuntime diagnosticsSummary]];
    }
    if (section == 1) {
        return @"实时活动仅在监控页打开时采集；启动快照为授权后前 20 秒的主机/次数/时间/来源摘要，与实时记录分开展示，不保存 URL 或请求内容、不写盘。WKWebView 内部子资源可能不经过本进程，因此不一定完整。";
    }
    return @"这里只列出对当前 App 生效的规则（本地规则 + 已启用订阅）。每条都能独立开关：专属规则直接改自身开关；全局规则（全部 App）与订阅规则在这里切换只影响当前 App，其它 App 不受影响。本地规则与订阅规则都可删除；删除的订阅规则会记入订阅的删除列表，后续订阅更新不会恢复。右上角「选择」可进入多选，「全选」一次选中全部规则，底部可批量启用 / 停用 / 删除。";
}

- (UITableViewCell *)placeholderCellWithTitle:(NSString *)title detail:(NSString *)detail {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    cell.textLabel.textColor = FLEXingUISecondaryTextColor();
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.font = FLEXingUICaptionFont();
    cell.detailTextLabel.textColor = FLEXingUISecondaryTextColor();
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"当前 App";
            cell.textLabel.font = FLEXingUIBodyFont();
            cell.detailTextLabel.text = self.bundleID.length > 0 ? self.bundleID : @"未知";
            cell.detailTextLabel.font = FLEXingUICaptionFont();
            cell.detailTextLabel.textColor = FLEXingUISecondaryTextColor();
            cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
            cell.detailTextLabel.minimumScaleFactor = 0.6;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        if (indexPath.row == 1) {
            cell.textLabel.text = @"在 FLEXing 管理端打开网络规则";
            cell.textLabel.font = FLEXingUIBodyFont();
            cell.textLabel.textColor = FLEXingUIAccentColor();
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            cell.textLabel.text = @"清空探测记录";
            cell.textLabel.font = FLEXingUIBodyFont();
            cell.textLabel.textColor = FLEXingUIDestructiveColor();
        }
        return cell;
    }

    if (indexPath.section == 1) {
        if (self.entries.count == 0) {
            return [self placeholderCellWithTitle:@"还没有探测到网络活动"
                                           detail:@"在目标 App 里打开页面 / 刷新内容触发网络请求后，这里会自动出现域名与 URL。"];
        }
        FLEXingNetworkProbeEntry *entry = self.entries[(NSUInteger)indexPath.row];
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEXingProbeEntryCell"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"FLEXingProbeEntryCell"];
        }
        cell.textLabel.text = entry.host;
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightMedium];
        cell.textLabel.textColor = FLEXingUIPrimaryTextColor();
        cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        cell.detailTextLabel.numberOfLines = 3;
        cell.detailTextLabel.font = FLEXingUICaptionFont();

        FLEXingNetworkMatcher *matcher = [self currentMatcher];
        FLEXingNetworkMatchResult *match = [self matchEntry:entry matcher:matcher];
        NSString *verdict = nil;
        UIColor *verdictColor = FLEXingUISecondaryTextColor();
        if (match.matched && match.rule) {
            FLEXingNetworkRule *hitRule = match.rule;
            if (match.action == FLEXingNetworkRuleActionBlock) {
                verdict = [NSString stringWithFormat:@"已拦截（%@ %@）",
                           FLEXingNetworkRuleTypeDisplayName(hitRule.type), hitRule.pattern ?: @""];
                verdictColor = FLEXingUIDestructiveColor();
            } else {
                verdict = [NSString stringWithFormat:@"允许（%@ %@）",
                           FLEXingNetworkRuleTypeDisplayName(hitRule.type), hitRule.pattern ?: @""];
                verdictColor = FLEXingUISuccessColor();
            }
        } else {
            verdict = @"未命中规则（放行）";
        }
        NSMutableString *detail = [NSMutableString string];
        NSString *sample = entry.sampleURLs.firstObject;
        if (sample.length > 0) [detail appendFormat:@"%@\n", sample];
        [detail appendFormat:@"%@ · 次数 %lu · 最近 %@",
         verdict, (unsigned long)entry.count, FLEXingProbeFormatTime(entry.lastSeenAt)];
        cell.detailTextLabel.text = detail;
        cell.detailTextLabel.textColor = verdictColor;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }

    if (self.effectiveRules.count == 0) {
        return [self placeholderCellWithTitle:@"当前 App 还没有生效的网络规则"
                                       detail:@"点右上角 + 手动添加，或在「探测到的网络活动」里点一条记录快速添加。"];
    }
    FLEXingNetworkRule *rule = self.effectiveRules[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FLEXingProbeRuleCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"FLEXingProbeRuleCell"];
    }
    cell.textLabel.text = rule.pattern;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = FLEXingUIPrimaryTextColor();
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.font = FLEXingUICaptionFont();

    BOOL isSubscription = rule.subscriptionID.length > 0 && ![rule.source isEqualToString:@"local"];
    NSString *sourceText = isSubscription
        ? [NSString stringWithFormat:@"订阅「%@」", rule.subscriptionName ?: rule.subscriptionID ?: @"未知"]
        : @"本地规则";
    BOOL scopedToApp = rule.appScope.length > 0 && self.bundleID.length > 0 &&
        [rule.appScope isEqualToString:self.bundleID];
    NSString *scopeText = scopedToApp ? @"仅当前 App" : @"全局规则 · 开关仅影响当前 App";
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@ · %@ · 优先级 %ld · %@ · %@",
                               FLEXingNetworkRuleActionDisplayName(rule.action),
                               FLEXingNetworkRuleTypeDisplayName(rule.type),
                               (long)rule.priority, sourceText, scopeText];
    if (!rule.enabled) [detail appendString:@" · 已停用"];
    if (rule.note.length > 0) [detail appendFormat:@"\n%@", rule.note];
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = !rule.enabled
        ? FLEXingUISecondaryTextColor()
        : (rule.action == FLEXingNetworkRuleActionBlock ? FLEXingUIDestructiveColor() : FLEXingUISuccessColor());

    if (self.selectionEditing) {
        // 多选模式下隐藏开关并去掉右侧附件，让系统勾选框正常显示。
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        UISwitch *toggle = [cell.accessoryView isKindOfClass:UISwitch.class]
            ? (UISwitch *)cell.accessoryView : [[UISwitch alloc] init];
        [toggle removeTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        toggle.tag = indexPath.row;
        toggle.on = rule.enabled;
        toggle.enabled = YES;
        toggle.hidden = NO;
        toggle.userInteractionEnabled = YES;
        [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

#pragma mark - 启停 / 删除

- (FLEXingNetworkRule *)effectiveRuleMatchingRule:(FLEXingNetworkRule *)rule {
    if (!rule) return nil;
    NSString *key = [rule dedupeKey];
    if (rule.ruleUUID.length > 0) {
        for (FLEXingNetworkRule *candidate in self.effectiveRules) {
            if ([candidate.ruleUUID isEqualToString:rule.ruleUUID]) return candidate;
        }
    }
    for (FLEXingNetworkRule *candidate in self.effectiveRules) {
        if ([[candidate dedupeKey] isEqualToString:key]) return candidate;
    }
    return nil;
}

- (void)ruleSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.effectiveRules.count) return;
    FLEXingNetworkRule *rule = self.effectiveRules[(NSUInteger)sender.tag];
    BOOL want = sender.isOn;
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSError *error = nil;
    // 按当前 App 独立启停：全局规则 / 订阅规则只写「仅当前 App」覆盖，不影响其它 App；
    // 规则本来就只属于当前 App 时直接改规则自身开关（并清掉该 App 残留覆盖）。
    BOOL ok = [store setRuleEnabled:want
                            forRule:rule
                           bundleID:self.bundleID
                              error:&error];
    FLEXingTraceLaunch(@"netrules.toggle",
        [NSString stringWithFormat:@"bundle=%@ uuid=%@ key=%@ scope=%@ want=%d ok=%d err=%@",
            self.bundleID ?: @"", rule.ruleUUID ?: @"", [rule dedupeKey] ?: @"",
            rule.appScope ?: @"", want ? 1 : 0, ok ? 1 : 0,
            error.localizedDescription ?: @"-"]);
    if (!ok) {
        sender.on = !want;
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [FLEXingNetworkFilterRuntime reload];
    [self reloadProbeAndRules];
    FLEXingNetworkRule *after = [self effectiveRuleMatchingRule:rule];
    if (after && after.enabled != want) {
        // 写入后实际生效状态仍不一致：store 每次落盘 savedAt 严格递增，立刻重放一次，
        // 新快照必然比任何旧快照新，能覆盖掉残留的旧覆盖 / 旧镜像。
        NSError *retryError = nil;
        if ([store setRuleEnabled:want forRule:rule bundleID:self.bundleID error:&retryError]) {
            [FLEXingNetworkFilterRuntime reload];
            [self reloadProbeAndRules];
            after = [self effectiveRuleMatchingRule:rule];
        }
    }
    if (!after || after.enabled != want) {
        NSString *key = [rule dedupeKey];
        NSString *diag = [store diagnosticsSummaryForBundle:self.bundleID ruleKey:key];
        FLEXingTraceLaunch(@"netrules.toggle.mismatch",
            [NSString stringWithFormat:@"bundle=%@ uuid=%@ key=%@ want=%d got=%d %@",
                self.bundleID ?: @"", rule.ruleUUID ?: @"", key ?: @"",
                want ? 1 : 0, after ? (after.enabled ? 1 : 0) : -1, diag ?: @"-"]);
        sender.on = after ? after.enabled : !want;
        FLEXingShowNotice(@"启停未生效",
            @"规则状态被另一份较新的规则快照覆盖，请在管理端重新切换一次该规则。");
    }
}

- (void)deleteRule:(FLEXingNetworkRule *)rule {
    if (rule.ruleUUID.length == 0) return;
    BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
    NSError *error = nil;
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    BOOL ok = isLocal
        ? [store deleteLocalRuleWithUUID:rule.ruleUUID error:&error]
        : [store deleteSubscriptionRuleWithUUID:rule.ruleUUID
                                 subscriptionID:rule.subscriptionID
                                          error:&error];
    if (!ok) {
        FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [FLEXingNetworkFilterRuntime reload];
    [self reloadProbeAndRules];
    FLEXingShowNotice(@"已删除规则", rule.pattern ?: @"");
}

#pragma mark - 添加规则

/// 保存一条本地规则：校验 → 同去重键复用已有 UUID → 写盘 → 本进程热重载。
- (void)persistRule:(FLEXingNetworkRule *)rule {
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
    toSave.enabled = YES;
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
    // 立即热重载本进程匹配器（不等 Darwin 通知绕一圈）；管理端由 store 广播的通知刷新。
    [FLEXingNetworkFilterRuntime reload];
    [self reloadProbeAndRules];
    NSString *scopeText = toSave.appScope.length > 0 ? @"仅当前 App" : @"全部 App";
    FLEXingShowNotice(@"已添加网络规则",
        [NSString stringWithFormat:@"%@ · %@（%@）\n已立即生效，并已同步到 FLEXing 管理端。",
         FLEXingNetworkRuleActionDisplayName(toSave.action), toSave.pattern ?: @"", scopeText]);
}

- (void)addRuleWithType:(FLEXingNetworkRuleType)type
                 action:(FLEXingNetworkRuleAction)action
                pattern:(NSString *)pattern {
    // 这些入口承诺「只作用于当前 App」：bundleID 为空时 appScope 为空串会退化成全局规则，
    // 可能误伤其它 App，因此直接拒绝并引导到管理端添加全局规则。
    if (self.bundleID.length == 0) {
        FLEXingShowNotice(@"无法添加规则",
                          @"未识别到当前 App 的 Bundle ID，无法创建仅当前 App 生效的规则。请在 FLEXing 管理端的网络规则管理中添加全局规则。");
        return;
    }
    NSString *trimmed = [(pattern ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    FLEXingNetworkRule *rule = [FLEXingNetworkRule ruleWithType:type action:action pattern:trimmed];
    // 只作用于当前探测到的 App，避免误伤其它 App；管理端里可以再改成全部 App。
    rule.appScope = self.bundleID;
    rule.priority = 100;
    rule.enabled = YES;
    rule.note = @"FLEX 网络探测添加";
    [self persistRule:rule];
}

- (void)showEntryActionsAtIndexPath:(NSIndexPath *)indexPath {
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
                           action:FLEXingNetworkRuleActionBlock
                          pattern:entry.host];
    }]];
    // 「域名后缀」按基域名（eTLD+1）拦截：123456.xxx.com → xxx.com，
    // 这样同一广告域下任意随机前缀子域名都会被拦截。
    NSString *suffixPattern = FLEXingNetworkSuffixPatternForHost(entry.host) ?: entry.host;
    NSString *suffixTitle = [suffixPattern isEqualToString:entry.host]
        ? @"拦截此域名后缀（含子域名）"
        : [NSString stringWithFormat:@"拦截 %@ 后缀（含全部子域名）", suffixPattern];
    [sheet addAction:[UIAlertAction actionWithTitle:suffixTitle
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomainSuffix
                           action:FLEXingNetworkRuleActionBlock
                          pattern:suffixPattern];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"允许此域名（白名单）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf addRuleWithType:FLEXingNetworkRuleTypeDomain
                           action:FLEXingNetworkRuleActionAllow
                          pattern:entry.host];
    }]];
    if (sampleURL.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"用 URL 正则拦截该请求"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            [weakSelf addRuleWithType:FLEXingNetworkRuleTypeURLRegex
                               action:FLEXingNetworkRuleActionBlock
                              pattern:FLEXingProbeRegexEscapedLiteral(sampleURL)];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制域名"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = entry.host ?: @"";
        FLEXingShowNotice(@"已复制域名", entry.host ?: @"");
    }]];
    if (sampleURL.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制 URL"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            UIPasteboard.generalPasteboard.string = sampleURL;
            FLEXingShowNotice(@"已复制 URL", sampleURL);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.tableView;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showRuleActionsAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.effectiveRules.count) return;
    FLEXingNetworkRule *rule = self.effectiveRules[(NSUInteger)indexPath.row];
    BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:rule.pattern
                         message:[NSString stringWithFormat:@"%@ · %@ · 优先级 %ld",
                                  FLEXingNetworkRuleActionDisplayName(rule.action),
                                  FLEXingNetworkRuleTypeDisplayName(rule.type),
                                  (long)rule.priority]
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"复制匹配内容"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        UIPasteboard.generalPasteboard.string = rule.pattern ?: @"";
        FLEXingShowNotice(@"已复制", rule.pattern ?: @"");
    }]];
    if (isLocal) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"删除这条规则"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            FLEXingShowConfirm(@"删除网络规则",
                               [NSString stringWithFormat:@"「%@」会被永久删除。", rule.pattern ?: @""],
                               @"删除", @"取消", YES, ^{
                [weakSelf deleteRule:rule];
            });
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"删除这条订阅规则"
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            FLEXingShowConfirm(@"删除订阅规则",
                               [NSString stringWithFormat:@"「%@」会从订阅「%@」中移除，后续订阅更新不会恢复（可在管理端订阅详情里清除删除记录）。",
                                rule.pattern ?: @"", rule.subscriptionName ?: rule.subscriptionID ?: @"订阅"],
                               @"删除", @"取消", YES, ^{
                [weakSelf deleteRule:rule];
            });
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.tableView;
        sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptForPatternWithType:(FLEXingNetworkRuleType)type
                          action:(FLEXingNetworkRuleAction)action
                     placeholder:(NSString *)placeholder {
    BOOL allow = (action == FLEXingNetworkRuleActionAllow);
    NSString *title = [NSString stringWithFormat:@"%@%@规则",
                       allow ? @"允许" : @"拦截", FLEXingNetworkRuleTypeDisplayName(type)];
    __weak typeof(self) weakSelf = self;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"只对当前 App 生效"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = placeholder;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.keyboardType = (type == FLEXingNetworkRuleTypeURLRegex || type == FLEXingNetworkRuleTypeKeyword)
            ? UIKeyboardTypeDefault : UIKeyboardTypeURL;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *pattern = alert.textFields.firstObject.text ?: @"";
        [weakSelf addRuleWithType:type action:action pattern:pattern];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)addRuleTapped {
    __weak typeof(self) weakSelf = self;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"手动添加网络规则"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    void (^add)(FLEXingNetworkRuleType, FLEXingNetworkRuleAction, NSString *) =
        ^(FLEXingNetworkRuleType type, FLEXingNetworkRuleAction action, NSString *placeholder) {
            [weakSelf promptForPatternWithType:type action:action placeholder:placeholder];
        };
    [sheet addAction:[UIAlertAction actionWithTitle:@"域名拦截" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        add(FLEXingNetworkRuleTypeDomain, FLEXingNetworkRuleActionBlock, @"example.com");
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"域名后缀拦截（含子域名）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        add(FLEXingNetworkRuleTypeDomainSuffix, FLEXingNetworkRuleActionBlock, @"example.com（含全部子域名）");
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"关键词拦截" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        add(FLEXingNetworkRuleTypeKeyword, FLEXingNetworkRuleActionBlock, @"域名或 URL 关键词，例如 ad");
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"URL 正则拦截" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        add(FLEXingNetworkRuleTypeURLRegex, FLEXingNetworkRuleActionBlock, @"^https?://ad\\.example\\.com/");
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"允许域名（白名单）" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        add(FLEXingNetworkRuleTypeDomain, FLEXingNetworkRuleActionAllow, @"example.com");
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                    CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - 管理端通信 / 清空

- (void)openManagerTapped {
    NSURL *url = [NSURL URLWithString:@"flexing://network"];
    if (!url) return;
    UIApplication *app = UIApplication.sharedApplication;
    if (![app respondsToSelector:@selector(openURL:options:completionHandler:)]) return;
    [app openURL:url options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingShowNotice(@"无法打开 FLEXing 管理端",
                              @"请确认已安装 FLEXing；也可以直接在管理端「导入导出」页管理网络规则。");
        });
    }];
}

- (void)clearTapped {
    [FLEXingNetworkProbe clear];
    [self reloadProbeAndRules];
    FLEXingShowNotice(@"已清空探测记录", @"只清空本次进程内观测到的网络活动，不影响已添加的规则。");
}

#pragma mark - 多选 / 选择行

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // 只有「当前生效的网络规则」分组的规则行能勾选。
    return indexPath.section == 2 && indexPath.row < (NSInteger)self.effectiveRules.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView
shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self tableView:tableView canEditRowAtIndexPath:indexPath];
}

- (NSIndexPath *)tableView:(UITableView *)tableView
  willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        return [self tableView:tableView canEditRowAtIndexPath:indexPath] ? indexPath : nil;
    }
    return indexPath;
}

- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) return NO;
    return [self tableView:tableView canEditRowAtIndexPath:indexPath];
}

- (void)tableView:(UITableView *)tableView
didBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.selectionEditing) {
        // 手势进行中不整表重建、不做动画，避免行位移导致漏选。
        [self enterSelectionModeAnimated:NO reload:NO];
    }
}

- (void)tableViewDidEndMultipleSelectionInteraction:(UITableView *)tableView {
    [self updateToolbarButtons];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) [self updateToolbarButtons];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        [self updateToolbarButtons];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (indexPath.row == 1) [self openManagerTapped];
        else if (indexPath.row == 2) [self clearTapped];
        return;
    }
    if (indexPath.section == 1) {
        if (self.entries.count > 0) [self showEntryActionsAtIndexPath:indexPath];
        return;
    }
    if (self.effectiveRules.count > 0) [self showRuleActionsAtIndexPath:indexPath];
}

@end
