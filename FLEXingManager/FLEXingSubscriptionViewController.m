//
//  FLEXingSubscriptionViewController.m
//  FLEXingManager
//

#import "FLEXingSubscriptionViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingNetworkSubscriptionManager.h"
#import "FLEXingNetworkRuleListViewController.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"

static NSString *FLEXingSubscriptionFormatTime(NSTimeInterval timestamp) {
    if (timestamp <= 0) return @"从未";
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:timestamp];
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm";
    });
    return [formatter stringFromDate:date];
}

static NSString * const kFLEXingSubscriptionListFooterText =
    @"订阅独立联网下载与更新：支持手动刷新、到期自动刷新、启停与删除；更新时按订阅源整体替换规则，失败或解析不到规则时保留旧规则并记录错误。订阅内容会自动识别：网络规则进网络规则库，方法规则（FLEXing 规则 JSON / Flex3 patches.plist）进方法规则库并标记为「订阅」（在「测试台」对应 App 下可见，详情页可单独查看）；两者同时存在时分别导入。单条订阅网络规则可在「查看规则」或测试台网络规则页左滑删除，订阅方法规则可在「查看方法规则」里左滑删除，删除后会记入删除列表、后续更新不会恢复；在订阅详情里可「清除已删除记录」。订阅配置可通过「导入导出」页导入导出、按 URL 去重合并。\n\n若更新报「A data connection is not currently allowed.」或提示蜂窝数据受限：请到 FLEXing「设置 → 网络权限」点「刷新网络权限」，再到系统「设置 → 蜂窝网络 → 使用 WLAN 与蜂窝网络的 App」中把 FLEXing 设为「WLAN 与蜂窝网络」。";

static NSString * const kFLEXingSubscriptionMethodRulesFooterText =
    @"这些方法规则由订阅自动导入，与本地规则共用规则库，在「测试台」对应 App 下可见；订阅更新时整体替换并保留逐条启停。左滑可删除，删除后会记入该订阅的删除列表，后续更新不会恢复（可在订阅详情里「清除已删除记录」）。";

/// 分组脚注：自绘多行 UILabel，避免系统脚注视图先按单行布局导致长文案被截断，
/// 同时由本视图控制上下留白，让说明文字紧贴分组卡片而不是隔着一大段空白。
@interface FLEXingSubscriptionFooterView : UITableViewHeaderFooterView
@property (nonatomic, strong) UILabel *flexFootnoteLabel;
@end

@implementation FLEXingSubscriptionFooterView

- (instancetype)initWithReuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithReuseIdentifier:reuseIdentifier];
    if (self) {
        self.contentView.backgroundColor = UIColor.clearColor;
        self.backgroundColor = UIColor.clearColor;

        _flexFootnoteLabel = [[UILabel alloc] init];
        _flexFootnoteLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexFootnoteLabel.numberOfLines = 0;
        _flexFootnoteLabel.lineBreakMode = NSLineBreakByCharWrapping;
        _flexFootnoteLabel.font = FLEXingDSFontFootnote();
        _flexFootnoteLabel.textColor = FLEXingDSColorTextSecondary();
        [_flexFootnoteLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                            forAxis:UILayoutConstraintAxisVertical];
        [self.contentView addSubview:_flexFootnoteLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_flexFootnoteLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [_flexFootnoteLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
            [_flexFootnoteLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_flexFootnoteLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor
                                                            constant:-12.0],
        ]];
    }
    return self;
}

@end

/// 按表格宽度测量脚注文字高度（自绘脚注左右各 16pt 缩进 + 分组页脚可能存在的额外缩进）。
static CGFloat FLEXingSubscriptionFooterHeight(NSString *text, UITableView *tableView) {
    if (text.length == 0) return 0;
    CGFloat width = CGRectGetWidth(tableView.bounds);
    if (width <= 0) width = CGRectGetWidth(UIScreen.mainScreen.bounds);
    // insetGrouped 的页眉/页脚视图可能再带一层左右缩进；按 48pt×2 预留宽度，宁可多算高度也不截断。
    CGFloat textWidth = MAX(width - 96.0, 120.0);
    CGRect rect = [text boundingRectWithSize:CGSizeMake(textWidth, CGFLOAT_MAX)
                                     options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                  attributes:@{NSFontAttributeName: FLEXingDSFontFootnote()}
                                     context:nil];
    return ceil(CGRectGetHeight(rect)) + 12.0;
}

