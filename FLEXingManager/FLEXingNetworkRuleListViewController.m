//
//  FLEXingNetworkRuleListViewController.m
//  FLEXingManager
//

#import "FLEXingNetworkRuleListViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingNetworkRuleEditorViewController.h"
#import "FLEXingNetworkMatchTestViewController.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"
#import "../Shared/FLEXingNoticePanel.h"

@interface FLEXingNetRuleSwitch : UISwitch
@property (nonatomic, copy) NSString *ruleUUID;
@property (nonatomic, copy, nullable) NSString *subscriptionID;
@end
@implementation FLEXingNetRuleSwitch
@end

@interface FLEXingNetworkRuleListViewController ()
@property (nonatomic, copy, readwrite, nullable) NSString *subscriptionFilterID;
@property (nonatomic, copy) NSArray<NSDictionary *> *groups;
@property (nonatomic, assign, getter=isSelectionEditing) BOOL selectionEditing;
@property (nonatomic, strong) UIToolbar *selectionToolbar;
@property (nonatomic, strong) UIBarButtonItem *selectItem;
@property (nonatomic, strong) UIBarButtonItem *doneItem;
@property (nonatomic, copy) NSArray<UIBarButtonItem *> *normalRightItems;
@property (nonatomic, strong) UIBarButtonItem *enableItem;
@property (nonatomic, strong) UIBarButtonItem *disableItem;
@property (nonatomic, strong) UIBarButtonItem *deleteItem;
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload;
@end

@implementation FLEXingNetworkRuleListViewController

- (instancetype)initWithSubscriptionFilterID:(NSString *)subscriptionID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _subscriptionFilterID = [subscriptionID copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.subscriptionFilterID ? @"订阅规则" : @"网络规则";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    // 与测试台网络规则页 / 方法规则列表一致：允许编辑态多选，配合两指拖动 / 勾选框滑选手势。
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    self.selectItem = [[UIBarButtonItem alloc]
        initWithTitle:@"选择" style:UIBarButtonItemStylePlain target:self action:@selector(enterSelectionMode)];
    self.doneItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(exitSelectionMode)];
    if (!self.subscriptionFilterID) {
        UIBarButtonItem *testItem = [[UIBarButtonItem alloc]
            initWithTitle:@"测试" style:UIBarButtonItemStylePlain target:self action:@selector(presentMatchTest)];
        UIBarButtonItem *addItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(presentAddRule)];
        self.normalRightItems = @[addItem, testItem, self.selectItem];
    } else {
        self.normalRightItems = @[self.selectItem];
    }
    self.navigationItem.rightBarButtonItems = self.normalRightItems;

    [self setupSelectionToolbar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
    [self reloadFromStore];
}

- (void)setupSelectionToolbar {
    self.enableItem = [[UIBarButtonItem alloc] initWithTitle:@"启用"
                                                       style:UIBarButtonItemStylePlain
                                                      target:self action:@selector(enableSelectedRules)];
    self.disableItem = [[UIBarButtonItem alloc] initWithTitle:@"停用"
                                                        style:UIBarButtonItemStylePlain
                                                       target:self action:@selector(disableSelectedRules)];
    self.deleteItem = [[UIBarButtonItem alloc] initWithTitle:@"删除"
                                                       style:UIBarButtonItemStylePlain
                                                      target:self action:@selector(deleteSelectedRules)];
    self.deleteItem.tintColor = FLEXingDSColorDanger();
    UIBarButtonItem *flex1 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                           target:nil action:nil];
    UIBarButtonItem *flex2 = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                                           target:nil action:nil];
    self.selectionToolbar = [[UIToolbar alloc] initWithFrame:CGRectZero];
    self.selectionToolbar.items = @[flex1, self.enableItem, self.disableItem, self.deleteItem, flex2];
    self.selectionToolbar.hidden = YES;
    // UITableViewController 的 view 就是 tableView，工具栏直接加进去会随列表滚动；
    // 统一在 viewDidLayoutSubviews 里挂到父视图（覆盖层容器）上。
    [self updateToolbarButtons];
}

- (void)attachSelectionToolbarIfNeeded {
    UIView *host = self.view.superview ?: self.view;
    if (self.selectionToolbar.superview != host) {
        [host addSubview:self.selectionToolbar];
    }
    [host bringSubviewToFront:self.selectionToolbar];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.selectionToolbar) return;
    [self attachSelectionToolbarIfNeeded];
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

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFromStore];
}

