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

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    if (!self.subscriptionFilterID) {
        UIBarButtonItem *testItem = [[UIBarButtonItem alloc]
            initWithTitle:@"测试" style:UIBarButtonItemStylePlain target:self action:@selector(presentMatchTest)];
        UIBarButtonItem *addItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(presentAddRule)];
        self.navigationItem.rightBarButtonItems = @[addItem, testItem];
    }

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
    return @"本页与方法规则完全独立：域名 / 后缀 / 关键词 / Hosts 规则由 DNS 层与 URL 加载层共同拦截；URL 正则只作用于 URL 加载层与 WebView；IP/CIDR 用于直连 IP。左滑可删除本地规则或订阅规则（删除的订阅规则在后续订阅更新中保持隐藏，可在订阅详情里清除删除记录）；订阅规则本身不可编辑。在目标 App 的 FLEX 面板「FlexPatch — 网络规则」里探测并添加的规则，会通过容器镜像与 Darwin 通知自动同步到这里。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section >= (NSInteger)self.groups.count) return [UITableViewCell new];
    NSDictionary *group = self.groups[(NSUInteger)indexPath.section];
    NSArray<FLEXingNetworkRule *> *rules = group[@"rules"];
    BOOL localGroup = [self isLocalGroup:group];

    if (indexPath.row >= (NSInteger)rules.count) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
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

    FLEXingNetRuleSwitch *toggle = [cell.accessoryView isKindOfClass:FLEXingNetRuleSwitch.class]
        ? (FLEXingNetRuleSwitch *)cell.accessoryView
        : [[FLEXingNetRuleSwitch alloc] init];
    [toggle removeTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    toggle.ruleUUID = rule.ruleUUID;
    toggle.subscriptionID = localGroup ? nil : (id)group[@"sid"];
    toggle.on = rule.enabled;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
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

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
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
