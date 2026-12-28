//
//  FLEXingHomeViewController.m
//  FLEXingManager
//

#import "FLEXingHomeViewController.h"
#import "FLEXingDesignSystem.h"
#import "FLEXingAppsViewController.h"
#import "FLEXingAppSettingsViewController.h"
#import "FLEXingAppIconLoader.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingAppEnumerator.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingAppConfig.h"
#import "../Patches/FLEXingRuleStore.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>

static NSString * const FLEXingHomeCellIdentifier = @"FLEXingHomeCell";
static NSString * const FLEXingHomeOrderKey = @"HomeApplicationOrder";

// ─── 应用名 / 补丁开关 ─────────────────────────────────────────────────────────

static NSString *FLEXingHomeAppDisplayName(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) return @"";

    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass) {
        id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                    withObject:bundleIdentifier];
        SEL nameSelector = NSSelectorFromString(@"localizedName");
        if ([proxy respondsToSelector:nameSelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            NSString *name = [proxy performSelector:nameSelector];
#pragma clang diagnostic pop
            if ([name isKindOfClass:NSString.class] && name.length > 0) return name;
        }
    }

    NSBundle *bundle = [NSBundle bundleWithIdentifier:bundleIdentifier];
    NSString *name = bundle.localizedInfoDictionary[@"CFBundleDisplayName"]
        ?: bundle.infoDictionary[@"CFBundleDisplayName"];
    return [name isKindOfClass:NSString.class] && name.length > 0 ? name : bundleIdentifier;
}

/// 首页总开关：同时控制 FLEX UI 与去广告 / Hook 规则，并广播给注入侧。
static BOOL FLEXingHomeSetMasterEnabled(NSString *bundleIdentifier, BOOL enabled) {
    if (bundleIdentifier.length == 0) return NO;

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *applications = [preferences[@"Applications"] mutableCopy]
        ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *settings = [applications[bundleIdentifier] isKindOfClass:NSDictionary.class]
        ? [applications[bundleIdentifier] mutableCopy]
        : [NSMutableDictionary dictionary];
    settings[@"Enabled"] = @(enabled);
    settings[@"PatchesEnabled"] = @(enabled);
    applications[bundleIdentifier] = settings;
    preferences[@"Applications"] = applications;

    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:path atomically:YES];
    if (saved) {
        chmod(path.fileSystemRepresentation, 0666);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)FLEXingPreferencesChangedNotification,
                                             NULL, NULL, true);
    }
    return saved;
}

/// 只有 FLEX UI 与规则都开启时，首页总开关才显示为开。
static BOOL FLEXingHomeMasterEnabled(NSString *bundleIdentifier) {
    return FLEXingIsBundleEnabled(bundleIdentifier)
        && FLEXingIsBundleAdmittedForPatches(bundleIdentifier);
}

/// 首页顺序只是管理 App 的展示偏好，不广播 Darwin 通知，避免纯排序触发目标 App 热重载。
static BOOL FLEXingHomeSaveOrder(NSArray<NSString *> *orderedBundles) {
    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences()
        ?: [NSMutableDictionary dictionary];
    preferences[FLEXingHomeOrderKey] = orderedBundles ?: @[];

    NSString *path = FLEXingPreferencesPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL saved = [preferences writeToFile:path atomically:YES];
    if (saved) chmod(path.fileSystemRepresentation, 0666);
    return saved;
}

/// 已保存顺序优先；新出现的 App 只追加到末尾，消失项不占用位置。
static NSArray<NSString *> *FLEXingHomeOrderedBundles(NSArray<NSString *> *candidateBundles) {
    id rawSavedOrder = FLEXingLoadPreferences()[FLEXingHomeOrderKey];
    NSArray *savedOrder = [rawSavedOrder isKindOfClass:NSArray.class] ? rawSavedOrder : @[];
    NSMutableArray<NSString *> *orderedBundles = [NSMutableArray array];

    for (id value in savedOrder) {
        if (![value isKindOfClass:NSString.class]) continue;
        NSString *bundleID = (NSString *)value;
        if ([candidateBundles containsObject:bundleID] && ![orderedBundles containsObject:bundleID]) {
            [orderedBundles addObject:bundleID];
        }
    }
    for (NSString *bundleID in candidateBundles) {
        if (![orderedBundles containsObject:bundleID]) [orderedBundles addObject:bundleID];
    }

    // 首次升级或集合确实变化时才落盘；普通 Tab 切换 / 图标加载不改顺序、不写文件。
    if (![savedOrder isEqualToArray:orderedBundles]) FLEXingHomeSaveOrder(orderedBundles);
    return orderedBundles;
}

#pragma mark - 状态卡片

@interface FLEXingHomeStatusView : UIView
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *applicationValueLabel;
@property (nonatomic, strong) UILabel *methodEnabledValueLabel;
@property (nonatomic, strong) UILabel *networkEnabledValueLabel;
@property (nonatomic, strong) UILabel *networkStatusLabel;
+ (UILabel *)valueLabel;
+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption;
- (void)updateWithApplicationCount:(NSUInteger)applicationCount
           enabledMethodRuleCount:(NSUInteger)enabledMethodRuleCount
          enabledNetworkRuleCount:(NSUInteger)enabledNetworkRuleCount;