#pragma mark - 订阅方法规则列表

/// 订阅里自动识别出的方法规则（FLEXingRule）列表：按订阅过滤，支持逐条启停与左滑删除。
@interface FLEXingSubscriptionMethodRulesViewController : UITableViewController
@property (nonatomic, copy) NSString *subscriptionID;
@property (nonatomic, strong) NSArray<FLEXingRule *> *rules;
@end

@implementation FLEXingSubscriptionMethodRulesViewController

- (instancetype)initWithSubscriptionID:(NSString *)subscriptionID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _subscriptionID = [subscriptionID copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"订阅方法规则";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64;
    [self reloadFromStore];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFromStore];
}

- (void)reloadFromStore {
    self.rules = [[FLEXingRuleStore sharedStore] subscriptionRulesForSubscriptionID:self.subscriptionID] ?: @[];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.rules.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.rules.count > 0
        ? [NSString stringWithFormat:@"方法规则（%lu）", (unsigned long)self.rules.count]
        : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return kFLEXingSubscriptionMethodRulesFooterText;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return FLEXingSubscriptionFooterHeight(kFLEXingSubscriptionMethodRulesFooterText, tableView);
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    FLEXingSubscriptionFooterView *footer =
        (FLEXingSubscriptionFooterView *)[tableView dequeueReusableHeaderFooterViewWithIdentifier:@"SubMethodRuleFooter"];
    if (!footer) {
        footer = [[FLEXingSubscriptionFooterView alloc] initWithReuseIdentifier:@"SubMethodRuleFooter"];
    }
    footer.flexFootnoteLabel.text = kFLEXingSubscriptionMethodRulesFooterText;
    return footer;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.rules.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.backgroundColor = FLEXingDSColorSurface();
        cell.textLabel.text = @"暂无方法规则";
        cell.textLabel.font = FLEXingDSFontBody();
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SubMethodRuleCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SubMethodRuleCell"];
    }
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    NSString *target = rule.selector.length > 0
        ? [NSString stringWithFormat:@"%@.%@", rule.className ?: @"?", rule.selector]
        : (rule.className ?: @"?");
    cell.backgroundColor = FLEXingDSColorSurface();
    cell.textLabel.text = rule.name.length > 0 ? rule.name : target;
    cell.textLabel.font = FLEXingDSFontRowTitle();
    cell.textLabel.textColor = rule.enabled ? FLEXingDSColorTextPrimary() : FLEXingDSColorTextSecondary();
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ · %@",
                                 rule.bundleIdentifier ?: @"-",
                                 FLEXingRuleActionDisplayName(rule.action),
                                 FLEXingRuleLayerShortName(rule.layer),
                                 target];

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = rule.enabled;
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(ruleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)ruleSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.rules.count) return;
    FLEXingRule *rule = self.rules[(NSUInteger)sender.tag];
    FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
    [store applyEnabled:sender.isOn toRulesWithUUIDs:@[rule.ruleUUID]];
    [store schedulePersistAfter:0];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:
                             [NSIndexPath indexPathForRow:sender.tag inSection:0]];
    cell.textLabel.textColor = sender.isOn ? FLEXingDSColorTextPrimary() : FLEXingDSColorTextSecondary();
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.rules.count) return nil;
    FLEXingRule *rule = self.rules[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        BOOL ok = [[FLEXingRuleStore sharedStore] deleteLocalRuleWithUUID:rule.ruleUUID error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入规则文件");
            completionHandler(NO);
            return;
        }
        FLEXingShowNotice(@"已删除订阅方法规则",
                          @"后续订阅更新不会恢复这条规则；可在订阅详情里清除删除记录。");
        [weakSelf reloadFromStore];
        completionHandler(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end

#pragma mark - 订阅详情

@interface FLEXingSubscriptionDetailViewController : UITableViewController
@property (nonatomic, copy) NSString *subscriptionID;
/// 当前展示用的订阅快照：只在 reloadFromStore（viewWillAppear / 变更通知）时读盘刷新，
/// 表格回调一律读快照，避免 numberOfRows / cellForRow 每次访问都触发 reloadFromDisk。
@property (nonatomic, strong, nullable) FLEXingNetworkSubscription *subscriptionSnapshot;
@end

/// 纵向排版的键值单元格：标题在上、内容在下并占满整行宽度，
/// 避免长 URL 在 Value1 右侧窄列里被挤压成难读的碎片。
@interface FLEXingSubscriptionStackedValueCell : UITableViewCell
@property (nonatomic, strong) UILabel *flexTitleLabel;
@property (nonatomic, strong) UILabel *flexDetailLabel;
@end

@implementation FLEXingSubscriptionStackedValueCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.backgroundColor = FLEXingDSColorSurface();

        _flexTitleLabel = [[UILabel alloc] init];
        _flexTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexTitleLabel.font = FLEXingDSFontBody();
        _flexTitleLabel.textColor = FLEXingDSColorTextPrimary();
        _flexTitleLabel.numberOfLines = 1;
        [self.contentView addSubview:_flexTitleLabel];

        _flexDetailLabel = [[UILabel alloc] init];
        _flexDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _flexDetailLabel.font = FLEXingDSFontSubheadline();
        _flexDetailLabel.textColor = FLEXingDSColorTextSecondary();
        _flexDetailLabel.numberOfLines = 0;
        _flexDetailLabel.lineBreakMode = NSLineBreakByCharWrapping;
        [_flexDetailLabel setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                           forAxis:UILayoutConstraintAxisVertical];
        [self.contentView addSubview:_flexDetailLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_flexTitleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [_flexTitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
            [_flexTitleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12.0],
            [_flexDetailLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
            [_flexDetailLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
            [_flexDetailLabel.topAnchor constraintEqualToAnchor:_flexTitleLabel.bottomAnchor constant:4.0],
            [_flexDetailLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-12.0],
        ]];
    }
    return self;
}

@end

@implementation FLEXingSubscriptionDetailViewController

- (instancetype)initWithSubscriptionID:(NSString *)subscriptionID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _subscriptionID = [subscriptionID copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"订阅详情";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 48;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reloadFromStore)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFromStore];
}

