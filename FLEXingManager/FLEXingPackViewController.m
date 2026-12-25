//
//  FLEXingPackViewController.m
//  FLEXingManager — 智能扩展包列表 / 详情 / 越狱绑定与导入预览
//

#import "FLEXingPackViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingPackManager.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingAppEnumerator.h"

#pragma mark - 小工具

static NSUInteger FLEXingPackMapItemCount(NSDictionary *map) {
    if (![map isKindOfClass:NSDictionary.class]) return 0;
    NSUInteger total = 0;
    for (id v in [(NSDictionary *)map allValues]) {
        if ([v isKindOfClass:NSArray.class]) total += [(NSArray *)v count];
    }
    return total;
}

static NSString *FLEXingPackCategoryLabel(NSString *category) {
    if ([category isEqualToString:@"ad"]) return @"去广告";
    if ([category isEqualToString:@"jailbreak"]) return @"越狱兼容";
    if ([category isEqualToString:@"knowledge"]) return @"识别画像";
    return @"混合";
}

static NSString *FLEXingPackSlugForFileName(NSString *raw) {
    if (raw.length == 0) return @"pack";
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    NSCharacterSet *bad = allowed.invertedSet;
    // 中文也保留，仅替换路径非法字符。
    bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t "];
    return [[raw componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"-"];
}

static NSString *FLEXingPackStatsLine(NSDictionary *pack) {
    NSDictionary *stats = [pack[@"stats"] isKindOfClass:NSDictionary.class] ? pack[@"stats"] : nil;
    NSUInteger m = stats ? [stats[@"methodRules"] integerValue] : [pack[@"methodRules"] isKindOfClass:NSArray.class] ? [(NSArray *)pack[@"methodRules"] count] : 0;
    NSUInteger n = stats ? [stats[@"networkRules"] integerValue] : [pack[@"networkRules"] isKindOfClass:NSArray.class] ? [(NSArray *)pack[@"networkRules"] count] : 0;
    NSUInteger ad = stats ? [stats[@"adClasses"] integerValue] : FLEXingPackMapItemCount(pack[@"knowledge"][@"adClasses"]);
    NSUInteger lc = stats ? [stats[@"launchClasses"] integerValue] : FLEXingPackMapItemCount(pack[@"knowledge"][@"launchClasses"]);
    NSUInteger tpl = stats ? [stats[@"templates"] integerValue] : [(pack[@"jailbreak"][@"methodTemplates"] ?: @[]) count];
    NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : @{};
    NSUInteger priors = stats ? [stats[@"selectorPriors"] integerValue]
                              : ([intel[@"selectorPriors"] isKindOfClass:NSDictionary.class] ? [intel[@"selectorPriors"] count] : 0);
    NSUInteger patterns = stats ? [stats[@"methodPatterns"] integerValue]
                                : ([intel[@"methodPatterns"] isKindOfClass:NSArray.class] ? [intel[@"methodPatterns"] count] : 0);
    NSUInteger hintApps = stats ? [stats[@"hintBundles"] integerValue]
                                : ([intel[@"bundleHints"] isKindOfClass:NSDictionary.class] ? [intel[@"bundleHints"] count] : 0);
    NSUInteger hintMethods = [stats[@"hintMethods"] integerValue];
    NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : @{};
    NSUInteger lfPats = stats ? [stats[@"launchFlowPatterns"] integerValue] : [lf[@"patterns"] count];
    NSUInteger lfProfiles = stats ? [stats[@"launchFlowProfiles"] integerValue] : [lf[@"bundleProfiles"] count];
    if (m == 0 && n == 0 && (priors > 0 || patterns > 0 || hintApps > 0 || lfPats > 0 || lfProfiles > 0)) {
        NSMutableArray<NSString *> *intelParts = [NSMutableArray arrayWithObject:@"识别推理包（不直接装规则）"];
        if (priors > 0) [intelParts addObject:[NSString stringWithFormat:@"先验 %lu", (unsigned long)priors]];
        if (patterns > 0) [intelParts addObject:[NSString stringWithFormat:@"模式 %lu", (unsigned long)patterns]];
        if (hintApps > 0) [intelParts addObject:[NSString stringWithFormat:@"%lu App / %lu 条方法线索", (unsigned long)hintApps, (unsigned long)hintMethods]];
        if (ad > 0) [intelParts addObject:[NSString stringWithFormat:@"画像 %lu 类", (unsigned long)ad]];
        if (lfPats > 0) [intelParts addObject:[NSString stringWithFormat:@"流程跳过模式 %lu", (unsigned long)lfPats]];
        if (lfProfiles > 0) [intelParts addObject:[NSString stringWithFormat:@"流程画像 %lu App", (unsigned long)lfProfiles]];
        return [intelParts componentsJoinedByString:@" · "];
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (priors > 0) [parts addObject:[NSString stringWithFormat:@"先验 %lu", (unsigned long)priors]];
    if (m > 0) [parts addObject:[NSString stringWithFormat:@"方法 %lu", (unsigned long)m]];
    if (n > 0) [parts addObject:[NSString stringWithFormat:@"网络 %lu", (unsigned long)n]];
    if (ad > 0) [parts addObject:[NSString stringWithFormat:@"广告类 %lu", (unsigned long)ad]];
    if (lc > 0) [parts addObject:[NSString stringWithFormat:@"开屏类 %lu", (unsigned long)lc]];
    if (tpl > 0) [parts addObject:[NSString stringWithFormat:@"越狱模板 %lu", (unsigned long)tpl]];
    return parts.count > 0 ? [parts componentsJoinedByString:@" · "] : @"仅基础信息";
}

#pragma mark - 可搜索多选 App 选择器（绑定越狱模板用）

@interface FLEXingPackAppPickerViewController : UITableViewController <UISearchBarDelegate>
@property (nonatomic, copy) void (^onSelect)(NSArray<NSString *> *bundleIDs);
@property (nonatomic, copy) NSString *packTitle;
@property (nonatomic, strong) NSArray<FLEXingAppInfo *> *allApps;
@property (nonatomic, strong) NSArray<FLEXingAppInfo *> *filteredApps;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedBundles;
@property (nonatomic, strong) UISearchBar *searchBar;
@end

@implementation FLEXingPackAppPickerViewController

- (instancetype)initWithPackTitle:(NSString *)packTitle
               preselectedBundles:(NSSet<NSString *> *)preselected
                         onSelect:(void (^)(NSArray<NSString *> *bundleIDs))onSelect {
    self = [super initWithStyle:UITableViewStylePlain];
    if (self) {
        _packTitle = [packTitle copy] ?: @"扩展包";
        _selectedBundles = preselected ? [preselected mutableCopy] : [NSMutableSet set];
        _onSelect = [onSelect copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择要绑定的 App";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.backgroundColor = FLEXingDSColorBackground();

    self.searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 0, 52)];
    self.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
    self.searchBar.delegate = self;
    self.searchBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.tableView.tableHeaderView = self.searchBar;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self action:@selector(cancelTapped)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"绑定" style:UIBarButtonItemStyleDone
                                       target:self action:@selector(confirmTapped)];
    [self updateRightButtonTitle];

    self.allApps = @[];
    self.filteredApps = @[];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *rawApps = [FLEXingAppEnumerator installedApplications] ?: @[];
        NSArray<FLEXingAppInfo *> *apps = [rawApps sortedArrayUsingComparator:^NSComparisonResult(FLEXingAppInfo *a, FLEXingAppInfo *b) {
            if (a.isSystemApplication != b.isSystemApplication) return a.isSystemApplication ? NSOrderedDescending : NSOrderedAscending;
            return [(a.displayName.length > 0 ? a.displayName : a.bundleIdentifier ?: @"")
                    compare:(b.displayName.length > 0 ? b.displayName : b.bundleIdentifier ?: @"")];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingPackAppPickerViewController *ss = weakSelf;
            if (!ss) return;
            ss.allApps = apps;
            [ss applyFilter:ss.searchBar.text];
        });
    });
}

