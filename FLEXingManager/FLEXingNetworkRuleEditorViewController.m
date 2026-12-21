//
//  FLEXingNetworkRuleEditorViewController.m
//  FLEXingManager
//

#import "FLEXingNetworkRuleEditorViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNoticePanel.h"

@interface FLEXingNetworkRuleEditorViewController ()
@property (nonatomic, strong) FLEXingNetworkRule *rule;
@property (nonatomic, assign) BOOL isNew;
@property (nonatomic, assign) BOOL readOnly;
@property (nonatomic, strong) UITextField *patternField;
@property (nonatomic, strong) UITextField *hostsIPField;
@property (nonatomic, strong) UITextField *priorityField;
@property (nonatomic, strong) UITextField *appScopeField;
@property (nonatomic, strong) UITextField *noteField;
@property (nonatomic, strong) UISegmentedControl *actionControl;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@end

@implementation FLEXingNetworkRuleEditorViewController

- (instancetype)initWithRule:(FLEXingNetworkRule *)rule {
    return [self initWithRule:rule readOnly:NO];
}

- (instancetype)initWithDefaultAppScope:(NSString *)appScope {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _readOnly = NO;
        _isNew = YES;
        _rule = [FLEXingNetworkRule ruleWithType:FLEXingNetworkRuleTypeDomain
                                         action:FLEXingNetworkRuleActionBlock
                                        pattern:@""];
        _rule.appScope = appScope ?: @"";
    }
    return self;
}

- (instancetype)initWithRule:(FLEXingNetworkRule *)rule readOnly:(BOOL)readOnly {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _readOnly = readOnly;
        _isNew = (rule == nil);
        if (rule) {
            _rule = [rule copy];
        } else {
            _rule = [FLEXingNetworkRule ruleWithType:FLEXingNetworkRuleTypeDomain
                                             action:FLEXingNetworkRuleActionBlock
                                            pattern:@""];
        }
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.readOnly ? @"规则详情" : (self.isNew ? @"新建网络规则" : @"编辑网络规则");
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.view.backgroundColor = FLEXingDSColorBackground();

    self.patternField = [self makeField:self.rule.pattern placeholder:@"example.com / 关键词 / 正则" keyboard:UIKeyboardTypeURL];
    [self updatePatternPlaceholder];
    self.hostsIPField = [self makeField:self.rule.hostsIP ?: @"" placeholder:@"仅 Hosts 类型使用，例如 0.0.0.0" keyboard:UIKeyboardTypeNumbersAndPunctuation];
    self.priorityField = [self makeField:[NSString stringWithFormat:@"%ld", (long)self.rule.priority] placeholder:@"默认 100，越大越优先" keyboard:UIKeyboardTypeNumberPad];
    self.appScopeField = [self makeField:self.rule.appScope ?: @"" placeholder:@"留空或 * 表示全部 App；或填 Bundle ID" keyboard:UIKeyboardTypeURL];
    self.noteField = [self makeField:self.rule.note ?: @"" placeholder:@"可选备注" keyboard:UIKeyboardTypeDefault];

    // 动作 / 启用控件只创建一次并作为编辑态的唯一来源：cell 会因切换类型等 reloadSections 而重建，
    // 如果每次 cellForRow 都重新创建并按 self.rule 旧值初始化，用户已改的动作 / 启停会被静默重置。
    self.actionControl = [[UISegmentedControl alloc] initWithItems:@[@"拦截", @"允许"]];
    self.actionControl.selectedSegmentIndex = self.rule.action == FLEXingNetworkRuleActionAllow ? 1 : 0;
    self.actionControl.enabled = !self.readOnly;
    [self.actionControl sizeToFit];
    self.enabledSwitch = [[UISwitch alloc] init];
    self.enabledSwitch.on = self.rule.enabled;
    self.enabledSwitch.enabled = !self.readOnly;

    for (UITextField *field in @[self.patternField, self.hostsIPField, self.priorityField, self.appScopeField, self.noteField]) {
        field.enabled = !self.readOnly;
    }

    if (!self.readOnly) {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemSave target:self action:@selector(saveTapped)];
    } else {
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(doneTapped)];
    }
}

