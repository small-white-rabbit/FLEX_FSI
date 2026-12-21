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
@property (nonatomic, copy) NSArray<FLEXingNetworkRule *> *rules;
@end

@implementation FLEXingAppNetworkRulesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 16, 0, 16);

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(storeDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
    [self reloadFromStore];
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

- (void)reloadFromStore {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSString *bundle = self.bundleID;
    self.rules = bundle.length > 0 ? ([store displayRulesForBundle:bundle] ?: @[]) : @[];
    [self.tableView reloadData];
    if (self.onCountsChanged) self.onCountsChanged();
}

- (NSUInteger)enabledCount {
    NSUInteger count = 0;
    for (FLEXingNetworkRule *rule in self.rules) {
        if (rule.enabled) count += 1;
    }
    return count;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.rules.count > 0 ? (NSInteger)self.rules.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSString *name = self.appName.length > 0 ? self.appName : (self.bundleID ?: @"当前 App");
    return [NSString stringWithFormat:@"%@ · 网络规则 %lu 条（生效 %lu）",
            name, (unsigned long)self.rules.count, (unsigned long)[self enabledCount]];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"这里列出对当前 App 生效的全部网络规则（本地规则 + 已启用订阅，含全局规则与该 App 专属规则）。每条可像方法规则一样独立开关：专属规则直接改自身开关；全局规则（全部 App）在这里关掉只影响当前 App，其它 App 不受影响。本地规则左滑可删除，点行可编辑；订阅规则只读，随订阅更新整体替换。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.rules.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = FLEXingDSColorSurface();
        cell.textLabel.text = @"此 App 还没有生效的网络规则";
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.text = @"在目标 App 的 FLEX 面板「FlexPatch — 网络规则」里探测并添加，或在「导入导出 → 网络规则管理」新建规则（作用域留空表示全部 App，填此 App 的 Bundle ID 表示仅此 App）。";
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.font = FLEXingDSFontFootnote();
        cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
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

    FLEXingAppNetRuleSwitch *toggle = [cell.accessoryView isKindOfClass:FLEXingAppNetRuleSwitch.class]
        ? (FLEXingAppNetRuleSwitch *)cell.accessoryView
        : [[FLEXingAppNetRuleSwitch alloc] init];
    [toggle removeTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    toggle.rule = rule;
    toggle.on = rule.enabled;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

#pragma mark - 启停 / 编辑 / 删除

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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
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

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.rules.count) return nil;
    FLEXingNetworkRule *rule = self.rules[(NSUInteger)indexPath.row];
    BOOL isLocal = rule.subscriptionID.length == 0 || [rule.source isEqualToString:@"local"];
    if (!isLocal) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        BOOL ok = [[FLEXingNetworkRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
            completionHandler(NO);
            return;
        }
        [weakSelf reloadFromStore];
        completionHandler(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end