- (void)updateRightButtonTitle {
    self.navigationItem.rightBarButtonItem.title =
        self.selectedBundles.count > 0 ? [NSString stringWithFormat:@"绑定(%lu)", (unsigned long)self.selectedBundles.count] : @"绑定";
}

- (void)applyFilter:(NSString *)text {
    NSString *q = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (q.length == 0) {
        self.filteredApps = self.allApps;
    } else {
        NSPredicate *pred = [NSPredicate predicateWithBlock:^BOOL(FLEXingAppInfo *app, __unused NSDictionary *bindings) {
            return [app.bundleIdentifier.lowercaseString rangeOfString:q].location != NSNotFound ||
                   [app.displayName.lowercaseString rangeOfString:q].location != NSNotFound;
        }];
        self.filteredApps = [self.allApps filteredArrayUsingPredicate:pred];
    }
    [self.tableView reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applyFilter:searchText];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)confirmTapped {
    NSArray<NSString *> *picked = [self.selectedBundles allObjects];
    if (picked.count == 0) {
        FLEXingShowNotice(@"未选择应用", @"请先勾选至少一个要绑定的 App。");
        return;
    }
    void (^cb)(NSArray<NSString *> *) = self.onSelect;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(picked);
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.filteredApps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"PickerAppCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PickerAppCell"];
    FLEXingAppInfo *app = self.filteredApps[(NSUInteger)indexPath.row];
    cell.textLabel.font = FLEXingDSFontRowTitle();
    cell.textLabel.text = app.displayName ?: app.bundleIdentifier;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
    cell.detailTextLabel.text = app.bundleIdentifier;
    BOOL sel = [self.selectedBundles containsObject:app.bundleIdentifier];
    cell.accessoryType = sel ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *bid = self.filteredApps[(NSUInteger)indexPath.row].bundleIdentifier;
    if (!bid) return;
    if ([self.selectedBundles containsObject:bid]) [self.selectedBundles removeObject:bid];
    else [self.selectedBundles addObject:bid];
    [self updateRightButtonTitle];
    [self.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

@end

#pragma mark - 扩展包详情页

@interface FLEXingPackDetailViewController : UITableViewController
@property (nonatomic, copy) NSString *packID;
@property (nonatomic, strong, nullable) NSDictionary *pack;
@property (nonatomic, strong, nullable) NSDictionary *entrySummary;
@property (nonatomic, strong) NSArray<NSString *> *orderedBundles;
@property (nonatomic, strong) NSArray<NSString *> *boundBundles;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *appNameByBundle;
@property (nonatomic, strong) NSMapTable<UISwitch *, NSString *> *switchBundleMap;
@end

@implementation FLEXingPackDetailViewController

- (instancetype)initWithPackID:(NSString *)packID {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _packID = [packID copy];
        _appNameByBundle = @{};
        _switchBundleMap = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 60;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(packStoreDidChange:)
                                                 name:FLEXingPackManagerDidChangeNotification
                                               object:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<FLEXingAppInfo *> *apps = [FLEXingAppEnumerator installedApplications];
        NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
        for (FLEXingAppInfo *app in apps) {
            if (app.bundleIdentifier.length > 0 && app.displayName.length > 0) map[app.bundleIdentifier] = app.displayName;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FLEXingPackDetailViewController *ss = weakSelf;
            if (!ss) return;
            ss.appNameByBundle = map;
            [ss.tableView reloadData];
        });
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadFromStore];
}

- (void)packStoreDidChange:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    [self reloadFromStore];
}

