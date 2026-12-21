//
//  FLEXingNetworkMatchTestViewController.m
//  FLEXingManager
//

#import "FLEXingNetworkMatchTestViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"

@interface FLEXingNetworkMatchTestViewController ()
@property (nonatomic, strong) UITextField *targetField;
@property (nonatomic, strong) UITextField *ipField;
@property (nonatomic, strong) UITextField *bundleField;
@property (nonatomic, copy) NSAttributedString *resultText;
@end

@implementation FLEXingNetworkMatchTestViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"网络规则匹配测试";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;

    self.targetField = [self makeField:@"https://ad.example.com/a.js 或 example.com" keyboard:UIKeyboardTypeURL];
    self.ipField = [self makeField:@"可选：解析 IP（测试 IP/CIDR 规则）" keyboard:UIKeyboardTypeNumbersAndPunctuation];
    self.bundleField = [self makeField:@"可选：目标 App Bundle ID（测试 App 作用域）" keyboard:UIKeyboardTypeURL];
}

- (UITextField *)makeField:(NSString *)placeholder keyboard:(UIKeyboardType)keyboard {
    UITextField *field = [[UITextField alloc] init];
    field.placeholder = placeholder;
    field.keyboardType = keyboard;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.font = FLEXingDSFontBody();
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    return field;
}

- (UITableViewCell *)cellWithField:(UITextField *)field {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = FLEXingDSColorSurface();
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [field.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [field.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:6],
        [field.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-6],
        [field.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];
    return cell;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.resultText ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 4 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"输入" : @"匹配结果";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"测试会按「优先级高者优先 → 同优先级允许先于拦截 → 类型精确度」计算结果。留空 App 作用域时只匹配「全部 App」规则。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        if (indexPath.row == 0) return [self cellWithField:self.targetField];
        if (indexPath.row == 1) return [self cellWithField:self.ipField];
        if (indexPath.row == 2) return [self cellWithField:self.bundleField];
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = @"开始匹配";
        cell.textLabel.textColor = FLEXingDSColorAccent();
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        cell.textLabel.font = FLEXingDSFontAction();
        cell.backgroundColor = FLEXingDSColorSurface();
        return cell;
    }
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.backgroundColor = FLEXingDSColorSurface();
    UILabel *label = [[UILabel alloc] init];
    label.numberOfLines = 0;
    label.font = FLEXingDSFontSubheadline();
    label.textColor = FLEXingDSColorTextPrimary();
    label.attributedText = self.resultText;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
        [label.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
        [label.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:12],
        [label.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-12],
    ]];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 3) [self runMatch];
}

- (void)runMatch {
    [self.view endEditing:YES];
    NSString *target = [self.targetField.text stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (target.length == 0) {
        self.resultText = [[NSAttributedString alloc] initWithString:@"请输入域名或 URL。"
                                                           attributes:@{NSForegroundColorAttributeName: FLEXingDSColorWarning()}];
        [self.tableView reloadData];
        return;
    }
    NSString *ip = [self.ipField.text stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *bundle = [self.bundleField.text stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSArray<FLEXingNetworkRule *> *rules = [store effectiveRulesForBundle:bundle.length > 0 ? bundle : nil];
    FLEXingNetworkMatcher *matcher = [[FLEXingNetworkMatcher alloc] initWithRules:rules];

    NSString *lower = target.lowercaseString;
    NSString *urlString = ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"]) ? target : nil;
    FLEXingNetworkMatchResult *result =
        [matcher matchHost:target
                 URLString:urlString
                resolvedIP:ip.length > 0 ? ip : nil
          includeURLRules:YES
                  bundleID:bundle.length > 0 ? bundle : nil];

    NSMutableAttributedString *text = [NSMutableAttributedString new];
    UIFont *bold = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    UIFont *normal = FLEXingDSFontSubheadline();
    if (result.matched) {
        FLEXingNetworkRule *rule = result.rule;
        NSString *verdict = result.action == FLEXingNetworkRuleActionBlock ? @"⛔ 命中拦截规则" : @"✅ 命中允许规则（放行）";
        UIColor *color = result.action == FLEXingNetworkRuleActionBlock ? FLEXingDSColorDanger() : FLEXingDSColorSuccess();
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:verdict
                                                                      attributes:@{NSFontAttributeName: bold, NSForegroundColorAttributeName: color}]];
        NSString *detail = [NSString stringWithFormat:@"\n\n规则：%@\n类型：%@ · 动作：%@ · 优先级：%ld\n范围：%@\n来源：%@",
                            rule.pattern ?: @"",
                            FLEXingNetworkRuleTypeDisplayName(rule.type),
                            FLEXingNetworkRuleActionDisplayName(rule.action),
                            (long)rule.priority,
                            rule.appScope.length > 0 ? rule.appScope : @"全部 App",
                            [rule.source isEqualToString:@"subscription"]
                                ? [NSString stringWithFormat:@"订阅「%@」", rule.subscriptionName ?: rule.subscriptionID ?: @"未知"]
                                : @"本地规则"];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:detail
                                                                      attributes:@{NSFontAttributeName: normal, NSForegroundColorAttributeName: FLEXingDSColorTextPrimary()}]];
        NSString *layers = nil;
        switch (rule.type) {
            case FLEXingNetworkRuleTypeURLRegex:
                layers = @"\n\n生效层：URL 加载层（NSURLProtocol）与 WebView 内容规则；DNS 层不处理正则。";
                break;
            case FLEXingNetworkRuleTypeIPCIDR:
                layers = @"\n\n生效层：URL 加载层 / WebView（直连 IP 时）；域名需提供解析 IP 或在测试中验证，DNS 层不做反查。";
                break;
            default:
                layers = result.action == FLEXingNetworkRuleActionBlock
                    ? @"\n\n生效层：DNS 层（getaddrinfo）+ URL 加载层（NSURLProtocol）+ WebView（WKContentRuleList）。"
                    : @"\n\n允许规则在匹配时优先于同优先级拦截规则；高优先级拦截仍可覆盖。";
                break;
        }
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:layers
                                                                      attributes:@{NSFontAttributeName: normal, NSForegroundColorAttributeName: FLEXingDSColorTextSecondary()}]];
    } else {
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"未命中任何启用规则（放行）"
                                                                      attributes:@{NSFontAttributeName: bold, NSForegroundColorAttributeName: FLEXingDSColorSuccess()}]];
        NSString *detail = [NSString stringWithFormat:@"\n\n当前生效规则 %lu 条（本地 + 已启用订阅）。\n提示：输入完整 URL 才能测试 URL 正则规则。",
                            (unsigned long)rules.count];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:detail
                                                                      attributes:@{NSFontAttributeName: normal, NSForegroundColorAttributeName: FLEXingDSColorTextSecondary()}]];
    }
    self.resultText = text;
    [self.tableView reloadData];
}

@end
