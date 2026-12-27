//
//  FLEXingAppNetworkRulesViewController.m
//  FLEXingManager
//

#import "FLEXingAppNetworkRulesViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingNetworkRuleEditorViewController.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"
#import "../Shared/FLEXingNoticePanel.h"

@interface FLEXingAppNetRuleSwitch : UISwitch
@property (nonatomic, strong, nullable) FLEXingNetworkRule *rule;
@end
@implementation FLEXingAppNetRuleSwitch
@end

@interface FLEXingAppNetworkRulesViewController ()
/// 当前 App 适用的全部规则（未过滤）。
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *allRules;
/// 按搜索词过滤后的规则（表格展示 / 多选操作对象）。
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *rules;
/// 与 allRules 一一对应的预计算小写搜索文本：搜索时不再为每条规则重新拼 haystack。
@property (nonatomic, copy) NSArray<NSString *> *allRuleSearchTexts;
@property (nonatomic, assign, readwrite, getter=isSelectionEditing) BOOL selectionEditing;
@property (nonatomic, strong) UIToolbar *selectionToolbar;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *enableItem;
@property (nonatomic, strong) UIBarButtonItem *disableItem;
@property (nonatomic, strong) UIBarButtonItem *deleteItem;
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload;
@end

@implementation FLEXingAppNetworkRulesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16);
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 与测试台方法规则列表一致：允许编辑态多选，配合两指拖动 / 勾选框滑选手势。
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.allRules = @[];
    self.allRuleSearchTexts = @[];
    self.rules = @[];
    _appSearchHits = @[];
    _searchQuery = @"";

    [self setupSelectionToolbar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
    [self reloadFromStore];
}

- (void)setupSelectionToolbar {
    self.selectAllItem = [[UIBarButtonItem alloc] initWithTitle:@"全选"
                                                          style:UIBarButtonItemStylePlain
                                                         target:self action:@selector(toggleSelectAllRules)];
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
    self.selectionToolbar.items = @[flex1, self.selectAllItem, self.enableItem, self.disableItem, self.deleteItem, flex2];
    self.selectionToolbar.hidden = YES;
    // 注意：UITableViewController 的 view 就是 tableView，工具栏直接加进去会随列表滚动；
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

- (void)storeDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    [self reloadFromStore];
}

- (void)setBundleID:(NSString *)bundleID {
    if (_bundleID == bundleID || [_bundleID isEqualToString:bundleID]) return;
    _bundleID = [bundleID copy];
    [self reloadFromStore];
}

- (void)setSearchQuery:(NSString *)searchQuery {
    [self applySearchQuery:searchQuery appSearchHits:self.appSearchHits];
}

- (void)setAppSearchHits:(NSArray<NSDictionary *> *)appSearchHits {
    [self applySearchQuery:self.searchQuery appSearchHits:appSearchHits];
}

- (void)applySearchQuery:(NSString *)searchQuery appSearchHits:(NSArray<NSDictionary *> *)appSearchHits {
    NSString *next = searchQuery ?: @"";
    NSArray<NSDictionary *> *nextHits = appSearchHits ?: @[];
    BOOL queryChanged = !(_searchQuery == next || [_searchQuery isEqualToString:next]);
    NSArray<NSDictionary *> *currentHits = _appSearchHits ?: @[];
    BOOL hitsChanged = !(currentHits == nextHits || [currentHits isEqualToArray:nextHits]);
    if (!queryChanged && !hitsChanged) return;

    if (queryChanged) {
        _searchQuery = [next copy];
        // 只重过滤内存里的规则与预计算文本，不重读磁盘、不重新拼每条规则的搜索文本。
        self.rules = [self filteredRulesFromRules:self.allRules];
    }
    if (hitsChanged) {
        _appSearchHits = [nextHits copy];
    }
    if (self.isViewLoaded) {
        [self.tableView reloadData];
        [self updateToolbarButtons];
    }
    if (queryChanged && self.onCountsChanged) self.onCountsChanged();
}

#pragma mark - 数据