- (void)reloadFromStore {
    FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];
    self.pack = [mgr installedPackWithID:self.packID];
    self.entrySummary = nil;
    for (NSDictionary *s in [mgr installedPackSummaries]) {
        if ([s[@"id"] isEqualToString:self.packID]) { self.entrySummary = s; break; }
    }
    if (!self.pack || !self.entrySummary) {
        if (self.isViewLoaded) {
            [self.navigationController popViewControllerAnimated:YES];
        }
        return;
    }
    self.title = self.pack[@"title"] ?: @"扩展包详情";

    NSSet *prioritySet = [NSSet setWithArray:[mgr targetBundlesForPackID:self.packID] ?: @[]];
    // targetBundlesForPackID 已包含目标全集；若 summary 内已缓存 targetBundles，保持一致。
    NSArray *sumTargets = self.entrySummary[@"targetBundles"];
    if ([sumTargets isKindOfClass:NSArray.class] && sumTargets.count > 0) prioritySet = [NSSet setWithArray:sumTargets];
    NSArray<NSString *> *sorted = [prioritySet.allObjects sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a compare:b] == NSOrderedDescending ? NSOrderedAscending : ([a compare:b]);
    }];
    self.orderedBundles = sorted;

    NSMutableArray<NSString *> *bound = [NSMutableArray array];
    NSDictionary *bindings = self.entrySummary[@"jailbreakBindings"];
    if ([bindings isKindOfClass:NSDictionary.class]) {
        for (NSString *b in bindings) if ([bindings[b] boolValue]) [bound addObject:b];
    }
    [bound sortUsingSelector:@selector(compare:)];
    self.boundBundles = bound;
    [self.tableView reloadData];
}

- (NSString *)displayNameForBundle:(NSString *)bundle {
    NSString *name = self.appNameByBundle[bundle];
    return name.length > 0 ? [NSString stringWithFormat:@"%@（%@）", name, bundle] : bundle;
}

#pragma mark - 分区与行