- (void)updateNetworkStatusWithEnabled:(NSUInteger)enabledCount
                              hasRules:(BOOL)hasRules
                     subscriptionCount:(NSUInteger)subscriptionCount
                   subscriptionErrors:(NSUInteger)errorCount;
@end

@implementation FLEXingHomeStatusView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;

        UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = FLEXingDSColorSurface();
        card.layer.cornerRadius = FLEXingDSRadiusPanel();
        if (@available(iOS 13.0, *)) card.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:card];

        UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        titleLabel.text = @"运行状态";
        titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        titleLabel.textColor = UIColor.labelColor;
        [card addSubview:titleLabel];

        self.statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.statusLabel.text = @"● 配置已就绪";
        self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        self.statusLabel.textColor = UIColor.systemGreenColor;
        // 放在「运行状态」后面，和标题同一行垂直居中。
        [card addSubview:self.statusLabel];

        self.applicationValueLabel = [FLEXingHomeStatusView valueLabel];
        self.methodEnabledValueLabel = [FLEXingHomeStatusView valueLabel];
        self.networkEnabledValueLabel = [FLEXingHomeStatusView valueLabel];

        UIStackView *metrics = [[UIStackView alloc] initWithArrangedSubviews:@[
            [FLEXingHomeStatusView tileWithValue:self.applicationValueLabel caption:@"已授权 App"],
            [FLEXingHomeStatusView tileWithValue:self.methodEnabledValueLabel caption:@"已启用方法规则"],
            [FLEXingHomeStatusView tileWithValue:self.networkEnabledValueLabel caption:@"已启用网络规则"],
        ]];
        metrics.translatesAutoresizingMaskIntoConstraints = NO;
        metrics.axis = UILayoutConstraintAxisHorizontal;
        metrics.distribution = UIStackViewDistributionFillEqually;
        metrics.alignment = UIStackViewAlignmentTop;
        metrics.spacing = 8.0;
        [card addSubview:metrics];

        self.networkStatusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        self.networkStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.networkStatusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
        self.networkStatusLabel.textColor = UIColor.secondaryLabelColor;
        self.networkStatusLabel.numberOfLines = 2;
        self.networkStatusLabel.text = @"网络规则：尚未添加";
        [card addSubview:self.networkStatusLabel];

        [NSLayoutConstraint activateConstraints:@[
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20.0],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-20.0],
            [card.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8.0],

            [titleLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [titleLabel.topAnchor constraintEqualToAnchor:card.topAnchor constant:12.0],

            [self.statusLabel.leadingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor constant:8.0],
            [self.statusLabel.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
            [self.statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:card.trailingAnchor constant:-16.0],

            [metrics.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [metrics.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [metrics.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:12.0],

            [self.networkStatusLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
            [self.networkStatusLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
            [self.networkStatusLabel.topAnchor constraintEqualToAnchor:metrics.bottomAnchor constant:8.0],
            [self.networkStatusLabel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
        ]];

        [self updateWithApplicationCount:0 enabledMethodRuleCount:0 enabledNetworkRuleCount:0];
    }
    return self;
}

+ (UILabel *)valueLabel {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = FLEXingDSFontMetric();
    label.textColor = UIColor.labelColor;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.6;
    label.text = @"0";
    return label;
}

+ (UIView *)tileWithValue:(UILabel *)valueLabel caption:(NSString *)caption {
    UILabel *captionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    captionLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    captionLabel.textColor = UIColor.secondaryLabelColor;
    captionLabel.text = caption;
    captionLabel.numberOfLines = 1;
    captionLabel.adjustsFontSizeToFitWidth = YES;
    captionLabel.minimumScaleFactor = 0.75;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[valueLabel, captionLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentLeading;
    stack.spacing = 2.0;
    return stack;
}

- (void)updateWithApplicationCount:(NSUInteger)applicationCount
           enabledMethodRuleCount:(NSUInteger)enabledMethodRuleCount
          enabledNetworkRuleCount:(NSUInteger)enabledNetworkRuleCount {
    self.applicationValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)applicationCount];
    self.methodEnabledValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)enabledMethodRuleCount];
    self.networkEnabledValueLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)enabledNetworkRuleCount];
    self.statusLabel.text = applicationCount > 0 ? @"● 配置已就绪" : @"● 尚未启用任何应用";
    self.statusLabel.textColor = applicationCount > 0 ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
}

- (void)updateNetworkStatusWithEnabled:(NSUInteger)enabledCount
                              hasRules:(BOOL)hasRules
                     subscriptionCount:(NSUInteger)subscriptionCount
                   subscriptionErrors:(NSUInteger)errorCount {
    if (!hasRules && subscriptionCount == 0) {
        self.networkStatusLabel.text = @"网络规则：尚未添加（到「导入导出」页管理网络规则与订阅）";
        self.networkStatusLabel.textColor = UIColor.secondaryLabelColor;
        return;
    }
    NSMutableString *text = [NSMutableString stringWithFormat:@"网络规则：订阅 %lu 个",
                             (unsigned long)subscriptionCount];
    if (subscriptionCount == 0) {
        [text setString:@"网络规则：仅本地规则"];
    }
    if (errorCount > 0) {
        [text appendFormat:@" · %lu 个更新失败", (unsigned long)errorCount];
        self.networkStatusLabel.textColor = FLEXingDSColorDanger();
    } else if (enabledCount > 0) {
        self.networkStatusLabel.textColor = FLEXingDSColorSuccess();
    } else {
        self.networkStatusLabel.textColor = UIColor.secondaryLabelColor;
    }
    self.networkStatusLabel.text = text;
}