- (void)reloadFromStore {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSString *bundle = self.bundleID;
    NSArray<FLEXingNetworkRule *> *all = bundle.length > 0
        ? ([store displayRulesForBundle:bundle] ?: @[]) : @[];
    self.allRules = all;
    self.allRuleSearchTexts = [self searchTextsForRules:all];
    self.rules = [self filteredRulesFromRules:all];
    if (!self.isViewLoaded) return;
    [self.tableView reloadData];
    [self updateToolbarButtons];
    if (self.onCountsChanged) self.onCountsChanged();
}

- (NSArray<NSString *> *)searchTextsForRules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:rules.count];
    for (FLEXingNetworkRule *rule in rules) {
        NSString *haystack = [self searchHaystackForRule:rule];
        [texts addObject:haystack.lowercaseString ?: @""];
    }
    return [texts copy];
}

- (NSArray<FLEXingNetworkRule *> *)filteredRulesFromRules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSString *trimmed = [(self.searchQuery ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return rules;
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    for (NSString *part in [trimmed componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]) {
        if (part.length > 0) [tokens addObject:part.lowercaseString];
    }
    if (tokens.count == 0) return rules;
    BOOL useCache = rules == self.allRules && self.allRuleSearchTexts.count == rules.count;
    NSMutableArray<FLEXingNetworkRule *> *out = [NSMutableArray array];
    for (NSUInteger i = 0; i < rules.count; i++) {
        FLEXingNetworkRule *rule = rules[i];
        // 搜索文本已按 allRules 预计算并小写化；只有非 allRules 的临时数组才现拼。
        NSString *haystack = useCache
            ? self.allRuleSearchTexts[i]
            : [self searchHaystackForRule:rule].lowercaseString;
        BOOL matches = YES;
        for (NSString *token in tokens) {
            if ([haystack rangeOfString:token
                                options:(NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch)].location == NSNotFound) {
                matches = NO;
                break;
            }
        }
        if (matches) [out addObject:rule];
    }
    return [out copy];
}

- (NSString *)searchHaystackForRule:(FLEXingNetworkRule *)rule {
    BOOL isSubscription = rule.subscriptionID.length > 0 && ![rule.source isEqualToString:@"local"];
    NSString *sourceText = isSubscription
        ? [NSString stringWithFormat:@"订阅 %@", rule.subscriptionName ?: rule.subscriptionID ?: @""]
        : @"本地规则";
    NSString *scopeText = rule.appScope.length > 0
        ? rule.appScope
        : @"全局 全部App 所有App";
    NSArray<NSString *> *parts = @[
        rule.pattern ?: @"",
        rule.hostsIP ?: @"",
        FLEXingNetworkRuleTypeDisplayName(rule.type),
        FLEXingNetworkRuleTypeIdentifier(rule.type),
        FLEXingNetworkRuleActionDisplayName(rule.action),
        rule.note ?: @"",
        sourceText,
        scopeText,
        self.appName ?: @"",
        self.bundleID ?: @"",
        [NSString stringWithFormat:@"%ld", (long)rule.priority],
    ];
    return [parts componentsJoinedByString:@" "];
}

- (NSUInteger)enabledCountInRules:(NSArray<FLEXingNetworkRule *> *)rules {
    NSUInteger count = 0;
    for (FLEXingNetworkRule *rule in rules) {
        if (rule.enabled) count += 1;
    }
    return count;
}

- (BOOL)hasActiveQuery {
    NSString *trimmed = [(self.searchQuery ?: @"") stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length > 0;
}

- (BOOL)isAppHitsSection:(NSInteger)section {
    return self.appSearchHits.count > 0 && section == 0;
}

- (NSInteger)rulesSectionIndex {
    return self.appSearchHits.count > 0 ? 1 : 0;
}

- (NSUInteger)matchedRuleCount {
    return self.rules.count;
}

- (NSUInteger)totalRuleCount {
    return self.allRules.count;
}

- (NSArray<FLEXingNetworkRule *> *)rulesForSection:(NSInteger)section {
    return [self isAppHitsSection:section] ? @[] : self.rules;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.appSearchHits.count > 0 ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if ([self isAppHitsSection:section]) return (NSInteger)self.appSearchHits.count;
    return self.rules.count > 0 ? (NSInteger)self.rules.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if ([self isAppHitsSection:section]) {
        return [NSString stringWithFormat:@"匹配的应用（%lu 个 · 点选切换）",
                (unsigned long)self.appSearchHits.count];
    }
    NSString *name = self.appName.length > 0 ? self.appName : (self.bundleID ?: @"当前 App");
    NSUInteger enabled = [self enabledCountInRules:self.rules];
    if ([self hasActiveQuery]) {
        return [NSString stringWithFormat:@"%@ · 匹配 %lu / 共 %lu 条（生效 %lu）",
                name, (unsigned long)self.rules.count,
                (unsigned long)self.allRules.count, (unsigned long)enabled];
    }
    return [NSString stringWithFormat:@"%@ · 网络规则 %lu 条（生效 %lu）",
            name, (unsigned long)self.rules.count, (unsigned long)enabled];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != [self rulesSectionIndex]) return nil;
    return @"这里列出对当前 App 生效的全部网络规则（本地规则 + 已启用订阅，含全局规则与该 App 专属规则）。每条可像方法规则一样独立开关：专属规则直接改自身开关；全局规则（全部 App）与订阅规则在这里切换只影响当前 App，其它 App 不受影响。点行可编辑（订阅规则只读但可删除），本地规则与订阅规则都支持左滑删除，右上角「选择」可批量启用 / 停用 / 删除（底部左侧「全选」可一次选中当前列表全部规则）；删除的订阅规则会记入订阅的删除列表，后续订阅更新不会恢复。若这里大量规则显示停用、而管理端「网络规则」总列表里是开启的，说明当前 App 存有「仅此 App 停用」覆盖：点右上角「选择」→ 全选 →「启用」即可清除覆盖并恢复跟随全局 / 订阅开关。";
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self isAppHitsSection:indexPath.section]) return NO;
    return indexPath.row < (NSInteger)self.rules.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        if ([self isAppHitsSection:indexPath.section]) return nil;
        if (indexPath.row >= (NSInteger)self.rules.count) return nil;
    }
    return indexPath;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self isAppHitsSection:indexPath.section]) {
        if (indexPath.row >= (NSInteger)self.appSearchHits.count) return [UITableViewCell new];
        NSDictionary *hit = self.appSearchHits[(NSUInteger)indexPath.row];
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.backgroundColor = FLEXingDSColorSurface();
        NSString *name = hit[@"name"] ?: @"";
        NSString *bundle = hit[@"bundleID"] ?: @"";
        NSUInteger ruleCount = [hit[@"ruleCount"] unsignedIntegerValue];
        NSUInteger enabled = [hit[@"enabledCount"] unsignedIntegerValue];
        cell.textLabel.text = name.length > 0 ? name : bundle;
        cell.textLabel.font = FLEXingDSFontRowTitle();
        cell.textLabel.textColor = FLEXingDSColorTextPrimary();
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 网络规则 %lu 条（生效 %lu）%@",
                                     bundle, (unsigned long)ruleCount, (unsigned long)enabled,
                                     [bundle isEqualToString:(self.bundleID ?: @"")] ? @" · 当前" : @""];
        cell.detailTextLabel.font = FLEXingDSFontFootnote();
        cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        cell.selectionStyle = self.selectionEditing
            ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        cell.accessoryType = self.selectionEditing ? UITableViewCellAccessoryNone
                                                   : UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if (self.rules.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = FLEXingDSColorSurface();
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.font = FLEXingDSFontFootnote();
        cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
        if ([self hasActiveQuery] && self.allRules.count > 0) {
            cell.textLabel.text = @"没有匹配的网络规则";
            cell.detailTextLabel.text = @"支持按 App 名 / Bundle ID、域名、IP、类型、动作、来源、备注搜索；多个关键词用空格分隔。";
        } else {
            cell.textLabel.text = @"此 App 还没有生效的网络规则";
            cell.detailTextLabel.text = @"在目标 App 的 FLEX 面板「FlexPatch — 网络规则」里探测并添加，或点右上角 + 新建规则（作用域已预填当前 App，留空表示全部 App）。";
        }
        return cell;
    }

    FLEXingNetworkRule *rule = self.rules[(NSUInteger)indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"AppNetRuleCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"AppNetRuleCell"];
        cell.backgroundColor = FLEXingDSColorSurface();
    }
    cell.textLabel.text = rule.pattern;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:15.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = rule.enabled ? FLEXingDSColorTextPrimary() : FLEXingDSColorTextSecondary();
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

    BOOL isSubscription = rule.subscriptionID.length > 0 && ![rule.source isEqualToString:@"local"];
    BOOL scopedToApp = rule.appScope.length > 0 &&
        [rule.appScope isEqualToString:(self.bundleID ?: @"")];
    NSString *sourceText = isSubscription
        ? [NSString stringWithFormat:@"订阅「%@」", rule.subscriptionName ?: rule.subscriptionID ?: @"未知"]
        : @"本地规则";
    NSString *scopeText = scopedToApp ? @"仅此 App" : @"全局规则";
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@ · %@ · 优先级 %ld · %@ · %@",
                               FLEXingNetworkRuleActionDisplayName(rule.action),
                               FLEXingNetworkRuleTypeDisplayName(rule.type),
                               (long)rule.priority, sourceText, scopeText];
    if (rule.hostsIP.length > 0) [detail appendFormat:@" · IP %@", rule.hostsIP];
    if (!rule.enabled) [detail appendString:@" · 已停用（仅此 App）"];
    if (rule.note.length > 0) [detail appendFormat:@"\n%@", rule.note];
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.numberOfLines = 2;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.textColor = !rule.enabled
        ? FLEXingDSColorTextSecondary()
        : (rule.action == FLEXingNetworkRuleActionBlock ? FLEXingDSColorDanger() : FLEXingDSColorSuccess());

    if (self.selectionEditing) {
        // 多选模式下隐藏开关并去掉右侧附件，让系统勾选框正常显示（不覆盖 editingAccessoryType）。
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        FLEXingAppNetRuleSwitch *toggle = [cell.accessoryView isKindOfClass:FLEXingAppNetRuleSwitch.class]
            ? (FLEXingAppNetRuleSwitch *)cell.accessoryView
            : [[FLEXingAppNetRuleSwitch alloc] init];
        [toggle removeTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        toggle.rule = rule;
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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) {
        [self updateToolbarButtons];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ([self isAppHitsSection:indexPath.section]) {
        if (indexPath.row < (NSInteger)self.appSearchHits.count) {
            NSString *bundle = self.appSearchHits[(NSUInteger)indexPath.row][@"bundleID"];
            if (bundle.length > 0 && self.onSelectApp) self.onSelectApp(bundle);
        }
        return;
    }
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) return;
    FLEXingNetworkRule *rule = self.rules[(NSUInteger)indexPath.row];
    BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
    FLEXingNetworkRuleEditorViewController *editor =
        [[FLEXingNetworkRuleEditorViewController alloc] initWithRule:rule readOnly:!isLocal];
    __weak typeof(self) weakSelf = self;
    editor.onSaved = ^{ [weakSelf reloadFromStore]; };
    editor.onDeleted = ^{ [weakSelf reloadFromStore]; };
    [self.navigationController pushViewController:editor animated:YES];
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) [self updateToolbarButtons];
}