// 分区：0 总开关；1 按 App 生效；2 越狱模板绑定（有模板或已绑定时显示）；3 内容明细；4 导出与卸载
- (BOOL)showsBindingSection {
    NSUInteger tpl = [self.pack[@"jailbreak"][@"methodTemplates"] count];
    return tpl > 0 || self.boundBundles.count > 0;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 5; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return self.orderedBundles.count;
        case 2: return self.showsBindingSection ? (self.boundBundles.count + 2) : 0;
        case 3: return 8;
        case 4: return 3;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return @"包总开关";
        case 1: return [NSString stringWithFormat:@"按 App 生效状态（%lu 个目标 App）", (unsigned long)self.orderedBundles.count];
        case 2: return self.showsBindingSection ? @"越狱规则模板绑定" : nil;
        case 3: return @"包内容";
        case 4: return @"导出与卸载";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case 0:
            return @"新安装的扩展包默认关闭，不会静默生效。拨动总开关会清空下方的「按 App 单独覆盖」，让全部目标 App 跟随总开关。";
        case 1: {
            BOOL global = [self.entrySummary[@"enabled"] boolValue];
            NSString *gs = global ? @"开启" : @"关闭";
            return [NSString stringWithFormat:@"当前包总开关为「%@」。单独拨动某个 App 的开关会写入按 App 覆盖（即使包总开关关着，也能单独让某一个 App 生效）；点按某一行可「恢复跟随包总开关」。此开关同时控制该 App 的广告画像、开屏画像、方法与网络规则以及路径隐藏。", gs];
        }
        case 2:
            if (self.showsBindingSection) {
                return @"把 jailbreak.methodTemplates 实例化为所选 App 的 L1 方法规则，并为该 App 开启包内通用 paths 的底层 C 路径隐藏（stat/lstat/access/fopen/opendir，已自动豁免 FLEXing 自身路径）。绑定会立即开启包总开关并覆盖该 App 为生效。包内 profiles 专属画像不受解绑影响，可在上一分区单独控制。";
            }
            return nil;
        case 3: {
            NSString *sum = self.pack[@"summary"];
            return sum.length > 0 ? sum : nil;
        }
        case 4:
            return @"卸载只删除归属本包的 L1/L2 方法规则与账本内记录的网络规则 UUID，绝不会改动你自己手动创建或导入的本地规则。用户手动删过的包内规则在升级时不会复活。";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"PackDetailCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PackDetailCell"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = FLEXingDSColorTextPrimary();
    cell.textLabel.font = FLEXingDSFontRowTitle();
    cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.text = nil;

    FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];

    if (indexPath.section == 0) {
        BOOL on = [self.entrySummary[@"enabled"] boolValue];
        cell.textLabel.text = @"启用扩展包";
        cell.detailTextLabel.text = on ? @"包内画像与规则对目标 App 生效（仍受按 App 覆盖影响）" : @"包内画像与规则默认不生效";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = on;
        sw.tag = 10000;
        [sw addTarget:self action:@selector(globalSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    if (indexPath.section == 1) {
        NSString *bundle = self.orderedBundles[(NSUInteger)indexPath.row];
        BOOL active = [mgr isPackEnabled:self.packID forBundle:bundle];
        NSDictionary *overrides = [self.entrySummary[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? self.entrySummary[@"bundleOverrides"] : @{};
        NSNumber *ov = overrides[bundle];
        cell.textLabel.text = self.appNameByBundle[bundle] ?: bundle;
        if (ov) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 已单独覆盖（点按行可恢复跟随）", active ? @"生效中" : @"已停用"];
        } else {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 跟随包总开关", active ? @"生效中" : @"已停用"];
        }
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = active;
        [self.switchBundleMap setObject:bundle forKey:sw];
        [sw addTarget:self action:@selector(bundleSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    if (indexPath.section == 2) {
        if (indexPath.row < (NSInteger)self.boundBundles.count) {
            NSString *b = self.boundBundles[(NSUInteger)indexPath.row];
            cell.textLabel.text = self.appNameByBundle[b] ?: b;
            cell.detailTextLabel.text = [NSString stringWithFormat:@"已绑定 %lu 条规则模板 · 点按可解绑",
                                        (unsigned long)[self.pack[@"jailbreak"][@"methodTemplates"] count]];
            cell.accessoryType = UITableViewCellAccessoryDetailButton;
            return cell;
        }
        if (indexPath.row == (NSInteger)self.boundBundles.count) {
            cell.textLabel.text = @"从已安装 App 中选择绑定…";
            cell.textLabel.textColor = FLEXingDSColorAccent();
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        }
        cell.textLabel.text = @"手动输入 Bundle ID 绑定…";
        cell.textLabel.textColor = FLEXingDSColorAccent();
        return cell;
    }

    if (indexPath.section == 3) {
        NSDictionary *k = self.pack[@"knowledge"] ?: @{};
        NSDictionary *jb = self.pack[@"jailbreak"] ?: @{};
        static NSArray<NSString *> *labels;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            labels = @[@"版本 / 类型", @"方法规则", @"网络规则", @"广告类画像", @"开屏类画像", @"SDK 识别分组", @"越狱画像与模板", @"规则落盘归属"];
        });
        NSUInteger adClasses = FLEXingPackMapItemCount(k[@"adClasses"]);
        NSUInteger launchClasses = FLEXingPackMapItemCount(k[@"launchClasses"]);
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = labels[(NSUInteger)indexPath.row];
        switch (indexPath.row) {
            case 0:
                cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · %@", self.pack[@"version"] ?: @"1.0.0", FLEXingPackCategoryLabel(self.pack[@"category"])];
                break;
            case 1:
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 条静态规则（仅作用于包声明的目标 App）", (unsigned long)[self.pack[@"methodRules"] count]];
                break;
            case 2:
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 条（与本地规则同键冲突时自动跳过，不覆盖用户规则）", (unsigned long)[self.pack[@"networkRules"] count]];
                break;
            case 3:
                cell.detailTextLabel.text = adClasses > 0 ? [NSString stringWithFormat:@"%lu 个精确类名（注入元素识别与 ADS 静态候选）", (unsigned long)adClasses] : @"无";
                break;
            case 4:
                cell.detailTextLabel.text = launchClasses > 0 ? [NSString stringWithFormat:@"%lu 个开屏广告专用类", (unsigned long)launchClasses] : @"无";
                break;
            case 5:
                cell.detailTextLabel.text = [k[@"adSDKs"] count] > 0 ? [NSString stringWithFormat:@"%lu 组 SDK 类名 / 前缀指纹", (unsigned long)[k[@"adSDKs"] count]] : @"无";
                break;
            case 6:
                cell.detailTextLabel.text = [NSString stringWithFormat:@"profiles %lu 个 App · 模板 %lu 条 · 通用隐藏路径 %lu 条",
                                            (unsigned long)[jb[@"profiles"] count],
                                            (unsigned long)[jb[@"methodTemplates"] count],
                                            (unsigned long)[jb[@"paths"] count]];
                break;
            default:
                cell.detailTextLabel.text = [NSString stringWithFormat:@"方法规则归属 pack:%@，不进入网络订阅表", self.packID];
                break;
        }
        return cell;
    }

    // section 4
    if (indexPath.row == 0) {
        cell.textLabel.text = @"导出为 .fxpack（gzip 压缩）";
        cell.textLabel.textColor = FLEXingDSColorAccent();
        cell.detailTextLabel.text = @"体积小，可直接分享或导入到另一台设备";
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"导出为 .json（明文）";
        cell.textLabel.textColor = FLEXingDSColorAccent();
        cell.detailTextLabel.text = @"便于用文本编辑器查看或二次加工";
    } else {
        cell.textLabel.text = @"卸载扩展包";
        cell.textLabel.textColor = FLEXingDSColorDanger();
        cell.detailTextLabel.text = @"移除本包写入的全部规则与画像，不影响本地规则";
    }
    return cell;
}

#pragma mark - 交互回调

- (void)globalSwitchChanged:(UISwitch *)sender {
    NSError *err = nil;
    BOOL ok = [[FLEXingPackManager sharedManager] setPackEnabled:sender.isOn forPackID:self.packID error:&err];
    if (!ok) {
        FLEXingShowNotice(@"切换失败", err.localizedDescription ?: @"无法写入包配置。");
    }
    [self reloadFromStore];
}

- (void)bundleSwitchChanged:(UISwitch *)sender {
    NSString *bundle = [self.switchBundleMap objectForKey:sender];
    if (bundle.length == 0) return;
    NSError *err = nil;
    BOOL ok = [[FLEXingPackManager sharedManager] setPackEnabled:sender.isOn forBundleID:bundle packID:self.packID error:&err];
    if (!ok) FLEXingShowNotice(@"设置失败", err.localizedDescription ?: @"无法写入按 App 覆盖。");
    [self reloadFromStore];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];

    if (indexPath.section == 1 && indexPath.row < (NSInteger)self.orderedBundles.count) {
        NSString *bundle = self.orderedBundles[(NSUInteger)indexPath.row];
        NSDictionary *overrides = [self.entrySummary[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? self.entrySummary[@"bundleOverrides"] : @{};
        if (!overrides[bundle]) return;
        __weak typeof(self) weakSelf = self;
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"恢复跟随包总开关"
                                                                    message:self.appNameByBundle[bundle] ?: bundle
                                                             preferredStyle:UIAlertControllerStyleActionSheet];
        [ac addAction:[UIAlertAction actionWithTitle:@"恢复跟随包总开关" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            NSError *err = nil;
            if (![mgr clearBundleOverrideForPackID:weakSelf.packID bundleID:bundle error:&err]) {
                FLEXingShowNotice(@"操作失败", err.localizedDescription ?: @"无法清除覆盖。");
            }
            [weakSelf reloadFromStore];
        }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }

    if (indexPath.section == 2) {
        if (indexPath.row < (NSInteger)self.boundBundles.count) {
            NSString *b = self.boundBundles[(NSUInteger)indexPath.row];
            __weak typeof(self) weakSelf = self;
            FLEXingShowConfirm(@"解绑越狱模板",
                [NSString stringWithFormat:@"解绑「%@」后，该 App 的本包模板规则会被移除，通用路径隐藏不再由绑定触发（profiles 画像若有仍按 App 开关生效）。", self.appNameByBundle[b] ?: b],
                @"解绑", @"取消", YES, ^{
                    NSError *err = nil;
                    if (![mgr unbindJailbreakPackFromBundles:@[b] packID:weakSelf.packID error:&err]) {
                        FLEXingShowNotice(@"解绑失败", err.localizedDescription ?: @"写入失败");
                    }
                    [weakSelf reloadFromStore];
                });
            return;
        }
        if (indexPath.row == (NSInteger)self.boundBundles.count) {
            [self presentAppPickerForBinding];
        } else {
            [self presentManualBundleInput];
        }
        return;
    }

    if (indexPath.section == 4) {
        if (indexPath.row == 0) [self exportPackGzip:YES];
        else if (indexPath.row == 1) [self exportPackGzip:NO];
        else [self confirmUninstall];
    }
}

- (void)presentAppPickerForBinding {
    NSSet *preselected = [NSSet setWithArray:self.boundBundles];
    __weak typeof(self) weakSelf = self;
    FLEXingPackAppPickerViewController *picker =
        [[FLEXingPackAppPickerViewController alloc] initWithPackTitle:self.pack[@"title"] preselectedBundles:preselected onSelect:^(NSArray<NSString *> *bundleIDs) {
            NSError *err = nil;
            BOOL ok = [[FLEXingPackManager sharedManager] bindJailbreakPackToBundles:bundleIDs packID:weakSelf.packID error:&err];
            if (!ok) FLEXingShowNotice(@"绑定失败", err.localizedDescription ?: @"写入失败");
        }];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)presentManualBundleInput {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"手动绑定 Bundle ID"
                                                                message:@"输入要应用越狱规则模板与路径隐藏的 App Bundle ID"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"例如 com.example.app";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak typeof(self) weakSelf = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"绑定" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *b = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (b.length == 0) return;
        NSError *err = nil;
        if (![[FLEXingPackManager sharedManager] bindJailbreakPackToBundles:@[b] packID:weakSelf.packID error:&err]) {
            FLEXingShowNotice(@"绑定失败", err.localizedDescription ?: @"Bundle ID 不合法或写入失败。");
        }
        [weakSelf reloadFromStore];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)exportPackGzip:(BOOL)gzip {
    NSError *err = nil;
    NSData *data = [[FLEXingPackManager sharedManager] exportDataForPackID:self.packID gzip:gzip error:&err];
    if (!data) {
        FLEXingShowNotice(@"导出失败", err.localizedDescription ?: @"无法生成导出文件。");
        return;
    }
    NSString *fileName = [NSString stringWithFormat:@"%@-%@.%@",
                          FLEXingPackSlugForFileName(self.pack[@"title"] ?: self.packID),
                          self.pack[@"version"] ?: @"1.0.0",
                          gzip ? @"fxpack" : @"json"];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    if (![data writeToFile:path atomically:YES]) {
        FLEXingShowNotice(@"导出失败", @"无法写入临时目录。");
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    FLEXingPresentShareMenu(self, self.view, @[url], nil, @"导出智能扩展包", ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

- (void)confirmUninstall {
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"卸载扩展包",
        [NSString stringWithFormat:@"确定卸载「%@」吗？本包写入的方法规则与本包拥有的网络规则会被一并移除，你的本地规则不受影响。",
         self.pack[@"title"] ?: self.packID],
        @"卸载", @"取消", YES, ^{
            NSError *err = nil;
            BOOL ok = [[FLEXingPackManager sharedManager] uninstallPackWithID:weakSelf.packID error:&err];
            if (!ok) {
                FLEXingShowNotice(@"卸载失败", err.localizedDescription ?: @"请重试。");
                return;
            }
            [weakSelf.navigationController popViewControllerAnimated:YES];
            FLEXingShowNotice(@"已卸载", @"扩展包及其归属规则已清理。");
        });
}

@end

#pragma mark - 扩展包列表页

@interface FLEXingPackViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, id> *> *summaries;
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, id> *> *builtInItems;
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *> *installedByID;
@end

@implementation FLEXingPackViewController

- (instancetype)init {
    return [self initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"智能扩展包";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 68;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                      target:self action:@selector(importFromFileTapped)];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(packStoreDidChange:)
                                                 name:FLEXingPackManagerDidChangeNotification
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

- (void)packStoreDidChange:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadFromStore]; });
        return;
    }
    [self reloadFromStore];
}

- (void)reloadFromStore {
    FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];
    self.summaries = [mgr installedPackSummaries] ?: @[];
    // 内置包文件为静态资源，只在首次进入和手动下拉刷新时读取解析，避免每次开关都重新 gunzip。
    if (!self.builtInItems) self.builtInItems = [mgr builtInPacks] ?: @[];
    NSMutableDictionary<NSString *, NSDictionary *> *byID = [NSMutableDictionary dictionary];
    for (NSDictionary *s in self.summaries) {
        NSString *pid = s[@"id"];
        if (pid) byID[pid] = s;
    }
    self.installedByID = byID;
    if (self.isViewLoaded) [self.tableView reloadData];
}

#pragma mark - Table

// 分区：0 操作入口；1 内置扩展包（有内置包时显示）；2 已安装
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return self.builtInItems.count;
    return self.summaries.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"安装与导入";
    if (section == 1) return self.builtInItems.count > 0 ? @"内置精选扩展包（随 App 分发）" : nil;
    return @"已安装的扩展包";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"智能扩展包为 ADS 全局探索与智能识别中心提供「识别推理情报」：广告关键元素画像、关键方法模式、参数类型特征和本 App 已验证方法线索。纯推理情报包启用后不直接写入任何拦截规则，只让候选更准、排序更合理（可按 App 开关）；带规则物化的扩展包才写入隔离的 pack: 规则，且绝不覆盖你手动创建的规则。不内嵌第三方 dylib、不执行脚本、不含 VIP 破解。";
    }
    if (section == 1 && self.builtInItems.count > 0) {
        return @"内置整合包把广告识别推理与越狱兼容合在一个包里：安装即开启识别推理（不写入广告拦截规则）；包内预置规则只作用于其声明的专项 App，通用越狱模板需手动绑定 App 才生效，均可按 App 单独开关。";
    }
    if (section == 2) {
        if (self.summaries.count == 0) {
            return @"尚未安装任何扩展包。可以从上方「内置精选扩展包」一键安装，或从文件 / 剪贴板导入。";
        }
        return @"左侧开关直接切换包总开关（会清空按 App 单独覆盖）；点按进入详情页可做按 App 细粒度开关、越狱模板绑定、导出与卸载。修改后注入侧自动热重载，无需重启手机（部分已缓存的方法 Hook 在下次打开目标 App 时完整生效）。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"PackCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PackCell"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.font = FLEXingDSFontCardTitle();
    cell.textLabel.textColor = FLEXingDSColorTextPrimary();
    cell.textLabel.numberOfLines = 2;
    cell.detailTextLabel.font = FLEXingDSFontFootnote();
    cell.detailTextLabel.textColor = FLEXingDSColorTextSecondary();
    cell.detailTextLabel.numberOfLines = 0;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"从文件导入扩展包…";
            cell.textLabel.textColor = FLEXingDSColorAccent();
            cell.detailTextLabel.text = @"支持 .fxpack（gzip）/ .json / .json.gz";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"从剪贴板导入扩展包…";
            cell.textLabel.textColor = FLEXingDSColorAccent();
            cell.detailTextLabel.text = @"粘贴明文扩展包 JSON（含 FLEXing.Pack/v1）";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            NSUInteger uninstalled = 0;
            for (NSDictionary *item in self.builtInItems) {
                NSString *pid = item[@"pack"][@"id"];
                if (pid && !self.installedByID[pid]) uninstalled++;
            }
            cell.textLabel.text = uninstalled > 0
                ? [NSString stringWithFormat:@"一键安装内置智能增强包（未安装 %lu 个）", (unsigned long)uninstalled]
                : @"重装内置智能增强包";
            cell.textLabel.textColor = FLEXingDSColorAccent();
            cell.detailTextLabel.text = @"整合广告识别推理与越狱兼容，安装即开启识别推理";
        }
        return cell;
    }

    if (indexPath.section == 1) {
        NSDictionary *pack = self.builtInItems[(NSUInteger)indexPath.row][@"pack"];
        NSString *pid = pack[@"id"];
        NSDictionary *installed = self.installedByID[pid];
        cell.textLabel.text = pack[@"title"] ?: pid;
        NSString *status = installed
            ? [NSString stringWithFormat:@"已安装 v%@ · 点此预览/重装", installed[@"version"] ?: pack[@"version"]]
            : @"未安装 · 点此预览安装";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · %@ · %@\n%@",
                                     pack[@"version"] ?: @"1.0.0", FLEXingPackCategoryLabel(pack[@"category"]), status,
                                     FLEXingPackStatsLine(pack)];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    NSDictionary *s = self.summaries[(NSUInteger)indexPath.row];
    cell.textLabel.text = s[@"title"] ?: s[@"id"];
    NSInteger appCount = [s[@"targetBundles"] count];
    BOOL on = [s[@"enabled"] boolValue];
    NSDictionary *ov = [s[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? s[@"bundleOverrides"] : @{};
    NSString *stateText = on ? @"总开关已开启" : @"总开关已关闭";
    if (ov.count > 0) stateText = [stateText stringByAppendingFormat:@" · %lu 个单独覆盖", (unsigned long)ov.count];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · %@ · %d 个目标 App\n%@\n%@",
                                 s[@"version"] ?: @"1.0.0",
                                 FLEXingPackCategoryLabel(s[@"category"]),
                                 (int)appCount,
                                 FLEXingPackStatsLine(s),
                                 stateText];
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = indexPath.row;
    [sw addTarget:self action:@selector(installedSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        if (indexPath.row == 0) [self importFromFileTapped];
        else if (indexPath.row == 1) [self importFromPasteboardTapped];
        else [self installAllBuiltInTapped];
        return;
    }
    if (indexPath.section == 1) {
        NSDictionary *item = self.builtInItems[(NSUInteger)indexPath.row];
        NSData *data = [NSData dataWithContentsOfFile:item[@"path"]];
        if (!data) {
            FLEXingShowNotice(@"读取失败", @"内置扩展包文件不存在。");
            return;
        }
        [FLEXingPackViewController presentImportPreviewForData:data
                                                    sourceName:item[@"pack"][@"title"]
                                                          host:self
                                                    onInstalled:^(NSString *packID) {
                                                        // 安装成功后不自动跳详情，由用户决定；列表会通过通知刷新。
                                                    }];
        return;
    }
    if (indexPath.section == 2 && indexPath.row < (NSInteger)self.summaries.count) {
        NSString *pid = self.summaries[(NSUInteger)indexPath.row][@"id"];
        FLEXingPackDetailViewController *detail = [[FLEXingPackDetailViewController alloc] initWithPackID:pid];
        [self.navigationController pushViewController:detail animated:YES];
    }
}

#pragma mark - 开关与导入

- (void)installedSwitchChanged:(UISwitch *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.summaries.count) return;
    NSString *pid = self.summaries[(NSUInteger)sender.tag][@"id"];
    NSError *err = nil;
    BOOL ok = [[FLEXingPackManager sharedManager] setPackEnabled:sender.isOn forPackID:pid error:&err];
    if (!ok) FLEXingShowNotice(@"切换失败", err.localizedDescription ?: @"无法写入扩展包开关。");
    [self reloadFromStore];
}