- (FLEXingNetworkSubscription *)subscription {
    return self.subscriptionSnapshot;
}

- (void)reloadFromStore {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    self.subscriptionSnapshot = [store subscriptionWithID:self.subscriptionID];
    if (!self.subscriptionSnapshot && self.navigationController.topViewController == self) {
        [self.navigationController popViewControllerAnimated:NO];
        return;
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self subscription].lastError.length > 0 ? 3 : 2;
}

- (NSUInteger)methodRuleCount {
    return [[FLEXingRuleStore sharedStore] subscriptionRuleCountForSubscriptionID:self.subscriptionID];
}

- (NSUInteger)enabledMethodRuleCount {
    return [[FLEXingRuleStore sharedStore] enabledSubscriptionRuleCountForSubscriptionID:self.subscriptionID];
}

- (NSUInteger)deletedRecordCountForSubscription:(FLEXingNetworkSubscription *)sub {
    return sub.deletedRuleKeys.count + sub.deletedMethodRuleKeys.count;
}

- (NSInteger)actionRowCountForSubscription:(FLEXingNetworkSubscription *)sub {
    return 4 + ([self methodRuleCount] > 0 ? 1 : 0) + ([self deletedRecordCountForSubscription:sub] > 0 ? 1 : 0);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 8;
    FLEXingNetworkSubscription *sub = [self subscription];
    NSInteger actionRows = [self actionRowCountForSubscription:sub];
    if (section == 1) return sub.lastError.length > 0 ? 1 : actionRows;
    return actionRows;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"订阅源";
    if (section == 1) return [self subscription].lastError.length > 0 ? @"错误信息" : @"操作";
    return @"操作";
}