- (void)pullToRefresh {
    [self reloadFromStore];
    [self.refreshControl endRefreshing];
}

- (void)storeDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    [self reloadFromStore];
}

- (void)reloadFromStore {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    // 刷新前先记下勾选：reloadData 会清空选择，多选态下按原行号恢复。
    NSArray<NSIndexPath *> *selectedBeforeReload =
        self.selectionEditing ? [self.tableView.indexPathsForSelectedRows copy] : nil;
    NSMutableArray<NSDictionary *> *groups = [NSMutableArray array];

    if (self.subscriptionFilterID) {
        FLEXingNetworkSubscription *sub = [store subscriptionWithID:self.subscriptionFilterID];
        if (sub) {
            [groups addObject:@{
                @"title": [NSString stringWithFormat:@"订阅：%@", sub.name ?: sub.urlString ?: @"未知"],
                @"sid": sub.subscriptionID,
                @"rules": sub.rules ?: @[],
            }];
        }
    } else {
        [groups addObject:@{
            @"title": @"本地规则",
            @"sid": [NSNull null],
            @"rules": [store localRules] ?: @[],
        }];
        for (FLEXingNetworkSubscription *sub in [store subscriptions]) {
            [groups addObject:@{
                @"title": [NSString stringWithFormat:@"订阅：%@", sub.name ?: sub.urlString ?: @"未知"],
                @"sid": sub.subscriptionID,
                @"rules": sub.rules ?: @[],
            }];
        }
    }
    self.groups = groups;
    [self.tableView reloadData];
    // 刷新会清掉勾选：多选态下按原行号恢复，避免后台通知/定时刷新把已选清空。
    if (self.selectionEditing) {
        for (NSIndexPath *path in selectedBeforeReload ?: @[]) {
            if (path.section >= (NSInteger)self.groups.count) continue;
            NSArray *rules = self.groups[(NSUInteger)path.section][@"rules"];
            if (path.row < 0 || path.row >= (NSInteger)rules.count) continue;
            [self.tableView selectRowAtIndexPath:path
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self updateToolbarButtons];
}

#pragma mark - 操作

- (void)presentAddRule {
    if (self.subscriptionFilterID) return;
    FLEXingNetworkRuleEditorViewController *editor =
        [[FLEXingNetworkRuleEditorViewController alloc] initWithRule:nil];
    __weak typeof(self) weakSelf = self;
    editor.onSaved = ^{ [weakSelf reloadFromStore]; };
    [self.navigationController pushViewController:editor animated:YES];
}

- (void)presentMatchTest {
    FLEXingNetworkMatchTestViewController *test = [FLEXingNetworkMatchTestViewController new];
    [self.navigationController pushViewController:test animated:YES];
}

#pragma mark - 多选批量操作

- (BOOL)enterSelectionMode {
    return [self enterSelectionModeAnimated:YES reload:YES];
}

/// reload=NO 用于两指拖动自动进入：手势进行中不整表重建、不做动画，避免行位移导致漏选。
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload {
    if (self.selectionEditing) return YES;
    if (self.groups.count == 0) return NO;
    // 没有任何规则时不进入（全是占位行，没有可选对象）。
    BOOL hasAnyRule = NO;
    for (NSDictionary *group in self.groups) {
        if ([group[@"rules"] count] > 0) { hasAnyRule = YES; break; }
    }
    if (!hasAnyRule) {
        if (reload) {
            FLEXingShowNotice(@"暂无可选择的规则",
                              @"当前列表没有网络规则；可在目标 App 的 FLEX 面板或右上角 + 新建。");
        }
        return NO;
    }
    self.selectionEditing = YES;
    [self.tableView setEditing:YES animated:animated];
    self.navigationItem.rightBarButtonItems = @[self.doneItem];
    self.selectionToolbar.hidden = NO;
    [self attachSelectionToolbarIfNeeded];
    [self.view setNeedsLayout];
    if (reload) {
        [self.tableView reloadData];
    } else {
        // setEditing 不会重新走 cellForRow：已显示的规则行仍挂着 UISwitch，会拦截点击 / 滑选；
        // 这里只隐藏并禁用开关，不移除视图，避免重新布局打乱正在进行的拖动多选。
        for (UITableViewCell *cell in self.tableView.visibleCells) {
            cell.accessoryView.hidden = YES;
            cell.accessoryView.userInteractionEnabled = NO;
        }
    }
    [self updateToolbarButtons];
    return YES;
}

- (void)exitSelectionMode {
    if (!self.selectionEditing) return;
    self.selectionEditing = NO;
    for (NSIndexPath *indexPath in [self.tableView.indexPathsForSelectedRows copy]) {
        [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
    }
    [self.tableView setEditing:NO animated:YES];
    self.navigationItem.rightBarButtonItems = self.normalRightItems;
    self.selectionToolbar.hidden = YES;
    [self.tableView reloadData];
    [self.view setNeedsLayout];
    [self updateToolbarButtons];
}

- (void)updateToolbarButtons {
    NSUInteger selectedCount = self.tableView.indexPathsForSelectedRows.count;
    BOOL hasSelection = selectedCount > 0;
    self.enableItem.enabled = hasSelection;
    self.disableItem.enabled = hasSelection;
    self.deleteItem.enabled = hasSelection;
}

/// 当前选中的规则（含所属订阅 ID；本地规则 sid 为 nil）。
- (NSArray<NSDictionary *> *)selectedRuleItems {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSArray<NSIndexPath *> *rows =
        [(self.tableView.indexPathsForSelectedRows ?: @[]) sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *indexPath in rows) {
        if (indexPath.section < 0 || indexPath.section >= (NSInteger)self.groups.count) continue;
        NSDictionary *group = self.groups[(NSUInteger)indexPath.section];
        NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) continue;
        FLEXingNetworkRule *rule = rules[(NSUInteger)indexPath.row];
        if (rule.ruleUUID.length == 0) continue;
        BOOL localGroup = [self isLocalGroup:group];
        NSString *sid = localGroup ? nil : (NSString *)group[@"sid"];
        [result addObject:@{@"rule": rule, @"sid": sid ?: [NSNull null]}];
    }
    return result;
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<NSDictionary *> *items = [self selectedRuleItems];
    if (items.count == 0) return;
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    NSError *lastError = nil;
    NSUInteger changed = 0;
    for (NSDictionary *item in items) {
        FLEXingNetworkRule *rule = item[@"rule"];
        id sidValue = item[@"sid"];
        NSString *sid = [sidValue isKindOfClass:NSString.class] ? (NSString *)sidValue : nil;
        NSError *error = nil;
        if ([store setRuleEnabled:enabled
                             uuid:rule.ruleUUID
                   subscriptionID:sid
                            error:&error]) {
            changed += 1;
        } else {
            lastError = error;
        }
    }
    [self exitSelectionMode];
    [self reloadFromStore];
    if (changed == 0 && lastError) {
        FLEXingShowNotice(@"保存失败", lastError.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    FLEXingShowNotice(enabled ? @"已启用所选规则" : @"已停用所选规则",
        [NSString stringWithFormat:@"共 %lu 条 · 已写入网络规则文件并通知注入进程热重载。",
         (unsigned long)changed]);
}

- (void)enableSelectedRules  { [self setSelectedRulesEnabled:YES]; }
- (void)disableSelectedRules { [self setSelectedRulesEnabled:NO]; }

- (void)deleteSelectedRules {
    NSArray<NSDictionary *> *items = [self selectedRuleItems];
    if (items.count == 0) return;

    NSMutableArray<FLEXingNetworkRule *> *localRules = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *subUUIDs = [NSMutableDictionary dictionary];
    for (NSDictionary *item in items) {
        FLEXingNetworkRule *rule = item[@"rule"];
        id sidValue = item[@"sid"];
        if ([sidValue isKindOfClass:NSString.class] && [(NSString *)sidValue length] > 0) {
            NSString *sid = (NSString *)sidValue;
            NSMutableArray<NSString *> *list = subUUIDs[sid];
            if (!list) {
                list = [NSMutableArray array];
                subUUIDs[sid] = list;
            }
            [list addObject:rule.ruleUUID];
        } else {
            [localRules addObject:rule];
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
        [strongSelf exitSelectionMode];
        [strongSelf reloadFromStore];
        NSUInteger totalDeleted = deletedLocal + deletedSub;
        if (totalDeleted == 0 && lastError) {
            FLEXingShowNotice(@"删除失败", lastError.localizedDescription ?: @"无法写入网络规则文件");
            return;
        }
        NSMutableString *detail = [NSMutableString stringWithFormat:@"共 %lu 条",
                                   (unsigned long)totalDeleted];
        if (deletedLocal > 0 && deletedSub > 0) {
            [detail appendFormat:@"（本地 %lu · 订阅 %lu）",
             (unsigned long)deletedLocal, (unsigned long)deletedSub];
        }
        if (deletedSub > 0) [detail appendString:@"；订阅规则后续更新不会恢复"];
        FLEXingShowNotice(@"已删除网络规则", detail);
    });
}

#pragma mark - Table

- (BOOL)isLocalGroup:(NSDictionary *)group {
    return [group[@"sid"] isKindOfClass:NSNull.class];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.groups.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section >= (NSInteger)self.groups.count) return 0;
    NSDictionary *group = self.groups[(NSUInteger)section];
    NSArray *rules = group[@"rules"];
    if (rules.count == 0) return 1; // 占位提示
    return (NSInteger)rules.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section >= (NSInteger)self.groups.count) return nil;
    NSDictionary *group = self.groups[(NSUInteger)section];
    NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
    NSUInteger enabled = 0;
    for (FLEXingNetworkRule *r in rules) if (r.enabled) enabled++;
    return [NSString stringWithFormat:@"%@（%lu 条 · 启用 %lu）",
            group[@"title"], (unsigned long)rules.count, (unsigned long)enabled];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != (NSInteger)self.groups.count - 1) return nil;
    return @"本页与方法规则完全独立：域名 / 后缀 / 关键词 / Hosts 规则由 DNS 层与 URL 加载层共同拦截；URL 正则只作用于 URL 加载层与 WebView；IP/CIDR 用于直连 IP。左滑可删除本地规则或订阅规则（删除的订阅规则在后续订阅更新中保持隐藏，可在订阅详情里清除删除记录）；订阅规则本身不可编辑。右上角「选择」可多选批量启用 / 停用 / 删除，也可两指按住规则拖动快速多选。在目标 App 的 FLEX 面板「FlexPatch — 网络规则」里探测并添加的规则，会通过容器镜像与 Darwin 通知自动同步到这里。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section >= (NSInteger)self.groups.count) return [UITableViewCell new];
    NSDictionary *group = self.groups[(NSUInteger)indexPath.section];
    NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
    BOOL localGroup = [self isLocalGroup:group];

    if (indexPath.row >= (NSInteger)rules.count) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.editingAccessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = localGroup ? @"暂无本地规则" : @"该订阅暂无规则";
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.text = localGroup
            ? @"点右上角 + 新建，或在「导入导出」页导入 QX / hosts / JSON 规则"
            : @"请到「订阅管理」执行「立即更新」，或等待自动更新";
        cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.numberOfLines = 2;
        return cell;
    }

    FLEXingNetworkRule *rule = rules[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"NetRuleCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"NetRuleCell"];
        cell.backgroundColor = FLEXingDSColorSurface();
    }
    cell.textLabel.text = rule.pattern;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = FLEXingDSColorTextPrimary();
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.textColor = rule.action == FLEXingNetworkRuleActionBlock
        ? FLEXingDSColorDanger() : FLEXingDSColorSuccess();
    NSString *scope = rule.appScope.length > 0 ? rule.appScope : @"全部 App";
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@ · %@ · 优先级 %ld · %@",
                               FLEXingNetworkRuleActionDisplayName(rule.action),
                               FLEXingNetworkRuleTypeDisplayName(rule.type),
                               (long)rule.priority, scope];
    if (rule.hostsIP.length > 0) [detail appendFormat:@" · IP %@", rule.hostsIP];
    if (rule.note.length > 0) [detail appendFormat:@"\n%@", rule.note];
    cell.detailTextLabel.text = detail;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.editingAccessoryType = UITableViewCellAccessoryNone;

    if (self.selectionEditing) {
        // 多选模式下隐藏开关并去掉右侧附件，让系统勾选框正常显示（不覆盖 editingAccessoryType）。
        cell.accessoryView = nil;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        FLEXingNetRuleSwitch *toggle = [cell.accessoryView isKindOfClass:FLEXingNetRuleSwitch.class]
            ? (FLEXingNetRuleSwitch *)cell.accessoryView
            : [[FLEXingNetRuleSwitch alloc] init];
        [toggle removeTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        toggle.ruleUUID = rule.ruleUUID;
        toggle.subscriptionID = localGroup ? nil : (id)group[@"sid"];
        toggle.on = rule.enabled;
        // 两指拖动进入多选时会就地隐藏开关，退出后必须恢复显示与可交互。
        toggle.hidden = NO;
        toggle.userInteractionEnabled = YES;
        [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    // 只有规则行能勾选；各分组的「暂无规则」占位行不出现勾选框。
    if (indexPath.section >= (NSInteger)self.groups.count) return NO;
    NSArray *rules = self.groups[(NSUInteger)indexPath.section][@"rules"];
    return indexPath.row < (NSInteger)rules.count;
}

- (BOOL)tableView:(UITableView *)tableView
shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section >= (NSInteger)self.groups.count) return NO;
    NSArray *rules = self.groups[(NSUInteger)indexPath.section][@"rules"];
    return indexPath.row < (NSInteger)rules.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 多选态只做勾选，不显示删除 / 插入控件。
    return UITableViewCellEditingStyleNone;
}