- (void)importFromFileTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.data", @"public.json", @"public.text"]
                       inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL accessing = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (accessing) [url stopAccessingSecurityScopedResource];
    if (!data) {
        FLEXingShowNotice(@"读取失败", @"无法读取所选文件。");
        return;
    }
    [FLEXingPackViewController presentImportPreviewForData:data
                                                sourceName:url.lastPathComponent ?: @"文件"
                                                      host:self
                                                onInstalled:nil];
}

- (void)importFromPasteboardTapped {
    NSString *text = UIPasteboard.generalPasteboard.string;
    if (text.length == 0) {
        FLEXingShowNotice(@"剪贴板为空", @"请先复制扩展包的明文 JSON（format 为 FLEXing.Pack/v1）再试。");
        return;
    }
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    [FLEXingPackViewController presentImportPreviewForData:data sourceName:@"剪贴板" host:self onInstalled:nil];
}

- (void)installAllBuiltInTapped {
    if (self.builtInItems.count == 0) {
        FLEXingShowNotice(@"无内置扩展包", @"当前安装包未附带内置 SmartPacks 资源，可使用文件导入。");
        return;
    }
    NSArray<NSDictionary *> *targets = self.builtInItems;
    NSString *msg = targets.count == 1
        ? @"将安装内置整合智能增强包：\n· 自动开启广告识别推理（增强 ADS 与智能识别中心，不写入广告拦截规则）；\n· 内置越狱规则只对农业银行或你手动绑定的 App 生效，可按 App 单独关闭。\n\n已安装过的会保留原有启停设置。"
        : [NSString stringWithFormat:
           @"将安装 %lu 个内置扩展包：含识别推理模型的包安装后自动开启识别增强；不含推理模型的规则包安装后默认关闭。\n\n已安装过的包保留原有启停设置。",
           (unsigned long)targets.count];
    NSDictionary *installedBefore = [self.installedByID copy] ?: @{};
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(@"一键安装内置智能增强包", msg, @"安装", @"取消", NO, ^{
        NSUInteger okCount = 0, autoEnabled = 0;
        NSMutableArray<NSString *> *failedTitles = [NSMutableArray array];
        FLEXingPackManager *mgr = [FLEXingPackManager sharedManager];
        NSMutableArray<NSString *> *legacyIDsToRemove = [NSMutableArray array];
        // 旧版拆分内置包的 ID：只有本次整合包确实安装成功后，才清理这些已被取代的旧内置包（不影响用户手动导入的其它规则包）。
        for (NSString *legacyID in @[@"ad-intel-engine-cn", @"jailbreak-bypass-generic", @"jailbreak-bypass-abc"]) {
            BOOL stillShipped = NO;
            for (NSDictionary *item in targets) {
                if ([item[@"pack"][@"id"] isEqualToString:legacyID]) { stillShipped = YES; break; }
            }
            if (!stillShipped && installedBefore[legacyID]) [legacyIDsToRemove addObject:legacyID];
        }
        for (NSDictionary *item in targets) {
            NSDictionary *p = item[@"pack"];
            NSDictionary *intelDict = [p[@"intelligence"] isKindOfClass:NSDictionary.class] ? p[@"intelligence"] : nil;
            BOOL isInferencePack = (intelDict.count > 0);
            NSData *data = [NSData dataWithContentsOfFile:item[@"path"]];
            NSError *err = nil;
            NSString *pid = data ? [mgr installPackData:data enableImmediately:isInferencePack error:&err] : nil;
            if (pid) {
                okCount++;
                if (isInferencePack) autoEnabled++;
            } else {
                [failedTitles addObject:p[@"title"] ?: p[@"id"] ?: @"未知"];
            }
        }
        if (okCount > 0) {
            for (NSString *legacyID in legacyIDsToRemove) {
                [mgr uninstallPackWithID:legacyID error:nil];
            }
        }
        [weakSelf reloadFromStore];
        NSString *body = failedTitles.count > 0
            ? [NSString stringWithFormat:@"成功安装 %lu 个，失败 %lu 个：%@", (unsigned long)okCount, (unsigned long)failedTitles.count, [failedTitles componentsJoinedByString:@"、"]]
            : [NSString stringWithFormat:@"已安装内置智能增强包，识别推理增强已开启（重新打开目标 App 的 ADS / 智能识别中心即可看到效果）。越狱模板可在详情页按需绑定 App。%@",
               legacyIDsToRemove.count > 0 ? @"已自动清理被合并取代的旧拆分内置包。" : @""];
        FLEXingShowNotice(@"内置扩展包安装完成", body);
    });
}

