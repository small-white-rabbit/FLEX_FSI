#import "FLEXingStartupExplorerController.h"
#import "../../Shared/Startup/FLEXingStartupStore.h"
#import "../../Shared/Startup/FLEXingStartupProtocol.h"
#import "../../Shared/Startup/FLEXingStartupReportBuilder.h"
#import <CoreFoundation/CoreFoundation.h>

@interface FLEXingStartupExplorerController ()
- (void)refreshEvents;
@property (nonatomic, strong) UITextField *bundleField;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UISwitch *deepSwitch;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UITextView *summaryView;
@property (nonatomic, strong) UITextView *eventsView;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *stopButton;
@property (nonatomic, copy) NSString *observedBundleID;
@end

static void FLEXingStartupManagerEventCallback(CFNotificationCenterRef center,
                                                void *observer,
                                                CFStringRef name,
                                                const void *object,
                                                CFDictionaryRef userInfo) {
    FLEXingStartupExplorerController *controller = (__bridge FLEXingStartupExplorerController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [controller refreshEvents]; });
}

@implementation FLEXingStartupExplorerController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"启动广告探索";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [self buildInterface];
    // 默认目标 = 测试台当前选中的 App；没有带入时才回退到上次手工填写的值。
    self.bundleField.text = self.initialBundleID.length
        ? self.initialBundleID
        : ([[NSUserDefaults standardUserDefaults] stringForKey:@"FLEXingStartupLastBundleID"] ?: @"");
    self.observedBundleID = self.bundleField.text;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    FLEXingStartupManagerEventCallback,
                                    (__bridge CFStringRef)FLEXingStartupEventNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)FLEXingStartupEventNotification,
                                       NULL);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshEvents];
}

- (UILabel *)makeLabel:(NSString *)text font:(UIFont *)font color:(UIColor *)color {
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (UIButton *)makeButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    button.layer.cornerRadius = 10.0;
    button.contentEdgeInsets = UIEdgeInsetsMake(11, 14, 11, 14);
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)buildInterface {
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    [scroll addSubview:stack];

    UILabel *intro = [self makeLabel:@"FSI · Startup Intelligence\n在目标 App 启动前预置观察任务。探针会在 FLEX UI 和规则加载之前启动，并把诊断事件写入目标 App 容器。" font:[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline] color:UIColor.secondaryLabelColor];
    [stack addArrangedSubview:intro];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14;
    UIStackView *form = [[UIStackView alloc] initWithFrame:CGRectZero];
    form.translatesAutoresizingMaskIntoConstraints = NO;
    form.axis = UILayoutConstraintAxisVertical;
    form.spacing = 10;
    [card addSubview:form];
    [NSLayoutConstraint activateConstraints:@[
        [form.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
        [form.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
        [form.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [form.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14]
    ]];

    [form addArrangedSubview:[self makeLabel:@"目标 App Bundle ID" font:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline] color:UIColor.labelColor]];
    self.bundleField = [UITextField new];
    self.bundleField.translatesAutoresizingMaskIntoConstraints = NO;
    self.bundleField.borderStyle = UITextBorderStyleRoundedRect;
    self.bundleField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.bundleField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.bundleField.keyboardType = UIKeyboardTypeURL;
    self.bundleField.placeholder = @"例如 com.example.application";
    [form addArrangedSubview:self.bundleField];

    [form addArrangedSubview:[self makeLabel:@"管理模式" font:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline] color:UIColor.labelColor]];
    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"手动一次", @"自动每次"]];
    self.modeControl.selectedSegmentIndex = 0;
    [form addArrangedSubview:self.modeControl];

    UIStackView *deepRow = [[UIStackView alloc] initWithFrame:CGRectZero];
    deepRow.axis = UILayoutConstraintAxisHorizontal;
    deepRow.alignment = UIStackViewAlignmentCenter;
    UILabel *deepTitle = [self makeLabel:@"深度诊断" font:[UIFont preferredFontForTextStyle:UIFontTextStyleBody] color:UIColor.labelColor];
    self.deepSwitch = [UISwitch new];
    self.deepSwitch.on = YES;
    [deepRow addArrangedSubview:deepTitle];
    UIView *spacer = [UIView new];
    [deepRow addArrangedSubview:spacer];
    [deepRow addArrangedSubview:self.deepSwitch];
    [form addArrangedSubview:deepRow];

    UIStackView *buttons = [[UIStackView alloc] initWithFrame:CGRectZero];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.distribution = UIStackViewDistributionFillEqually;
    buttons.spacing = 8;
    self.startButton = [self makeButton:@"开始 / 启用" action:@selector(startCapture)];
    self.stopButton = [self makeButton:@"停止探索" action:@selector(stopCapture)];
    [buttons addArrangedSubview:self.startButton];
    [buttons addArrangedSubview:self.stopButton];
    [form addArrangedSubview:buttons];
    UIButton *clearButton = [self makeButton:@"清空本 App 探索记录" action:@selector(clearEvents)];
    [form addArrangedSubview:clearButton];

    self.statusLabel = [self makeLabel:@"状态：等待配置" font:[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote] color:UIColor.secondaryLabelColor];
    [stack addArrangedSubview:card];
    [stack addArrangedSubview:self.statusLabel];
    [stack addArrangedSubview:[self makeLabel:@"智能分析摘要" font:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline] color:UIColor.labelColor]];
    self.summaryView = [UITextView new];
    self.summaryView.translatesAutoresizingMaskIntoConstraints = NO;
    self.summaryView.editable = NO;
    self.summaryView.selectable = YES;
    self.summaryView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.summaryView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.summaryView.layer.cornerRadius = 10;
    self.summaryView.text = @"等待启动事件。";
    [stack addArrangedSubview:self.summaryView];
    [NSLayoutConstraint activateConstraints:@[[self.summaryView.heightAnchor constraintGreaterThanOrEqualToConstant:320]]];
    [stack addArrangedSubview:[self makeLabel:@"最近启动事件" font:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline] color:UIColor.labelColor]];

    self.eventsView = [UITextView new];
    self.eventsView.translatesAutoresizingMaskIntoConstraints = NO;
    self.eventsView.editable = NO;
    self.eventsView.selectable = YES;
    self.eventsView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.eventsView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.eventsView.layer.cornerRadius = 10;
    self.eventsView.text = @"尚无事件。请先配置 Bundle ID，然后从系统桌面启动目标 App。";
    [stack addArrangedSubview:self.eventsView];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32],
        [self.eventsView.heightAnchor constraintGreaterThanOrEqualToConstant:300]
    ]];
}