@end

#pragma mark - 首页

@interface FLEXingHomeViewController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) FLEXingHomeStatusView *statusView;
/// 已添加应用的 bundleID，按用户自定义顺序。
@property (nonatomic, copy) NSArray<NSString *> *appBundleIdentifiers;
/// bundleID → 该应用下的规则数。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *ruleCountsByBundle;
/// bundleID → 该应用下「已启用」的规则数（1.7.28：0 规则的勾选项也要显示）。
@property (nonatomic, copy) NSDictionary<NSString *, NSNumber *> *enabledRuleCountsByBundle;
/// 有专属网络规则（appScope == 该 App）的 bundleID 集合：只加网络规则的 App 也算「有规则」，
/// 进入已添加应用列表并补登记补丁授权；全局网络规则不绑定具体 App，不参与。
@property (nonatomic, copy) NSSet<NSString *> *networkRuleBundles;
/// 应用图标缓存，避免每次刷新都重新取图。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *iconCache;
/// 占位图缓存（应用名首字），真实图标后台加载完成前先显示。
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *placeholderIconCache;
/// bundleID → 正在进行的图标请求令牌：令牌不一致的旧回调直接丢弃（避免旧请求阻塞新请求）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *iconLoadTokens;
/// bundleID → 已自动重试次数（图标接口偶尔晚就绪，最多补试 2 次，避免无限循环）。
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *iconRetryCounts;
@property (nonatomic, assign) NSUInteger iconLoadTokenSeed;
/// bundleID → 已安装应用信息（用于图标路径和名称）。
@property (nonatomic, copy) NSDictionary<NSString *, FLEXingAppInfo *> *appInfoByBundle;
/// 应用信息扫描中标记，避免每次刷新重复派发后台任务。
@property (nonatomic, assign) BOOL loadingApplicationInfo;
@property (nonatomic, strong) UILongPressGestureRecognizer *reorderGesture;
@property (nonatomic, strong) UIView *reorderSnapshot;
@property (nonatomic, strong) NSIndexPath *reorderSourceIndexPath;
@property (nonatomic, assign) BOOL homeOrderChangedDuringReorder;
/// 首屏异步刷新状态：后台读规则 / 网络规则，主线程应用结果；并发刷新合并成一次补跑。
@property (nonatomic, assign) BOOL refreshInFlight;
@property (nonatomic, assign) BOOL refreshPending;
@end

@implementation FLEXingHomeViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"首页";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.iconCache = [NSMutableDictionary dictionary];
    self.placeholderIconCache = [NSMutableDictionary dictionary];
    self.iconLoadTokens = [NSMutableDictionary dictionary];
    self.iconRetryCounts = [NSMutableDictionary dictionary];
    // 不注册 class：注册后 dequeue 出来的永远是 Default 样式，detailTextLabel 为 nil。

    // 固定高度的状态卡片直接作为表头，不参与行刷新，避免首屏出现重排闪烁。
    self.statusView = [[FLEXingHomeStatusView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 172)];
    self.tableView.tableHeaderView = self.statusView;

    self.reorderGesture = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleReorderGesture:)];
    self.reorderGesture.minimumPressDuration = 0.45;
    self.reorderGesture.delegate = self;
    [self.tableView addGestureRecognizer:self.reorderGesture];

    // 首帧先用上次摘要快速铺出列表与状态卡；真正的规则 / 网络规则读取放到后台，
    // 由 viewWillAppear 的异步刷新完成后热更新，避免首帧前同步解析大 JSON 拉长白屏。
    [self applyCachedHomeSummaryIfAvailable];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingManagerRulesDidSyncNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(rulesDidSync:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshData];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header = self.tableView.tableHeaderView;
    CGFloat width = self.tableView.bounds.size.width;
    if (header && header.frame.size.width != width) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}

- (void)refreshData {
    // 拖动期间不被规则同步 / 页面回显打断；手势结束时会统一补一次刷新。
    if (self.reorderSourceIndexPath) return;

    // 已安装应用信息用于显示真实名称和图标；后台扫描，避免首屏被枚举阻塞。
    [self loadApplicationInfoIfNeeded];

    // 规则文件 / 网络规则文件解析放后台，主线程只做轻量统计和 UI 更新。
    // 刷新期间再有通知进来只记 pending，本轮结束后补跑一次，避免并发重复解析。
    if (self.refreshInFlight) {
        self.refreshPending = YES;
        return;
    }
    self.refreshInFlight = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FLEXingRuleStore *store = [FLEXingRuleStore sharedStore];
        [store reloadFromDisk];
        NSArray<FLEXingRule *> *localRules = [store allLocalRules] ?: @[];
        FLEXingNetworkRuleStore *networkStore = [FLEXingNetworkRuleStore sharedStore];
        [networkStore reloadFromDisk];
        NSArray<FLEXingNetworkRule *> *networkLocal = [networkStore localRules] ?: @[];
        NSArray<FLEXingNetworkSubscription *> *subscriptions = [networkStore subscriptions] ?: @[];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.refreshInFlight = NO;
            [self applyLocalRules:localRules networkRules:networkLocal subscriptions:subscriptions];
            if (self.refreshPending) {
                self.refreshPending = NO;
                [self refreshData];
            }
        });
    });
}