#pragma mark - 导入预览三选一

+ (void)presentImportPreviewForData:(NSData *)data
                         sourceName:(NSString *)sourceName
                               host:(UIViewController *)host
                         onInstalled:(void (^)(NSString *))onInstalled {
    NSError *err = nil;
    NSDictionary *pack = [FLEXingPackManager parsePackData:data error:&err];
    if (!pack) {
        FLEXingShowNotice(@"扩展包解析失败",
                          [NSString stringWithFormat:@"「%@」不是有效的 FLEXing 扩展包：\n%@",
                           sourceName ?: @"文件", err.localizedDescription ?: @"格式不正确"]);
        return;
    }
    NSDictionary *k = pack[@"knowledge"] ?: @{};
    NSUInteger adClasses = FLEXingPackMapItemCount(k[@"adClasses"]);
    NSUInteger launchClasses = FLEXingPackMapItemCount(k[@"launchClasses"]);
    NSUInteger sdkGroups = [k[@"adSDKs"] count];
    NSDictionary *jb = pack[@"jailbreak"] ?: @{};
    NSUInteger tpl = [jb[@"methodTemplates"] count];

    NSMutableSet<NSString *> *bundles = [NSMutableSet set];
    for (NSDictionary *r in pack[@"methodRules"] ?: @[]) {
        if ([r[@"bundleIdentifier"] isKindOfClass:NSString.class]) [bundles addObject:r[@"bundleIdentifier"]];
    }
    for (NSDictionary *r in pack[@"networkRules"] ?: @[]) {
        NSString *s = r[@"appScope"];
        if ([s isKindOfClass:NSString.class] && s.length > 0 && ![s isEqualToString:@"*"]) [bundles addObject:s];
    }
    for (NSArray *map in @[k[@"adClasses"] ?: @{}, k[@"launchClasses"] ?: @{}]) {
        if ([map isKindOfClass:NSDictionary.class]) {
            for (NSString *key in (NSDictionary *)map) if (![key isEqualToString:@"*"]) [bundles addObject:key];
        }
    }
    for (NSString *key in jb[@"profiles"] ?: @{}) [bundles addObject:key];
    for (NSString *b in jb[@"autoBundles"] ?: @[]) [bundles addObject:b];
    NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : @{};
    NSDictionary *bh = [intel[@"bundleHints"] isKindOfClass:NSDictionary.class] ? intel[@"bundleHints"] : @{};
    for (NSString *b in bh) if (![b isEqualToString:@"*"]) [bundles addObject:b];
    NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : @{};
    NSDictionary *lfProf = [lf[@"bundleProfiles"] isKindOfClass:NSDictionary.class] ? lf[@"bundleProfiles"] : @{};
    for (NSString *b in lfProf) if (![b isEqualToString:@"*"]) [bundles addObject:b];
    BOOL isInferencePack = (intel.count > 0);

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *summary = pack[@"summary"];
    if (summary.length > 0) [lines addObject:summary];
    [lines addObject:[NSString stringWithFormat:@"版本：v%@ · 分类：%@", pack[@"version"] ?: @"1.0.0", FLEXingPackCategoryLabel(pack[@"category"])]];
    if (intel.count > 0) {
        NSUInteger hintMethodsTotal = 0;
        for (NSDictionary *h in bh.allValues) hintMethodsTotal += [h[@"m"] count];
        [lines addObject:[NSString stringWithFormat:@"识别推理模型：selector 先验 %lu 条 · 方法模式 %lu 个 · 按 App 方法线索 %lu 条（覆盖 %lu 个 App）",
                          (unsigned long)[intel[@"selectorPriors"] count],
                          (unsigned long)[intel[@"methodPatterns"] count],
                          (unsigned long)                          hintMethodsTotal, (unsigned long)bh.count]];
        NSUInteger lfPats = [lf[@"patterns"] count], lfProfCount = lfProf.count;
        if (lfPats > 0 || lfProfCount > 0) {
            [lines addObject:[NSString stringWithFormat:@"启动流程跳过（launchFlow）：%lu 条定位模式 · %lu 个 App 精确 bundleProfiles", (unsigned long)lfPats, (unsigned long)lfProfCount]];
        }
    }
    [lines addObject:[NSString stringWithFormat:@"直接写入的方法规则 %lu 条 · 网络规则 %lu 条", (unsigned long)[pack[@"methodRules"] count], (unsigned long)[pack[@"networkRules"] count]]];
    [lines addObject:[NSString stringWithFormat:@"广告类画像 %lu · 开屏画像 %lu · SDK 分组 %lu", (unsigned long)adClasses, (unsigned long)launchClasses, (unsigned long)sdkGroups]];
    if (jb.count > 0) {
        NSString *jbLine = [NSString stringWithFormat:@"越狱模板 %lu 条 · 专属路径画像 %lu 个 App",
                            (unsigned long)tpl, (unsigned long)[jb[@"profiles"] count]];
        if ([jb[@"autoBundles"] count] > 0) {
            jbLine = [jbLine stringByAppendingFormat:@" · 自动绑定 %lu 个 App", (unsigned long)[jb[@"autoBundles"] count]];
        }
        [lines addObject:jbLine];
    }
    [lines addObject:[NSString stringWithFormat:@"涉及目标 App：%lu 个", (unsigned long)bundles.count]];

    NSDictionary *filterStats = pack[@"filterStats"];
    NSUInteger skippedM = [filterStats[@"skippedMethod"] integerValue];
    NSUInteger skippedN = [filterStats[@"skippedNetwork"] integerValue];
    if (skippedM + skippedN > 0) {
        [lines addObject:[NSString stringWithFormat:@"安全过滤已剔除：方法 %lu 条、网络 %lu 条", (unsigned long)skippedM, (unsigned long)skippedN]];
    }
    if (isInferencePack) {
        if ([pack[@"methodRules"] count] == 0 && [pack[@"networkRules"] count] == 0) {
            [lines addObject:@"本包为纯识别推理包：不会自动写入任何拦截规则，开启后只增强 ADS 与智能识别中心的「关键元素识别 + 关键方法推理」。建议在「安装并开启识别增强」后重启目标 App 体验。"];
        } else {
            [lines addObject:[NSString stringWithFormat:
                @"本包为「推理 + 规则」整合包：开启后识别推理对所有已授权 App 生效；包内 %lu 条方法规则只作用于各自声明的目标 App（越狱模板仍需手动绑定），可在详情页按 App 单独开关。",
                (unsigned long)[pack[@"methodRules"] count]]];
        }
    } else {
        [lines addObject:@"规则不会静默覆盖你手动创建的同名本地规则（网络规则同键冲突自动跳过）。升级已有扩展包会保留当前启停状态。"];
    }

    UIViewController *presenter = FLEXingShareResolveHost(host) ?: host;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"导入扩展包：%@", pack[@"title"]]
                                                                message:[lines componentsJoinedByString:@"\n"]
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"仅安装（暂不启用）" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSError *iErr = nil;
        NSString *pid = [[FLEXingPackManager sharedManager] installPackData:data enableImmediately:NO error:&iErr];
        if (pid) {
            if (onInstalled) onInstalled(pid);
            FLEXingShowNotice(@"安装完成", [NSString stringWithFormat:@"「%@」已安装，当前总开关为关闭状态。\n可在「导入导出 → 智能扩展包」中开启或按 App 精细设置。", pack[@"title"]]);
        } else {
            FLEXingShowNotice(@"安装失败", iErr.localizedDescription ?: @"写入扩展包失败。");
        }
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:isInferencePack ? @"安装并开启识别增强" : @"安装并启用" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSError *iErr = nil;
        NSString *pid = [[FLEXingPackManager sharedManager] installPackData:data enableImmediately:YES error:&iErr];
        if (pid) {
            if (onInstalled) onInstalled(pid);
            FLEXingShowNotice(@"已安装并启用", [NSString stringWithFormat:@"「%@」已启用。\n请确保目标 App 已授权注入并关闭安全模式；已打开的目标 App 重启后规则与 Hook 最完整。", pack[@"title"]]);
        } else {
            FLEXingShowNotice(@"安装失败", iErr.localizedDescription ?: @"写入扩展包失败。");
        }
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    if (presenter) {
        [presenter presentViewController:ac animated:YES completion:nil];
    } else {
        FLEXingShowNotice(@"无法弹出确认框", @"请回到智能扩展包页面重试。");
    }
}

@end