- (void)updatePatternPlaceholder {
    if (!self.patternField) return;
    NSString *placeholder = @"example.com";
    switch (self.rule.type) {
        case FLEXingNetworkRuleTypeDomain:
            placeholder = @"example.com（仅匹配该域名）";
            break;
        case FLEXingNetworkRuleTypeDomainSuffix:
            placeholder = @"example.com（同时匹配 example.com 与全部子域名）";
            break;
        case FLEXingNetworkRuleTypeKeyword:
            placeholder = @"域名或 URL 关键词，例如 ad";
            break;
        case FLEXingNetworkRuleTypeIPCIDR:
            placeholder = @"1.2.3.4 或 10.0.0.0/8";
            break;
        case FLEXingNetworkRuleTypeURLRegex:
            placeholder = @"^https?://ad\\.example\\.com/";
            break;
        case FLEXingNetworkRuleTypeHosts:
            placeholder = @"example.com（Hosts 主机名）";
            break;
    }
    self.patternField.placeholder = placeholder;
}

- (UITextField *)makeField:(NSString *)text placeholder:(NSString *)placeholder keyboard:(UIKeyboardType)keyboard {
    UITextField *field = [[UITextField alloc] init];
    field.text = text ?: @"";
    field.placeholder = placeholder;
    field.keyboardType = keyboard;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.font = FLEXingDSFontBody();
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    return field;
}