- (NSString *)validatedBundleID {
    NSString *value = [self.bundleField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (value.length == 0 || value.length > 255) return nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9-]+(\\.[A-Za-z0-9_-]+)+$" options:0 error:nil];
    if (![regex firstMatchInString:value options:0 range:NSMakeRange(0, value.length)]) return nil;
    return value;
}

- (void)startCapture {
    [self.bundleField resignFirstResponder];
    NSString *bundleID = [self validatedBundleID];
    if (!bundleID) { [self showMessage:@"Bundle ID 格式不正确。请填写完整标识，例如 com.example.app。"]; return; }
    BOOL automatic = self.modeControl.selectedSegmentIndex == 1;
    NSDictionary *configuration = @{
        FLEXingStartupKeyEnabled: @YES,
        FLEXingStartupKeyAutomatic: @(automatic),
        FLEXingStartupKeyManualArmed: @(!automatic),
        FLEXingStartupKeyManualExpiresAt: @(NSDate.date.timeIntervalSince1970 + 600.0),
        FLEXingStartupKeyDeepCapture: @(self.deepSwitch.isOn),
        FLEXingStartupKeyCaptureDuration: @45.0
    };
    NSError *error = nil;
    if (![FLEXingStartupStore saveConfiguration:configuration forBundleIdentifier:bundleID error:&error]) {
        [self showMessage:error.localizedDescription ?: @"配置保存失败。"];
        return;
    }
    self.observedBundleID = bundleID;
    [[NSUserDefaults standardUserDefaults] setObject:bundleID forKey:@"FLEXingStartupLastBundleID"];
    self.statusLabel.textColor = UIColor.systemGreenColor;
    self.statusLabel.text = automatic ? @"状态：自动探索已启用；目标 App 每次启动都会创建独立会话。" : @"状态：一次性探索已预置；请在 10 分钟内从桌面启动目标 App。";
    [self refreshEvents];
}

- (void)stopCapture {
    [self.bundleField resignFirstResponder];
    NSString *bundleID = [self validatedBundleID] ?: self.observedBundleID;
    if (!bundleID) { [self showMessage:@"请先填写目标 App Bundle ID。"]; return; }
    NSDictionary *configuration = @{
        FLEXingStartupKeyEnabled: @NO,
        FLEXingStartupKeyAutomatic: @NO,
        FLEXingStartupKeyManualArmed: @NO,
        FLEXingStartupKeyManualExpiresAt: @0,
        FLEXingStartupKeyDeepCapture: @NO,
        FLEXingStartupKeyCaptureDuration: @30.0
    };
    NSError *error = nil;
    if (![FLEXingStartupStore saveConfiguration:configuration forBundleIdentifier:bundleID error:&error]) {
        [self showMessage:error.localizedDescription ?: @"停止配置写入失败。"];
        return;
    }
    self.observedBundleID = bundleID;
    [[NSUserDefaults standardUserDefaults] setObject:bundleID forKey:@"FLEXingStartupLastBundleID"];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = @"状态：已停止后续启动采集。当前正在运行的会话会在采集期限内结束。";
}