- (UITableViewCell *)valueCellWithTitle:(NSString *)title detail:(NSString *)detail color:(nullable UIColor *)color {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = FLEXingDSColorSurface();
    cell.textLabel.text = title;
    cell.textLabel.font = FLEXingDSFontBody();
    cell.textLabel.textColor = FLEXingDSColorTextPrimary();
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.font = FLEXingDSFontSubheadline();
    cell.detailTextLabel.textColor = color ?: FLEXingDSColorTextSecondary();
    cell.detailTextLabel.numberOfLines = 0;
    return cell;
}

- (UITableViewCell *)stackedValueCellWithTitle:(NSString *)title detail:(NSString *)detail color:(nullable UIColor *)color {
    FLEXingSubscriptionStackedValueCell *cell =
        [[FLEXingSubscriptionStackedValueCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.flexTitleLabel.text = title;
    cell.flexDetailLabel.text = detail;
    cell.flexDetailLabel.textColor = color ?: FLEXingDSColorTextSecondary();
    return cell;
}

- (UITableViewCell *)actionCellWithTitle:(NSString *)title color:(UIColor *)color {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.backgroundColor = FLEXingDSColorSurface();
    cell.textLabel.text = title;
    cell.textLabel.textColor = color;
    cell.textLabel.font = FLEXingDSFontBody();
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    FLEXingNetworkSubscription *sub = [self subscription];
    if (!sub) return [UITableViewCell new];
    if (indexPath.section == 0) {
        switch (indexPath.row) {
            case 0: return [self valueCellWithTitle:@"名称" detail:sub.name ?: @"-" color:nil];
            case 1: return [self stackedValueCellWithTitle:@"地址" detail:sub.urlString ?: @"-" color:nil];
            case 2: {
                UIColor *color = [sub.lastStatus isEqualToString:@"ok"] ? FLEXingDSColorSuccess()
                    : ([sub.lastStatus isEqualToString:@"error"] ? FLEXingDSColorDanger() : FLEXingDSColorTextSecondary());
                return [self valueCellWithTitle:@"状态" detail:sub.statusDisplayText color:color];
            }
            case 3: {
                NSMutableString *detail = [NSMutableString stringWithFormat:
                    @"网络 %lu 条（启用 %lu）· 方法 %lu 条（启用 %lu）",
                    (unsigned long)sub.ruleCount, (unsigned long)sub.enabledRuleCount,
                    (unsigned long)[self methodRuleCount], (unsigned long)[self enabledMethodRuleCount]];
                NSUInteger deletedTotal = [self deletedRecordCountForSubscription:sub];
                if (deletedTotal > 0) {
                    [detail appendFormat:@" · 已删除 %lu", (unsigned long)deletedTotal];
                }
                return [self valueCellWithTitle:@"规则数量" detail:detail color:nil];
            }
            case 4: return [self valueCellWithTitle:@"上次尝试" detail:FLEXingSubscriptionFormatTime(sub.lastAttemptAt) color:nil];
            case 5: return [self valueCellWithTitle:@"上次成功" detail:FLEXingSubscriptionFormatTime(sub.lastUpdatedAt) color:nil];
            case 6: return [self valueCellWithTitle:@"下次更新" detail:FLEXingSubscriptionFormatTime(sub.nextUpdateAt) color:nil];
            default:
                return [self valueCellWithTitle:@"更新间隔"
                                          detail:[NSString stringWithFormat:@"%.0f 小时", sub.updateInterval / 3600.0]
                                           color:nil];
        }
    }
    BOOL hasError = sub.lastError.length > 0;
    NSInteger actionRow = -1;
    if (hasError) {
        if (indexPath.section == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.backgroundColor = FLEXingDSColorSurface();
            cell.textLabel.text = sub.lastError;
            cell.textLabel.numberOfLines = 0;
            cell.textLabel.font = FLEXingDSFontSubheadline();
            cell.textLabel.textColor = FLEXingDSColorDanger();
            return cell;
        }
        if (indexPath.section == 2) actionRow = indexPath.row;
    } else if (indexPath.section == 1) {
        actionRow = indexPath.row;
    }
    BOOL hasMethodRules = [self methodRuleCount] > 0;
    NSInteger editRow = hasMethodRules ? 3 : 2;
    NSInteger deleteRow = editRow + 1;
    NSInteger clearRow = deleteRow + 1;
    if (actionRow == 0) return [self actionCellWithTitle:@"立即更新" color:FLEXingDSColorAccent()];
    if (actionRow == 1) return [self actionCellWithTitle:@"查看规则" color:FLEXingDSColorAccent()];
    if (hasMethodRules && actionRow == 2) {
        return [self actionCellWithTitle:[NSString stringWithFormat:@"查看方法规则（%lu 条）",
                                          (unsigned long)[self methodRuleCount]]
                                   color:FLEXingDSColorAccent()];
    }
    if (actionRow == editRow) return [self actionCellWithTitle:@"编辑订阅" color:FLEXingDSColorAccent()];
    if (actionRow == deleteRow) return [self actionCellWithTitle:@"删除订阅" color:FLEXingDSColorDanger()];
    if (actionRow == clearRow) {
        return [self actionCellWithTitle:[NSString stringWithFormat:@"清除已删除记录（%lu 条）",
                                          (unsigned long)[self deletedRecordCountForSubscription:sub]]
                                   color:FLEXingDSColorAccent()];
    }
    return [UITableViewCell new];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FLEXingNetworkSubscription *sub = [self subscription];
    if (!sub) return;
    BOOL hasError = sub.lastError.length > 0;
    NSInteger row = -1;
    if (hasError) {
        if (indexPath.section == 1) return;
        if (indexPath.section == 2) row = indexPath.row;
    } else if (indexPath.section == 1) {
        row = indexPath.row;
    }
    if (row < 0) return;

    BOOL hasMethodRules = [self methodRuleCount] > 0;
    NSInteger editRow = hasMethodRules ? 3 : 2;
    NSInteger deleteRow = editRow + 1;
    NSInteger clearRow = deleteRow + 1;

    if (row == 0) {
        FLEXingManagerNetworkSubscriptionManager *manager = [FLEXingManagerNetworkSubscriptionManager sharedManager];
        if ([manager isUpdatingSubscriptionID:sub.subscriptionID]) {
            FLEXingShowNotice(@"正在更新", @"该订阅正在更新中，请稍候。");
            return;
        }
        FLEXingShowNotice(@"开始更新", [NSString stringWithFormat:@"正在下载「%@」…", sub.name ?: sub.urlString]);
        [manager refreshSubscriptionWithID:sub.subscriptionID completion:^(BOOL success, NSString *message) {
            FLEXingShowNotice(success ? @"更新成功" : @"更新失败", message ?: @"");
        }];
    } else if (row == 1) {
        FLEXingNetworkRuleListViewController *list =
            [[FLEXingNetworkRuleListViewController alloc] initWithSubscriptionFilterID:sub.subscriptionID];
        [self.navigationController pushViewController:list animated:YES];
    } else if (hasMethodRules && row == 2) {
        FLEXingSubscriptionMethodRulesViewController *list =
            [[FLEXingSubscriptionMethodRulesViewController alloc] initWithSubscriptionID:sub.subscriptionID];
        [self.navigationController pushViewController:list animated:YES];
    } else if (row == editRow) {
        [self presentEditAlertForSubscription:sub];
    } else if (row == deleteRow) {
        __weak typeof(self) weakSelf = self;
        FLEXingShowConfirm(@"删除订阅", @"该订阅源及其网络规则、方法规则会被删除，本地规则不受影响。", @"删除", @"取消", YES, ^{
            FLEXingSubscriptionDetailViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSError *error = nil;
            if (![[FLEXingNetworkRuleStore sharedStore] deleteSubscriptionWithID:strongSelf.subscriptionID error:&error]) {
                FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
                return;
            }
            // 同时移除该订阅导入的方法规则（不记删除留痕）。
            [[FLEXingRuleStore sharedStore] deleteSubscriptionRulesWithID:strongSelf.subscriptionID error:nil];
            [strongSelf.navigationController popViewControllerAnimated:YES];
        });
    } else if (row == clearRow) {
        __weak typeof(self) weakSelf = self;
        NSUInteger count = [self deletedRecordCountForSubscription:sub];
        FLEXingShowConfirm(@"清除已删除记录",
                           [NSString stringWithFormat:@"将允许后续订阅更新重新加入这 %lu 条已删除规则。", (unsigned long)count],
                           @"清除", @"取消", NO, ^{
            FLEXingSubscriptionDetailViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSError *error = nil;
            if (![[FLEXingNetworkRuleStore sharedStore] restoreDeletedRulesForSubscriptionID:strongSelf.subscriptionID error:&error]) {
                FLEXingShowNotice(@"清除失败", error.localizedDescription ?: @"无法写入网络规则文件");
                return;
            }
            [strongSelf reloadFromStore];
            FLEXingShowNotice(@"已清除删除记录", @"下次更新订阅时会重新加入这些规则。");
        });
    }
}

- (void)presentEditAlertForSubscription:(FLEXingNetworkSubscription *)sub {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"编辑订阅"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"名称";
        tf.text = sub.name;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"订阅 URL（http/https）";
        tf.text = sub.urlString;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"更新间隔（小时，默认 24）";
        tf.text = [NSString stringWithFormat:@"%.0f", sub.updateInterval / 3600.0];
        tf.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        FLEXingSubscriptionDetailViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSString *name = alert.textFields[0].text ?: @"";
        NSString *url = [alert.textFields[1].text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *hoursText = alert.textFields[2].text ?: @"";
        NSURL *parsed = [NSURL URLWithString:url];
        NSString *scheme = parsed.scheme.lowercaseString;
        if (!parsed || (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"])) {
            FLEXingShowNotice(@"地址无效", @"订阅地址必须以 http:// 或 https:// 开头。");
            return;
        }
        double hours = hoursText.doubleValue;
        if (hours <= 0) hours = 24;
        FLEXingNetworkSubscription *updated = [sub copy];
        updated.name = name.length > 0 ? name : url;
        updated.urlString = url;
        updated.updateInterval = hours * 3600.0;
        for (FLEXingNetworkRule *r in updated.rules) {
            r.subscriptionName = updated.name;
        }
        NSError *error = nil;
        if (![[FLEXingNetworkRuleStore sharedStore] saveSubscription:updated error:&error]) {
            FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
            return;
        }
        // 方法规则上的订阅名同步改名（显示用，不影响归属 subscriptionID）。
        NSArray<FLEXingRule *> *methodRules =
            [[FLEXingRuleStore sharedStore] subscriptionRulesForSubscriptionID:sub.subscriptionID];
        if (methodRules.count > 0) {
            NSMutableArray<FLEXingRule *> *renamed = [NSMutableArray arrayWithCapacity:methodRules.count];
            for (FLEXingRule *rule in methodRules) {
                FLEXingRule *copy = [rule copy];
                copy.subscriptionName = updated.name;
                [renamed addObject:copy];
            }
            [[FLEXingRuleStore sharedStore] saveLocalRulesMerged:renamed error:nil];
        }
        [strongSelf reloadFromStore];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - 订阅列表

@interface FLEXingSubscriptionViewController ()
@property (nonatomic, copy) NSArray<FLEXingNetworkSubscription *> *subscriptions;
@end

@implementation FLEXingSubscriptionViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"订阅管理";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 84;

    UIBarButtonItem *addItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(presentAddAlert)];
    UIBarButtonItem *refreshItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refreshAllTapped)];
    self.navigationItem.rightBarButtonItems = @[addItem, refreshItem];

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reloadFromStore)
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

- (void)reloadFromStore {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    self.subscriptions = [store subscriptions];
    [self.tableView reloadData];
}

- (void)pullToRefresh {
    [self.refreshControl endRefreshing];
    [self refreshAllTapped];
}

- (void)refreshAllTapped {
    NSUInteger enabledCount = 0;
    for (FLEXingNetworkSubscription *sub in self.subscriptions) if (sub.enabled) enabledCount++;
    if (enabledCount == 0) {
        FLEXingShowNotice(@"没有已启用的订阅", @"请先添加订阅源，或打开某个订阅的开关。");
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[FLEXingManagerNetworkSubscriptionManager sharedManager]
        refreshAllEnabledWithCompletion:^(NSUInteger successCount, NSUInteger failureCount) {
            FLEXingSubscriptionViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf reloadFromStore];
            FLEXingShowNotice(@"批量更新完成",
                [NSString stringWithFormat:@"成功 %lu 个，失败 %lu 个。失败订阅保留旧规则，可在详情中查看错误信息。",
                 (unsigned long)successCount, (unsigned long)failureCount]);
        }];
}