#pragma mark - 两指拖动多选（与测试台方法规则列表一致）

- (BOOL)tableView:(UITableView *)tableView
shouldBeginMultipleSelectionInteractionAtIndexPath:(NSIndexPath *)indexPath {
    if ([self isAppHitsSection:indexPath.section]) return NO;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) return NO;
    return self.rules.count > 0;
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

#pragma mark - 单条启停

- (void)ruleSwitchChanged:(FLEXingAppNetRuleSwitch *)sender {
    FLEXingNetworkRule *rule = sender.rule;
    if (!rule) return;
    NSError *error = nil;
    BOOL ok = [[FLEXingNetworkRuleStore sharedStore] setRuleEnabled:sender.isOn
                                                              forRule:rule
                                                             bundleID:self.bundleID
                                                                error:&error];
    if (!ok) {
        sender.on = !sender.isOn;
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    [self reloadFromStore];
}

#pragma mark - 多选批量操作

- (BOOL)enterSelectionMode {
    return [self enterSelectionModeAnimated:YES reload:YES];
}

/// reload=NO 用于两指拖动自动进入：手势进行中不要 reloadData，否则会打断拖动多选。
- (BOOL)enterSelectionModeAnimated:(BOOL)animated reload:(BOOL)reload {
    if (self.selectionEditing) return YES;
    if (self.rules.count == 0) return NO;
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
            cell.accessoryView.hidden = YES;
            cell.accessoryView.userInteractionEnabled = NO;
        }
    }
    self.selectionToolbar.hidden = NO;
    [self attachSelectionToolbarIfNeeded];
    [self.view setNeedsLayout];
    [self updateToolbarButtons];
    if (self.onSelectionStarted) self.onSelectionStarted();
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
    [self.tableView reloadData];
    [self.view setNeedsLayout];
    [self updateToolbarButtons];
    if (self.onSelectionEnded) self.onSelectionEnded();
}