- (void)applyLocalRules:(NSArray<FLEXingRule *> *)localRules
           networkRules:(NSArray<FLEXingNetworkRule *> *)networkLocal
          subscriptions:(NSArray<FLEXingNetworkSubscription *> *)subscriptions {

    // 按首次出现顺序收集「有规则」的应用，同时统计规则数 / 启用数。
    NSMutableArray<NSString *> *ruleBundles = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *enabledCounts = [NSMutableDictionary dictionary];
    NSUInteger enabledRules = 0;

    for (FLEXingRule *rule in localRules) {
        NSString *bundleID = rule.bundleIdentifier ?: @"";
        if (bundleID.length == 0) continue;

        if (!counts[bundleID]) [ruleBundles addObject:bundleID];
        counts[bundleID] = @([counts[bundleID] integerValue] + 1);

        if (rule.enabled) {
            enabledRules += 1;
            enabledCounts[bundleID] = @([enabledCounts[bundleID] integerValue] + 1);
        }
    }

    // 「有规则」口径 = 方法规则 ∪ 专属网络规则：任一存在即可进入已添加应用列表并补登记补丁授权，
    // 否则只有网络规则的 App 不会出现在列表里，注入侧也可能因未授权而加载不到去广告规则。
    // 只认作用域绑定到具体 App 的网络规则（全局规则不绑定 App，不扩大范围）。
    NSMutableSet<NSString *> *networkRuleBundles = [NSMutableSet set];
    for (NSString *bundleID in [[FLEXingNetworkRuleStore sharedStore] allScopedBundleIdentifiers] ?: @[]) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
        [networkRuleBundles addObject:bundleID];
        if (![ruleBundles containsObject:bundleID]) [ruleBundles addObject:bundleID];
    }
    self.networkRuleBundles = [networkRuleBundles copy];

    // 1.7.28 兼容迁移：注入侧改成「必须显式授权」后，历史上「有规则但
    // Applications 里没条目」的 App 会失去授权。这里统一补登记（幂等、无新增时不写盘）。
    FLEXingRegisterBundlesForPatches(ruleBundles);

    // 「已添加应用」= 应用加载里勾选的（Enabled=YES，按 Updated 首次添加顺序）
    // ∪ 有规则的。勾选项即使一条规则都没有也要出现在首页 —— 用户是先选 App、
    // 再慢慢加规则；有规则但没勾选的保留显示，避免旧数据从首页凭空消失。
    id rawApplications = FLEXingLoadPreferences()[@"Applications"];
    NSDictionary *applications = [rawApplications isKindOfClass:NSDictionary.class]
        ? rawApplications : nil;
    NSMutableArray<NSString *> *checkedBundles = [NSMutableArray array];
    for (NSString *bundleID in applications) {
        if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) continue;
        NSDictionary *settings = applications[bundleID];
        if (![settings isKindOfClass:NSDictionary.class]) continue;
        id enabled = settings[@"Enabled"];
        if ([enabled respondsToSelector:@selector(boolValue)] && [enabled boolValue]) {
            [checkedBundles addObject:bundleID];
        }
    }
    [checkedBundles sortUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
        NSDictionary *a = applications[left], *b = applications[right];
        id ta = a[@"Updated"], tb = b[@"Updated"];
        double va = [ta respondsToSelector:@selector(doubleValue)] ? [ta doubleValue] : 0;
        double vb = [tb respondsToSelector:@selector(doubleValue)] ? [tb doubleValue] : 0;
        if (va != vb) return va < vb ? NSOrderedAscending : NSOrderedDescending;
        return [left compare:right];
    }];

    NSMutableArray<NSString *> *candidateBundles = [checkedBundles mutableCopy];
    for (NSString *bundleID in ruleBundles) {
        if (![candidateBundles containsObject:bundleID]) [candidateBundles addObject:bundleID];
    }

    // 首页展示「有规则 ∪ 应用加载勾选」。总开关关闭规则后仍保留有规则的 App，
    // 避免用户找不到入口重新打开；开关同时控制 Enabled（FLEX UI）与 PatchesEnabled。
    // 顺序以用户拖动结果为准；首次升级沿用上面的候选顺序，新 App 固定追加末尾。
    NSArray<NSString *> *orderedBundles = FLEXingHomeOrderedBundles(candidateBundles);

    // 状态卡片统计 FLEX UI 与规则均开启的 App；列表同时保留未启用项。
    NSUInteger enabledApplications = 0;
    for (NSString *bundleID in orderedBundles) {
        if (FLEXingHomeMasterEnabled(bundleID)) enabledApplications += 1;
    }

    self.appBundleIdentifiers = orderedBundles;
    // 清掉取消选择且没有规则的页面内副本；不能让共享磁盘缓存已删但首页仍持有旧图。
    for (NSString *bundleID in [self.iconCache.allKeys copy]) {
        if (![orderedBundles containsObject:bundleID]) [self.iconCache removeObjectForKey:bundleID];
    }
    for (NSString *bundleID in [self.iconLoadTokens.allKeys copy]) {
        if (![orderedBundles containsObject:bundleID]) [self.iconLoadTokens removeObjectForKey:bundleID];
    }
    NSMutableArray<NSString *> *uncachedBundles = [NSMutableArray array];
    for (NSString *bundleID in orderedBundles) {
        if (!self.iconCache[bundleID]) [uncachedBundles addObject:bundleID];
    }
    [FLEXingAppIconLoader preloadDiskCachedIconsForBundleIdentifiers:uncachedBundles side:36.0];
    [FLEXingAppIconLoader synchronizeSelectedApplicationIcons];
    for (NSString *bundleID in orderedBundles) [self _startIconLoadForBundleIdentifier:bundleID];
    self.ruleCountsByBundle = counts;
    self.enabledRuleCountsByBundle = enabledCounts;

    // 独立网络规则 / 订阅源状态（已由后台刷新读入，这里只做统计）
    NSUInteger networkTotal = networkLocal.count;
    NSUInteger networkEnabled = 0;
    for (FLEXingNetworkRule *rule in networkLocal) if (rule.enabled) networkEnabled++;
    NSUInteger subscriptionErrors = 0;
    for (FLEXingNetworkSubscription *sub in subscriptions) {
        networkTotal += sub.ruleCount;
        if (sub.enabled) networkEnabled += sub.enabledRuleCount;
        if ([sub.lastStatus isEqualToString:@"error"]) subscriptionErrors++;
    }

    [self.statusView updateWithApplicationCount:enabledApplications
                       enabledMethodRuleCount:enabledRules
                      enabledNetworkRuleCount:networkEnabled];
    [self.statusView updateNetworkStatusWithEnabled:networkEnabled
                                           hasRules:networkTotal > 0
                                 subscriptionCount:subscriptions.count
                               subscriptionErrors:subscriptionErrors];
    [self saveHomeSummaryCacheWithOrderedBundles:orderedBundles
                                          counts:counts
                                   enabledCounts:enabledCounts
                             enabledApplications:enabledApplications
                                    enabledRules:enabledRules
                                  networkEnabled:networkEnabled
                                    networkTotal:networkTotal
                               subscriptionCount:subscriptions.count
                              subscriptionErrors:subscriptionErrors];
    [self.tableView reloadData];
}