- (NSIndexPath *)tableView:(UITableView *)tableView
  willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        if (indexPath.section >= (NSInteger)self.groups.count) return nil;
        NSArray *rules = self.groups[(NSUInteger)indexPath.section][@"rules"];
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return nil;
    }
    return indexPath;
}

#pragma mark - 两指拖动多选（与测试台网络规则页一致）

- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section >= (NSInteger)self.groups.count) return NO;
    NSArray *rules = self.groups[(NSUInteger)indexPath.section][@"rules"];
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)rules.count) return NO;
    return rules.count > 0;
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

- (void)ruleSwitchChanged:(FLEXingNetRuleSwitch *)sender {
    NSError *error = nil;
    BOOL ok = [[FLEXingNetworkRuleStore sharedStore] setRuleEnabled:sender.isOn
                                                               uuid:sender.ruleUUID
                                                     subscriptionID:sender.subscriptionID
                                                              error:&error];
    if (!ok) {
        sender.on = !sender.isOn;
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [self reloadFromStore];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        [self updateToolbarButtons];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section >= (NSInteger)self.groups.count) return;
    NSDictionary *group = self.groups[(NSUInteger)indexPath.section];
    NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
    if (indexPath.row >= (NSInteger)rules.count) return;
    FLEXingNetworkRule *rule = rules[(NSUInteger)indexPath.row];
    BOOL localGroup = [self isLocalGroup:group];
    FLEXingNetworkRuleEditorViewController *editor =
        [[FLEXingNetworkRuleEditorViewController alloc] initWithRule:rule readOnly:!localGroup];
    __weak typeof(self) weakSelf = self;
    editor.onSaved = ^{ [weakSelf reloadFromStore]; };
    editor.onDeleted = ^{ [weakSelf reloadFromStore]; };
    [self.navigationController pushViewController:editor animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) [self updateToolbarButtons];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) return nil;
    if (indexPath.section >= (NSInteger)self.groups.count) return nil;
    NSDictionary *group = self.groups[(NSUInteger)indexPath.section];
    NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
    if (indexPath.row >= (NSInteger)rules.count) return nil;
    FLEXingNetworkRule *rule = rules[(NSUInteger)indexPath.row];
    BOOL localGroup = [self isLocalGroup:group];
    NSString *subscriptionID = localGroup ? nil : (id)group[@"sid"];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
        BOOL ok = localGroup
            ? [store deleteLocalRuleWithUUID:rule.ruleUUID error:&error]
            : [store deleteSubscriptionRuleWithUUID:rule.ruleUUID
                                     subscriptionID:subscriptionID
                                              error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
            completionHandler(NO);
            return;
        }
        if (!localGroup) {
            FLEXingShowNotice(@"已删除订阅规则",
                              @"后续订阅更新不会恢复这条规则；可在订阅详情里清除删除记录。");
        }
        [weakSelf reloadFromStore];
        completionHandler(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end