- (NSArray<FLEXingNetworkRule *> *)selectedRules {
    NSMutableArray<FLEXingNetworkRule *> *result = [NSMutableArray array];
    for (NSIndexPath *indexPath in self.tableView.indexPathsForSelectedRows ?: @[]) {
        if ([self isAppHitsSection:indexPath.section]) continue;
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) continue;
        [result addObject:self.rules[(NSUInteger)indexPath.row]];
    }
    return result;
}

- (void)updateToolbarButtons {
    NSUInteger selectedCount = [self selectedRules].count;
    NSUInteger totalCount = self.rules.count;
    BOOL hasSelection = selectedCount > 0;
    BOOL allSelected = totalCount > 0 && selectedCount >= totalCount;
    self.selectAllItem.title = allSelected ? @"取消全选" : @"全选";
    self.selectAllItem.enabled = totalCount > 0;
    self.enableItem.enabled = hasSelection;
    self.disableItem.enabled = hasSelection;
    self.deleteItem.enabled = hasSelection;
}

/// 全选当前列表（含搜索过滤后的结果）里的全部规则；已全选时再点一次取消全选。
- (void)toggleSelectAllRules {
    if (!self.selectionEditing) return;
    NSUInteger totalCount = self.rules.count;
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
        NSInteger section = [self rulesSectionIndex];
        for (NSInteger row = 0; row < (NSInteger)totalCount; row++) {
            NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row inSection:section];
            [self.tableView selectRowAtIndexPath:indexPath
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
        }
    }
    [self updateToolbarButtons];
}