#pragma mark - 首页摘要缓存

- (NSString *)homeSummaryCachePath {
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    return caches.length ? [caches stringByAppendingPathComponent:@"FLEXingHomeSummary.plist"] : nil;
}

/// 首帧前先用上次刷新落盘的小摘要渲染列表与状态卡：规则文件解析放后台，
/// 打开 App 立刻看到上次的应用列表和磁盘图标，不再白屏或先闪「还没有添加应用」。
- (void)applyCachedHomeSummaryIfAvailable {
    NSString *path = [self homeSummaryCachePath];
    NSDictionary *summary = path.length ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (![summary isKindOfClass:NSDictionary.class]) return;
    NSArray<NSString *> *bundles = summary[@"appBundleIdentifiers"];
    if (![bundles isKindOfClass:NSArray.class]) return;

    self.appBundleIdentifiers = bundles;
    self.ruleCountsByBundle = [summary[@"ruleCountsByBundle"] isKindOfClass:NSDictionary.class]
        ? summary[@"ruleCountsByBundle"] : @{};
    self.enabledRuleCountsByBundle = [summary[@"enabledRuleCountsByBundle"] isKindOfClass:NSDictionary.class]
        ? summary[@"enabledRuleCountsByBundle"] : @{};

    [FLEXingAppIconLoader preloadDiskCachedIconsForBundleIdentifiers:bundles side:36.0];
    for (NSString *bundleID in bundles) [self _startIconLoadForBundleIdentifier:bundleID];

    [self.statusView updateWithApplicationCount:[summary[@"enabledApplications"] unsignedIntegerValue]
                       enabledMethodRuleCount:[summary[@"enabledRules"] unsignedIntegerValue]
                      enabledNetworkRuleCount:[summary[@"networkEnabled"] unsignedIntegerValue]];
    [self.statusView updateNetworkStatusWithEnabled:[summary[@"networkEnabled"] unsignedIntegerValue]
                                           hasRules:[summary[@"networkTotal"] unsignedIntegerValue] > 0
                                 subscriptionCount:[summary[@"subscriptionCount"] unsignedIntegerValue]
                               subscriptionErrors:[summary[@"subscriptionErrors"] unsignedIntegerValue]];
    [self.tableView reloadData];
}

- (void)saveHomeSummaryCacheWithOrderedBundles:(NSArray<NSString *> *)orderedBundles
                                        counts:(NSDictionary<NSString *, NSNumber *> *)counts
                                 enabledCounts:(NSDictionary<NSString *, NSNumber *> *)enabledCounts
                           enabledApplications:(NSUInteger)enabledApplications
                                  enabledRules:(NSUInteger)enabledRules
                                networkEnabled:(NSUInteger)networkEnabled
                                  networkTotal:(NSUInteger)networkTotal
                             subscriptionCount:(NSUInteger)subscriptionCount
                            subscriptionErrors:(NSUInteger)subscriptionErrors {
    NSString *path = [self homeSummaryCachePath];
    if (path.length == 0) return;
    NSDictionary *summary = @{
        @"appBundleIdentifiers": orderedBundles ?: @[],
        @"ruleCountsByBundle": counts ?: @{},
        @"enabledRuleCountsByBundle": enabledCounts ?: @{},
        @"enabledApplications": @(enabledApplications),
        @"enabledRules": @(enabledRules),
        @"networkEnabled": @(networkEnabled),
        @"networkTotal": @(networkTotal),
        @"subscriptionCount": @(subscriptionCount),
        @"subscriptionErrors": @(subscriptionErrors),
    };
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        [summary writeToFile:path atomically:YES];
    });
}