- (void)clearEvents {
    NSString *bundleID = [self validatedBundleID] ?: self.observedBundleID;
    if (bundleID.length == 0) { [self showMessage:@"请先填写目标 App Bundle ID。"]; return; }
    NSError *error = nil;
    if (![FLEXingStartupStore clearEventsForBundleIdentifier:bundleID error:&error]) {
        [self showMessage:error.localizedDescription ?: @"清空记录失败。"];
        return;
    }
    self.eventsView.text = @"记录已清空。";
}

- (void)refreshEvents {
    NSString *bundleID = [self validatedBundleID] ?: self.observedBundleID;
    if (bundleID.length == 0) return;
    self.observedBundleID = bundleID;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSDictionary *> *events = [FLEXingStartupStore eventsForBundleIdentifier:bundleID limit:120];
        NSString *summary = [FLEXingStartupReportBuilder summaryForEvents:events bundleIdentifier:bundleID];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSDictionary *event in events) {
            NSString *type = event[FLEXingStartupEventKeyType] ?: @"EVENT";
            NSString *category = event[FLEXingStartupEventKeyCategory] ?: @"";
            NSNumber *elapsedNS = event[@"elapsedNS"] ?: event[FLEXingStartupEventKeyMonotonicNS];
            double elapsed = elapsedNS ? elapsedNS.doubleValue / 1000000000.0 : 0;
            NSString *className = event[FLEXingStartupEventKeyClassName] ?: @"";
            NSDictionary *payload = [event[FLEXingStartupEventKeyPayload] isKindOfClass:NSDictionary.class] ? event[FLEXingStartupEventKeyPayload] : @{};
            NSString *detail = @"";
            if ([type isEqualToString:@"NUMERIC_LABEL_CHANGED"]) {
                detail = [NSString stringWithFormat:@" value=%@", payload[@"numericValue"] ?: @"?"];
            } else if ([type isEqualToString:@"CANDIDATE_VIEW_VISIBLE"]) {
                NSMutableArray<NSString *> *bits = [NSMutableArray array];
                if (payload[@"frame"]) [bits addObject:[NSString stringWithFormat:@"frame=%@", payload[@"frame"]]];
                NSString *owner = payload[@"responderControllerClass"];
                if ([owner isKindOfClass:NSString.class] && [(NSString *)owner length]) {
                    [bits addObject:[NSString stringWithFormat:@"vc=%@", owner]];
                }
                NSString *ancestor = payload[@"candidateAncestorClass"];
                if ([ancestor isKindOfClass:NSString.class] && [(NSString *)ancestor length]) {
                    [bits addObject:[NSString stringWithFormat:@"ancestor=%@", ancestor]];
                }
                if ([payload[@"fullScreenLike"] boolValue]) [bits addObject:@"fullscreen=1"];
                if ([payload[@"nameHint"] boolValue]) [bits addObject:@"nameHint=1"];
                detail = bits.count ? [NSString stringWithFormat:@" %@", [bits componentsJoinedByString:@" "]] : @"";
            } else if ([type isEqualToString:@"VIEW_DID_APPEAR"]) {
                id chainValue = payload[@"classChain"];
                id selectorValue = payload[@"selectorCandidates"];
                NSArray *chain = [chainValue isKindOfClass:NSArray.class] ? chainValue : @[];
                NSArray *selectors = [selectorValue isKindOfClass:NSArray.class] ? selectorValue : @[];
                NSString *chainText = chain.count
                    ? [[chain subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)3, chain.count))] componentsJoinedByString:@" > "]
                    : @"-";
                detail = [NSString stringWithFormat:@" chain=%@ methods=%lu", chainText, (unsigned long)selectors.count];
            } else if (payload[@"reason"]) {
                detail = [NSString stringWithFormat:@" reason=%@", payload[@"reason"]];
            }
            [lines addObject:[NSString stringWithFormat:@"%8.3fs  %@/%@  %@%@", elapsed, category, type, className, detail]];
        }
        NSString *rendered = lines.count ? [[lines reverseObjectEnumerator].allObjects componentsJoinedByString:@"\n"] : @"尚无启动事件。确认目标 App 已安装、注入过滤器覆盖该进程，并从桌面重新启动目标 App。";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.observedBundleID isEqualToString:bundleID]) return;
            self.summaryView.text = summary;
            self.eventsView.text = rendered;
        });
    });
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"启动探索" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