- (void)presentAddAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加订阅源"
                                                                   message:@"自动识别订阅内容：网络规则（Loon / Surge / Shadowrocket / Quantumult X / Clash YAML / AdGuard / hosts / Dnsmasq / SmartDNS / mosDNS / geosite / sing-box JSON 等）导入网络规则库；方法规则（FLEXing 规则 JSON / Flex3 patches.plist）导入方法规则库并标记为「订阅」；内容同时包含两者时分别导入。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"名称（可选）";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"订阅 URL（http/https）";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"更新间隔（小时，默认 24）";
        tf.text = @"24";
        tf.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = [alert.textFields[0].text stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *url = [alert.textFields[1].text stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *hoursText = alert.textFields[2].text ?: @"";
        NSURL *parsed = [NSURL URLWithString:url];
        NSString *scheme = parsed.scheme.lowercaseString;
        if (!parsed || (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"])) {
            FLEXingShowNotice(@"地址无效", @"订阅地址必须以 http:// 或 https:// 开头。");
            return;
        }
        double hours = hoursText.doubleValue;
        if (hours <= 0) hours = 24;
        FLEXingNetworkSubscription *sub =
            [FLEXingNetworkSubscription subscriptionWithName:name.length > 0 ? name : url
                                                   urlString:url
                                              updateInterval:hours * 3600.0];
        NSError *error = nil;
        if (![[FLEXingNetworkRuleStore sharedStore] saveSubscription:sub error:&error]) {
            FLEXingShowNotice(@"添加失败", error.localizedDescription ?: @"无法写入网络规则文件");
            return;
        }
        [self reloadFromStore];
        // 添加后立即联网下载一次
        [[FLEXingManagerNetworkSubscriptionManager sharedManager]
            refreshSubscriptionWithID:sub.subscriptionID
                           completion:^(BOOL success, NSString *message) {
            FLEXingShowNotice(success ? @"订阅已更新" : @"订阅首次更新失败", message ?: @"");
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.subscriptions.count, 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.subscriptions.count > 0
        ? [NSString stringWithFormat:@"订阅源（%lu）", (unsigned long)self.subscriptions.count]
        : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return kFLEXingSubscriptionListFooterText;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return FLEXingSubscriptionFooterHeight(kFLEXingSubscriptionListFooterText, tableView);
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    FLEXingSubscriptionFooterView *footer =
        (FLEXingSubscriptionFooterView *)[tableView dequeueReusableHeaderFooterViewWithIdentifier:@"SubListFooter"];
    if (!footer) {
        footer = [[FLEXingSubscriptionFooterView alloc] initWithReuseIdentifier:@"SubListFooter"];
    }
    footer.flexFootnoteLabel.text = kFLEXingSubscriptionListFooterText;
    return footer;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.subscriptions.count == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = @"还没有订阅源";
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        cell.detailTextLabel.text = @"点右上角 + 添加，规则会自动联网下载并独立管理";
        cell.detailTextLabel.numberOfLines = 0;
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"SubCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"SubCell"];
    }
    FLEXingNetworkSubscription *sub = self.subscriptions[(NSUInteger)indexPath.row];
    cell.textLabel.text = sub.name ?: sub.urlString;
    cell.textLabel.font = FLEXingDSFontRowTitle();
    cell.textLabel.textColor = FLEXingDSColorTextPrimary();
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.lineBreakMode = NSLineBreakByCharWrapping;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();

    NSUInteger methodCount = [[FLEXingRuleStore sharedStore] subscriptionRuleCountForSubscriptionID:sub.subscriptionID];
    NSUInteger methodEnabled = [[FLEXingRuleStore sharedStore] enabledSubscriptionRuleCountForSubscriptionID:sub.subscriptionID];
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@\n网络 %lu 条（启用 %lu）· 方法 %lu 条（启用 %lu）· %@",
                               sub.urlString ?: @"",
                               (unsigned long)sub.ruleCount, (unsigned long)sub.enabledRuleCount,
                               (unsigned long)methodCount, (unsigned long)methodEnabled,
                               sub.statusDisplayText];
    if (sub.lastUpdatedAt > 0) {
        [detail appendFormat:@" · 上次 %@", FLEXingSubscriptionFormatTime(sub.lastUpdatedAt)];
    }
    if (sub.nextUpdateAt > 0) {
        [detail appendFormat:@" · 下次 %@", FLEXingSubscriptionFormatTime(sub.nextUpdateAt)];
    }
    if (sub.lastError.length > 0) {
        [detail appendFormat:@"\n错误：%@", sub.lastError];
    }
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = sub.lastError.length > 0
        ? FLEXingDSColorDanger()
        : ([sub.lastStatus isEqualToString:@"ok"] ? FLEXingDSColorSuccess() : FLEXingDSColorTextSecondary());

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = sub.enabled;
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(subscriptionSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)subscriptionSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.subscriptions.count) return;
    FLEXingNetworkSubscription *sub = self.subscriptions[(NSUInteger)sender.tag];
    NSError *error = nil;
    if (![[FLEXingNetworkRuleStore sharedStore] setSubscriptionEnabled:sender.isOn
                                                        subscriptionID:sub.subscriptionID
                                                                 error:&error]) {
        sender.on = !sender.isOn;
        FLEXingShowNotice(@"保存失败", error.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    // 订阅开关同时同步其方法规则：关闭订阅 → 停用其方法规则；打开订阅 → 恢复启用。
    FLEXingRuleStore *ruleStore = [FLEXingRuleStore sharedStore];
    if ([ruleStore applyEnabled:sender.isOn toSubscriptionRulesWithID:sub.subscriptionID] > 0) {
        [ruleStore schedulePersistAfter:0];
    }
    [self reloadFromStore];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.subscriptions.count) return;
    FLEXingNetworkSubscription *sub = self.subscriptions[(NSUInteger)indexPath.row];
    FLEXingSubscriptionDetailViewController *detail =
        [[FLEXingSubscriptionDetailViewController alloc] initWithSubscriptionID:sub.subscriptionID];
    [self.navigationController pushViewController:detail animated:YES];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.subscriptions.count) return nil;
    FLEXingNetworkSubscription *sub = self.subscriptions[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *delete = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:@"删除"
                          handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        NSError *error = nil;
        BOOL ok = [[FLEXingNetworkRuleStore sharedStore] deleteSubscriptionWithID:sub.subscriptionID error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
            completionHandler(NO);
            return;
        }
        // 同时移除该订阅导入的方法规则（不记删除留痕）。
        [[FLEXingRuleStore sharedStore] deleteSubscriptionRulesWithID:sub.subscriptionID error:nil];
        [weakSelf reloadFromStore];
        completionHandler(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[delete]];
}

@end
