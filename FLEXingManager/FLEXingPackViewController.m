//
//  FLEXingPackViewController.m
//  FLEXingManager — 智能扩展包总开关列表与导入预览
//

#import "FLEXingPackViewController.h"
#import "FLEXingDesignSystem.h"
#import "../Shared/FLEXingPackManager.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"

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
        if (hintApps > 0) [intelParts addObject:[NSString stringWithFormat:@"线索 %lu 条（%lu 个 App 案例）", (unsigned long)hintMethods, (unsigned long)hintApps]];
        if (ad > 0) [intelParts addObject:[NSString stringWithFormat:@"画像 %lu 类", (unsigned long)ad]];
        if (lfPats > 0) [intelParts addObject:[NSString stringWithFormat:@"流程跳过模式 %lu", (unsigned long)lfPats]];
        if (lfProfiles > 0) [intelParts addObject:[NSString stringWithFormat:@"流程画像 %lu 个 App 案例", (unsigned long)lfProfiles]];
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


#pragma mark - 扩展包列表页

@interface FLEXingPackViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) NSArray<NSDictionary<NSString *, id> *> *summaries;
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
    if (self.isViewLoaded) [self.tableView reloadData];
}

#pragma mark - Table

// 分区：0 导入入口；1 已安装（内置整合包由启动自动同步安装并开启）
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    return self.summaries.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"安装与导入";
    return @"已安装的扩展包";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"智能扩展包以「同类事件通用解法」提供跨 App 知识：广告关键元素画像、跨 App 复用模式（xapp-*）、参数类型特征与已验证方法线索。内置整合包的识别推理情报已编译为常驻基线，无需安装或开启即可参与推理；内置整合包会在管理 App 启动时自动安装并开启。这里只保留每个已安装扩展包的总开关，不设按 App 约束；纯知识/推理包不写入任何拦截规则，带规则物化的外部包写入隔离的 pack: 规则且绝不覆盖手动创建的规则。不内嵌第三方 dylib、不执行脚本、不含 VIP 破解。";
    }
    if (self.summaries.count == 0) {
        return @"尚未安装任何扩展包。可从上方从文件 / 剪贴板导入；内置整合包会在启动时自动安装并开启。";
    }
    return @"左侧开关切换已安装扩展包的总开关；知识对所有已授权注入的 App 通用，按真实类与方法签名命中复用，不按 App 单独约束。修改后注入侧自动热重载，无需重启手机（部分已缓存的方法 Hook 在下次打开目标 App 时完整生效）。";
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
        } else {
            cell.textLabel.text = @"从剪贴板导入扩展包…";
            cell.textLabel.textColor = FLEXingDSColorAccent();
            cell.detailTextLabel.text = @"粘贴明文扩展包 JSON（含 FLEXing.Pack/v1）";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
        return cell;
    }

    NSDictionary *s = self.summaries[(NSUInteger)indexPath.row];
    cell.textLabel.text = s[@"title"] ?: s[@"id"];
    BOOL on = [s[@"enabled"] boolValue];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ · %@\n%@\n%@",
                                 s[@"version"] ?: @"1.0.0",
                                 FLEXingPackCategoryLabel(s[@"category"]),
                                 FLEXingPackStatsLine(s),
                                 on ? @"已开启" : @"已关闭"];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = indexPath.row;
    [sw addTarget:self action:@selector(installedSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    // 已安装扩展包只保留总开关，不进入详情子页。
    if (indexPath.section == 0) {
        if (indexPath.row == 0) [self importFromFileTapped];
        else [self importFromPasteboardTapped];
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

    // 真正按 App 绑定作用域的集合（规则 / 网络规则 / 越狱与流程画像）与知识覆盖的 App 案例分开统计：
    // 知识全局通用，画像/线索覆盖的 App 只是参考来源，不是「生效目标 App」。
    NSMutableSet<NSString *> *boundBundles = [NSMutableSet set];
    NSMutableSet<NSString *> *coverageBundles = [NSMutableSet set];
    for (NSDictionary *r in pack[@"methodRules"] ?: @[]) {
        if ([r[@"bundleIdentifier"] isKindOfClass:NSString.class]) [boundBundles addObject:r[@"bundleIdentifier"]];
    }
    for (NSDictionary *r in pack[@"networkRules"] ?: @[]) {
        NSString *s = r[@"appScope"];
        if ([s isKindOfClass:NSString.class] && s.length > 0 && ![s isEqualToString:@"*"]) [boundBundles addObject:s];
    }
    for (NSArray *map in @[k[@"adClasses"] ?: @{}, k[@"launchClasses"] ?: @{}]) {
        if ([map isKindOfClass:NSDictionary.class]) {
            for (NSString *key in (NSDictionary *)map) if (![key isEqualToString:@"*"]) [coverageBundles addObject:key];
        }
    }
    for (NSString *key in jb[@"profiles"] ?: @{}) [boundBundles addObject:key];
    for (NSString *b in jb[@"autoBundles"] ?: @[]) [boundBundles addObject:b];
    NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : @{};
    NSDictionary *bh = [intel[@"bundleHints"] isKindOfClass:NSDictionary.class] ? intel[@"bundleHints"] : @{};
    for (NSString *b in bh) if (![b isEqualToString:@"*"]) [coverageBundles addObject:b];
    NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : @{};
    NSDictionary *lfProf = [lf[@"bundleProfiles"] isKindOfClass:NSDictionary.class] ? lf[@"bundleProfiles"] : @{};
    for (NSString *b in lfProf) if (![b isEqualToString:@"*"]) [boundBundles addObject:b];
    BOOL isInferencePack = (intel.count > 0);

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *summary = pack[@"summary"];
    if (summary.length > 0) [lines addObject:summary];
    [lines addObject:[NSString stringWithFormat:@"版本：v%@ · 分类：%@", pack[@"version"] ?: @"1.0.0", FLEXingPackCategoryLabel(pack[@"category"])]];
    if (intel.count > 0) {
        NSUInteger hintMethodsTotal = 0;
        for (NSDictionary *h in bh.allValues) hintMethodsTotal += [h[@"m"] count];
        [lines addObject:[NSString stringWithFormat:@"识别推理模型：selector 先验 %lu 条 · 方法模式 %lu 个 · 方法线索 %lu 条（来自 %lu 个 App 案例，全局复用）",
                          (unsigned long)[intel[@"selectorPriors"] count],
                          (unsigned long)[intel[@"methodPatterns"] count],
                          (unsigned long)hintMethodsTotal, (unsigned long)bh.count]];
        NSUInteger lfPats = [lf[@"patterns"] count], lfProfCount = lfProf.count;
        if (lfPats > 0 || lfProfCount > 0) {
            [lines addObject:[NSString stringWithFormat:@"启动流程跳过（launchFlow）：%lu 条定位模式 · %lu 个 App 精确 bundleProfiles", (unsigned long)lfPats, (unsigned long)lfProfCount]];
        }
    }
    [lines addObject:[NSString stringWithFormat:@"直接写入的方法规则 %lu 条 · 网络规则 %lu 条", (unsigned long)[pack[@"methodRules"] count], (unsigned long)[pack[@"networkRules"] count]]];
    [lines addObject:[NSString stringWithFormat:@"广告类画像 %lu · 开屏画像 %lu · SDK 分组 %lu", (unsigned long)adClasses, (unsigned long)launchClasses, (unsigned long)sdkGroups]];
    if (jb.count > 0) {
        NSString *jbLine = [NSString stringWithFormat:@"越狱模板 %lu 条 · 越狱路径画像 %lu 个 App 案例",
                            (unsigned long)tpl, (unsigned long)[jb[@"profiles"] count]];
        if ([jb[@"autoBundles"] count] > 0) {
            jbLine = [jbLine stringByAppendingFormat:@" · 自动绑定 %lu 个 App", (unsigned long)[jb[@"autoBundles"] count]];
        }
        [lines addObject:jbLine];
    }
    if (boundBundles.count > 0) {
        [lines addObject:[NSString stringWithFormat:@"规则/画像作用域绑定的目标 App：%lu 个", (unsigned long)boundBundles.count]];
    } else {
        [lines addObject:@"知识全局通用：不绑定任何 App（不按 App 限制生效）"];
    }
    if (coverageBundles.count > 0) {
        [lines addObject:[NSString stringWithFormat:@"画像/线索覆盖的 App 案例：%lu 个（仅作参考来源，不按 App 绑定）", (unsigned long)coverageBundles.count]];
    }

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
                @"本包为「推理 + 规则」整合包：开启后识别推理对所有已授权 App 生效；包内 %lu 条方法规则按其声明的类/方法签名与作用域落地，不设按 App 细粒度开关。",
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
            FLEXingShowNotice(@"安装完成", [NSString stringWithFormat:@"「%@」已安装，当前总开关为关闭状态。\n可在「导入导出 → 智能扩展包」中开启或关闭。", pack[@"title"]]);
        } else {
            FLEXingShowNotice(@"安装失败", iErr.localizedDescription ?: @"写入扩展包失败。");
        }
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:isInferencePack ? @"安装并开启识别增强" : @"安装并启用" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSError *iErr = nil;
        NSString *pid = [[FLEXingPackManager sharedManager] installPackData:data enableImmediately:YES error:&iErr];
        if (pid) {
            if (onInstalled) onInstalled(pid);
            FLEXingShowNotice(@"已安装并启用", [NSString stringWithFormat:@"「%@」已启用。\n请确保目标 App 已授权注入；已打开的目标 App 重启后规则与 Hook 最完整。", pack[@"title"]]);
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