- (void)loadApplicationInfoIfNeeded {
    if (self.appInfoByBundle || self.loadingApplicationInfo) return;

    self.loadingApplicationInfo = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSMutableDictionary<NSString *, FLEXingAppInfo *> *map = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *info in [FLEXingAppEnumerator installedApplications]) {
            if (info.bundleIdentifier.length > 0) map[info.bundleIdentifier] = info;
        }
        NSDictionary<NSString *, FLEXingAppInfo *> *applications = [map copy];

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.appInfoByBundle = applications;
            strongSelf.loadingApplicationInfo = NO;
            // 应用信息（含 bundlePath）到位后，作废之前「没有 bundlePath」的图标请求，
            // 否则旧请求若先失败并占着 loading 标记，列表会一直停在文字占位；
            // 这里清掉令牌后 reloadData 会立即按真实 bundlePath 重新请求图标。
            [strongSelf.iconLoadTokens removeAllObjects];
            [strongSelf.iconRetryCounts removeAllObjects];
            // 占位图里的首字可能来自 bundleID 兜底名，名称到位后重新生成。
            [strongSelf.placeholderIconCache removeAllObjects];
            if (!strongSelf.reorderSourceIndexPath) [strongSelf.tableView reloadData];
        });
    });
}

- (void)rulesDidSync:(NSNotification *)notification {
    [self refreshData];
}

#pragma mark - 跳转

- (void)pushViewController:(UIViewController *)viewController {
    [self.navigationController pushViewController:viewController animated:YES];
}

- (void)openApps {
    [self pushViewController:[[FLEXingAppsViewController alloc] init]];
}

/// 统一走 FLEXingAppIconLoader：先立即返回占位图，真实图标后台加载，完成后只刷新可见 cell。
/// 避免在 cellForRow 同步读 .app 图标资源 / 调 SpringBoard 图标接口卡住主线程。
- (UIImage *)appIconForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return nil;
    UIImage *cached = self.iconCache[bundleIdentifier]
        ?: [FLEXingAppIconLoader cachedIconForBundleIdentifier:bundleIdentifier side:36.0];
    if (cached) {
        self.iconCache[bundleIdentifier] = cached;
        return cached;
    }

    NSString *name = self.appInfoByBundle[bundleIdentifier].displayName
        ?: FLEXingHomeAppDisplayName(bundleIdentifier);
    UIImage *placeholder = self.placeholderIconCache[bundleIdentifier];
    if (!placeholder) {
        placeholder = [FLEXingAppIconLoader placeholderIconForDisplayName:name side:36.0];
        if (placeholder) self.placeholderIconCache[bundleIdentifier] = placeholder;
    }
    if (self.iconLoadTokens[bundleIdentifier]) return placeholder;
    [self _startIconLoadForBundleIdentifier:bundleIdentifier];
    return self.iconCache[bundleIdentifier] ?: placeholder;
}

/// 刷新指定应用当前可见的 cell 图标（不整表 reloadData，避免重置滚动位置）。
- (void)_applyIcon:(UIImage *)icon toVisibleCellsForBundleIdentifier:(NSString *)bundleIdentifier {
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows) {
        if (indexPath.section != 0) continue;
        if (indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) continue;
        if (![self.appBundleIdentifiers[(NSUInteger)indexPath.row] isEqualToString:bundleIdentifier]) continue;
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
        if (cell) {
            cell.imageView.image = icon;
            [cell setNeedsLayout];
        }
    }
}