- (void)setSelectedRulesEnabled:(BOOL)enabled {
    NSArray<FLEXingNetworkRule *> *targets = [self selectedRules];
    if (targets.count == 0) return;
    NSError *error = nil;
    BOOL ok = [[FLEXingNetworkRuleStore sharedStore] setRulesEnabled:enabled
                                                            forRules:targets
                                                            bundleID:self.bundleID
                                                               error:&error];
    if (!ok) {
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    FLEXingShowNotice(enabled ? @"已启用所选规则" : @"已停用所选规则",
        [NSString stringWithFormat:@"共 %lu 条 · 仅对当前 App 生效", (unsigned long)targets.count]);
    [self exitSelectionMode];
    [self reloadFromStore];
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

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectionEditing) return nil;
    if ([self isAppHitsSection:indexPath.section]) return nil;
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) return nil;
    FLEXingNetworkRule *rule = self.rules[(NSUInteger)indexPath.row];
    if (rule.ruleUUID.length == 0) return nil;
    BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
    if (!isLocal && rule.subscriptionID.length == 0) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
        BOOL ok = isLocal
            ? [store deleteLocalRuleWithUUID:rule.ruleUUID error:&error]
            : [store deleteSubscriptionRuleWithUUID:rule.ruleUUID
                                     subscriptionID:rule.subscriptionID
                                              error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
            completionHandler(NO);
            return;
        }
        if (!isLocal) {
            FLEXingShowNotice(@"已删除订阅规则",
                              @"后续订阅更新不会恢复这条规则；可在订阅详情里清除删除记录。");
        }
        [weakSelf reloadFromStore];
        completionHandler(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end