- (void)doneTapped {
    [self.navigationController popViewControllerAnimated:YES];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    // 新建规则没有删除入口；已有规则（含只读的订阅规则）都提供删除。
    return self.isNew ? 2 : 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 8; // 类型/动作/内容/hostsIP/优先级/作用域/备注/启用
    if (section == 1) return 1; // 来源信息
    return 1; // 删除
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"规则";
    if (section == 1) return @"来源";
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"域名 / 后缀 / Hosts 与关键词由 DNS 层和 URL 加载层共同覆盖；URL 正则仅由 URL 加载层与 WebView 处理；IP/CIDR 在直连 IP 或测试台提供解析 IP 时生效。同优先级下允许规则优先于拦截规则。\n「域名后缀」填 example.com 会同时匹配 example.com 与任意子域名（如 123456.example.com）；若填 123456.example.com，则只匹配它自身及它的子域名。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = FLEXingDSColorSurface();

    if (indexPath.section == 0) {
        switch (indexPath.row) {
            case 0: {
                cell.textLabel.text = @"类型";
                cell.detailTextLabel.text = FLEXingNetworkRuleTypeDisplayName(self.rule.type);
                cell.detailTextLabel.textColor = FLEXingDSColorAccent();
                cell.selectionStyle = self.readOnly ? UITableViewCellSelectionStyleNone
                                                    : UITableViewCellSelectionStyleDefault;
                cell.accessoryType = self.readOnly ? UITableViewCellAccessoryNone
                                                   : UITableViewCellAccessoryDisclosureIndicator;
                return cell;
            }
            case 1: {
                cell.textLabel.text = @"动作";
                cell.accessoryView = self.actionControl;
                return cell;
            }
            case 2:
                cell.textLabel.text = @"内容";
                return [self attachField:self.patternField toCell:cell];
            case 3:
                cell.textLabel.text = @"Hosts IP";
                return [self attachField:self.hostsIPField toCell:cell];
            case 4:
                cell.textLabel.text = @"优先级";
                return [self attachField:self.priorityField toCell:cell];
            case 5:
                cell.textLabel.text = @"App 作用域";
                return [self attachField:self.appScopeField toCell:cell];
            case 6:
                cell.textLabel.text = @"备注";
                return [self attachField:self.noteField toCell:cell];
            default: {
                cell.textLabel.text = @"启用";
                cell.accessoryView = self.enabledSwitch;
                return cell;
            }
        }
    }
    if (indexPath.section == 1) {
        cell.textLabel.text = self.rule.source.length > 0 && ![self.rule.source isEqualToString:@"local"]
            ? [NSString stringWithFormat:@"订阅：%@", self.rule.subscriptionName ?: self.rule.subscriptionID ?: @"订阅规则"]
            : @"本地规则";
        cell.textLabel.font = FLEXingDSFontSubheadline();
        cell.textLabel.textColor = FLEXingDSColorTextSecondary();
        return cell;
    }
    cell.textLabel.text = @"删除这条规则";
    cell.textLabel.textColor = FLEXingDSColorDanger();
    cell.textLabel.textAlignment = NSTextAlignmentCenter;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (UITableViewCell *)attachField:(UITextField *)field toCell:(UITableViewCell *)cell {
    UILabel *label = [[UILabel alloc] init];
    label.text = cell.textLabel.text;
    label.font = FLEXingDSFontBody();
    label.textColor = FLEXingDSColorTextPrimary();
    [label sizeToFit];
    cell.textLabel.text = nil;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:label];
    [cell.contentView addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [label.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [label.widthAnchor constraintGreaterThanOrEqualToConstant:76],
        [field.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:10],
        [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [field.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [field.heightAnchor constraintEqualToConstant:36],
    ]];
    return cell;
}

- (NSIndexPath *)lastRowInSection:(NSInteger)section {
    return [NSIndexPath indexPathForRow:[self tableView:self.tableView numberOfRowsInSection:section] - 1
                              inSection:section];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) {
        [self deleteTapped];
        return;
    }
    if (self.readOnly) return;
    if (indexPath.section == 0 && indexPath.row == 0) {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择规则类型"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSInteger t = FLEXingNetworkRuleTypeDomain; t <= FLEXingNetworkRuleTypeHosts; t++) {
            NSString *title = FLEXingNetworkRuleTypeDisplayName((FLEXingNetworkRuleType)t);
            [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                self.rule.type = (FLEXingNetworkRuleType)t;
                [self updatePatternPlaceholder];
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                              withRowAnimation:UITableViewRowAnimationNone];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        sheet.popoverPresentationController.sourceView = cell ?: self.view;
        sheet.popoverPresentationController.sourceRect = cell ? cell.bounds
            : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
}

#pragma mark - 保存 / 删除

- (void)saveTapped {
    [self.view endEditing:YES];
    self.rule.pattern = self.patternField.text ?: @"";
    self.rule.action = self.actionControl.selectedSegmentIndex == 1
        ? FLEXingNetworkRuleActionAllow : FLEXingNetworkRuleActionBlock;
    NSString *hostsIP = [self.hostsIPField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.rule.hostsIP = hostsIP.length > 0 ? hostsIP.lowercaseString : nil;
    NSString *priority = [self.priorityField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (priority.length > 0) {
        for (NSUInteger i = 0; i < priority.length; i++) {
            unichar c = [priority characterAtIndex:i];
            if ((c < '0' || c > '9') && !(i == 0 && c == '-')) {
                FLEXingShowNotice(@"优先级无效", @"优先级必须是整数。");
                return;
            }
        }
        self.rule.priority = priority.integerValue;
    } else {
        self.rule.priority = 100;
    }
    NSString *scope = [self.appScopeField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([scope isEqualToString:@"*"]) scope = @"";
    self.rule.appScope = scope;
    NSString *note = [self.noteField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.rule.note = note.length > 0 ? note : nil;
    self.rule.enabled = self.enabledSwitch.on;
    self.rule.source = @"local";

    NSString *error = [self.rule validationError];
    if (error) {
        FLEXingShowNotice(@"规则无效", error);
        return;
    }
    NSError *saveError = nil;
    if (![[FLEXingNetworkRuleStore sharedStore] saveLocalRule:self.rule error:&saveError]) {
        FLEXingShowNotice(@"保存失败", saveError.localizedDescription ?: @"无法写入网络规则文件");
        return;
    }
    if (self.onSaved) self.onSaved();
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)deleteTapped {
    BOOL isLocal = self.rule.subscriptionID.length == 0 || [self.rule.source isEqualToString:@"local"];
    NSString *message = isLocal
        ? @"这条本地规则会被永久删除。"
        : @"这条订阅规则会从订阅中移除，后续订阅更新不会恢复（可在订阅详情里清除删除记录）。";
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"删除网络规则", message, @"删除", @"取消", YES, ^{
        FLEXingNetworkRuleEditorViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSError *error = nil;
        FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
        BOOL ok = isLocal
            ? [store deleteLocalRuleWithUUID:strongSelf.rule.ruleUUID error:&error]
            : [store deleteSubscriptionRuleWithUUID:strongSelf.rule.ruleUUID
                                     subscriptionID:strongSelf.rule.subscriptionID
                                              error:&error];
        if (!ok) {
            FLEXingShowNotice(@"删除失败", error.localizedDescription ?: @"无法写入网络规则文件");
            return;
        }
        if (strongSelf.onDeleted) strongSelf.onDeleted();
        [strongSelf.navigationController popViewControllerAnimated:YES];
    });
}

@end