- (void)_startIconLoadForBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0 || ![self.appBundleIdentifiers containsObject:bundleIdentifier]) return;
    if (self.iconCache[bundleIdentifier]) return;
    if (self.iconLoadTokens[bundleIdentifier]) return;

    // 首次调用时应用信息（bundlePath）可能还没扫描完：后台先按 bundleID 快速查一次
    // 真实 .app 路径，再交给图标加载器走本地文件快路径，避免直接落到很慢的私有
    // 图标接口兜底（多款应用并发时就是「打开后过一会儿图标才出来」的主因）。
    NSString *bundlePath = self.appInfoByBundle[bundleIdentifier].bundlePath;
    NSUInteger token = ++self.iconLoadTokenSeed;
    self.iconLoadTokens[bundleIdentifier] = @(token);

    __weak typeof(self) weakSelf = self;
    [FLEXingAppIconLoader requestIconForBundleIdentifier:bundleIdentifier bundlePath:bundlePath
                                                  side:36.0 completion:^(UIImage *icon) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSNumber *currentToken = strongSelf.iconLoadTokens[bundleIdentifier];
        if (!currentToken || currentToken.unsignedIntegerValue != token) return;
        [strongSelf.iconLoadTokens removeObjectForKey:bundleIdentifier];
        if (![strongSelf.appBundleIdentifiers containsObject:bundleIdentifier]) return;
        if (icon) {
            strongSelf.iconCache[bundleIdentifier] = icon;
            [strongSelf.iconRetryCounts removeObjectForKey:bundleIdentifier];
            [strongSelf _applyIcon:icon toVisibleCellsForBundleIdentifier:bundleIdentifier];
            return;
        }

        // 图标接口偶尔晚就绪：最多补试 2 次；共享加载器同时限制失败后的请求频率。
        NSUInteger retries = [strongSelf.iconRetryCounts[bundleIdentifier] unsignedIntegerValue];
        if (retries >= 2) return;
        strongSelf.iconRetryCounts[bundleIdentifier] = @(retries + 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf2 = weakSelf;
            if (!strongSelf2 || strongSelf2.iconCache[bundleIdentifier] || strongSelf2.iconLoadTokens[bundleIdentifier]) return;
            if (![strongSelf2.appBundleIdentifiers containsObject:bundleIdentifier]) return;
            [strongSelf2 _startIconLoadForBundleIdentifier:bundleIdentifier];
        });
    }];
}

#pragma mark - 应用开关

- (void)appSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.appBundleIdentifiers.count) return;
    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)sender.tag];
    FLEXingHomeSetMasterEnabled(bundleID, sender.isOn);
    [self refreshData];
}

#pragma mark - 长按拖动排序

- (void)moveHomeApplicationFromRow:(NSInteger)sourceRow toRow:(NSInteger)destinationRow {
    NSInteger count = (NSInteger)self.appBundleIdentifiers.count;
    if (sourceRow < 0 || sourceRow >= count || destinationRow < 0 || destinationRow >= count
        || sourceRow == destinationRow) return;
    NSMutableArray<NSString *> *orderedBundles = [self.appBundleIdentifiers mutableCopy];
    NSString *bundleID = orderedBundles[(NSUInteger)sourceRow];
    [orderedBundles removeObjectAtIndex:(NSUInteger)sourceRow];
    [orderedBundles insertObject:bundleID atIndex:(NSUInteger)destinationRow];
    self.appBundleIdentifiers = orderedBundles;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.reorderGesture) return YES;
    if (self.appBundleIdentifiers.count < 2) return NO;

    CGPoint point = [gestureRecognizer locationInView:self.tableView];
    NSIndexPath *indexPath = [self.tableView indexPathForRowAtPoint:point];
    if (!indexPath || indexPath.section != 0 ||
        indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return NO;

    // 在开关上长按时仍交给开关，不意外进入整行拖动。
    UIView *hitView = [self.tableView hitTest:point withEvent:nil];
    while (hitView && hitView != self.tableView) {
        if ([hitView isKindOfClass:UIControl.class]) return NO;
        hitView = hitView.superview;
    }
    return YES;
}

- (void)handleReorderGesture:(UILongPressGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            NSIndexPath *indexPath = [self.tableView
                indexPathForRowAtPoint:[gesture locationInView:self.tableView]];
            if (!indexPath || indexPath.section != 0 ||
                indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return;
            UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
            UIView *snapshot = [cell snapshotViewAfterScreenUpdates:NO];
            if (!snapshot) return;

            self.reorderSourceIndexPath = indexPath;
            self.homeOrderChangedDuringReorder = NO;
            self.reorderSnapshot = snapshot;
            snapshot.frame = [self.tableView rectForRowAtIndexPath:indexPath];
            snapshot.layer.shadowColor = UIColor.blackColor.CGColor;
            snapshot.layer.shadowOpacity = 0.18;
            snapshot.layer.shadowRadius = 10.0;
            snapshot.layer.shadowOffset = CGSizeMake(0, 5);
            [self.tableView addSubview:snapshot];
            cell.hidden = YES;
            self.tableView.panGestureRecognizer.enabled = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            NSIndexPath *source = self.reorderSourceIndexPath;
            if (!source || !self.reorderSnapshot) return;

            CGPoint point = [gesture locationInView:self.tableView];
            CGPoint center = self.reorderSnapshot.center;
            center.y = point.y;
            self.reorderSnapshot.center = center;

            NSIndexPath *target = [self.tableView indexPathForRowAtPoint:point];
            if (!target || target.section != 0) {
                // 拖过首行 / 尾行后仍允许落到应用列表两端。
                CGRect firstRect = [self.tableView rectForRowAtIndexPath:
                    [NSIndexPath indexPathForRow:0 inSection:0]];
                NSInteger row = point.y < CGRectGetMidY(firstRect)
                    ? 0 : (NSInteger)self.appBundleIdentifiers.count - 1;
                target = [NSIndexPath indexPathForRow:row inSection:0];
            }
            if (target.row == source.row) return;

            [self moveHomeApplicationFromRow:source.row toRow:target.row];
            self.homeOrderChangedDuringReorder = YES;
            [self.tableView moveRowAtIndexPath:source toIndexPath:target];
            self.reorderSourceIndexPath = target;
            [self.tableView cellForRowAtIndexPath:target].hidden = YES;
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            BOOL wasReordering = self.reorderSourceIndexPath != nil;
            BOOL shouldSave = self.homeOrderChangedDuringReorder;
            [self.reorderSnapshot removeFromSuperview];
            self.reorderSnapshot = nil;
            self.reorderSourceIndexPath = nil;
            self.homeOrderChangedDuringReorder = NO;
            self.tableView.panGestureRecognizer.enabled = YES;
            for (UITableViewCell *cell in self.tableView.visibleCells) cell.hidden = NO;
            if (shouldSave) FLEXingHomeSaveOrder(self.appBundleIdentifiers);
            if (wasReordering) [self refreshData];
            break;
        }
        default:
            break;
    }
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)self.appBundleIdentifiers.count, 1);
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 0 && self.appBundleIdentifiers.count > 1
        && indexPath.row < (NSInteger)self.appBundleIdentifiers.count;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath
           toIndexPath:(NSIndexPath *)destinationIndexPath {
    [self moveHomeApplicationFromRow:sourceIndexPath.row toRow:destinationIndexPath.row];
    FLEXingHomeSaveOrder(self.appBundleIdentifiers);
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    // 固定行高比自动行高更稳定，也给图标和两行文字留出上下空间。
    return 60.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 40)];
    header.backgroundColor = UIColor.clearColor;

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"已添加应用";
    titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    titleLabel.textColor = UIColor.secondaryLabelColor;
    [header addSubview:titleLabel];

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [titleLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:20.0],
        [titleLabel.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
    ]];

    // 右上角「+」：没有应用时用醒目的蓝色，已有应用时降低存在感，避免抢视觉。
    BOOL hasApps = self.appBundleIdentifiers.count > 0;
    UIButton *addButton = [UIButton buttonWithType:UIButtonTypeSystem];
    addButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightMedium];
    [addButton setImage:[UIImage systemImageNamed:@"plus" withConfiguration:config]
               forState:UIControlStateNormal];
    addButton.tintColor = hasApps
        ? [UIColor.secondaryLabelColor colorWithAlphaComponent:0.45]
        : UIColor.systemBlueColor;
    addButton.accessibilityLabel = @"添加应用";
    [addButton addTarget:self action:@selector(openApps) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:addButton];
    [constraints addObjectsFromArray:@[
        [addButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-20.0],
        [addButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [addButton.widthAnchor constraintEqualToConstant:32.0],
        [addButton.heightAnchor constraintEqualToConstant:32.0],
    ]];
    [NSLayoutConstraint activateConstraints:constraints];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 40.0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:FLEXingHomeCellIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:FLEXingHomeCellIdentifier];
    }
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 1;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.hidden = NO;

    if (self.appBundleIdentifiers.count == 0) {
        cell.imageView.image = [UIImage systemImageNamed:@"app.badge.plus"];
        cell.imageView.tintColor = UIColor.tertiaryLabelColor;
        cell.textLabel.text = @"还没有添加应用";
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.detailTextLabel.text = @"点右上角 + 在「应用加载」里勾选应用；勾选后即使没有规则也会显示在这里";
        return cell;
    }

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSInteger ruleCount = [self.ruleCountsByBundle[bundleID] integerValue];

    NSString *applicationName = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);

    UIImage *appIcon = [self appIconForBundleIdentifier:bundleID];
    cell.imageView.image = appIcon;
    cell.imageView.tintColor = nil;
    // 30pt 图标在默认图标区域内居中，避免撑满行高。
    cell.imageView.contentMode = UIViewContentModeCenter;
    cell.textLabel.text = applicationName;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    // 1.7.28：应用加载里勾选、但还没加规则的 App 也会出现在这里，
    // 别把它显示成干巴巴的「0 条规则」，顺带标出注入侧是否真的已授权。
    NSInteger enabledCount = [self.enabledRuleCountsByBundle[bundleID] integerValue];
    BOOL masterEnabled = FLEXingHomeMasterEnabled(bundleID);
    NSString *state = masterEnabled ? @"已启用" : @"未启用";
    if (ruleCount == 0) {
        if ([self.networkRuleBundles containsObject:bundleID]) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 仅网络规则 · %@",
                                         state, bundleID];
        } else {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 尚未添加规则 · %@",
                                         state, bundleID];
        }
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %ld 条规则（%ld 启用）· %@",
                                     state, (long)ruleCount, (long)enabledCount, bundleID];
    }
    cell.detailTextLabel.numberOfLines = 1;
    cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
    cell.detailTextLabel.minimumScaleFactor = 0.8;

    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = masterEnabled;
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.appBundleIdentifiers.count == 0) {
        [self openApps];
        return;
    }
    if (indexPath.row >= (NSInteger)self.appBundleIdentifiers.count) return;

    NSString *bundleID = self.appBundleIdentifiers[(NSUInteger)indexPath.row];
    NSString *name = self.appInfoByBundle[bundleID].displayName
        ?: FLEXingHomeAppDisplayName(bundleID);
    NSDictionary *applicationInfo = @{
        @"name": name ?: bundleID,
        @"bundleIdentifier": bundleID,
    };
    FLEXingAppSettingsViewController *settings =
        [[FLEXingAppSettingsViewController alloc] initWithApplicationInfo:applicationInfo];
    [self.navigationController pushViewController:settings animated:YES];
}

@end
