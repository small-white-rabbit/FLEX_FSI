//
//  FLEXingDataViewController.m
//  FLEXingManager
//

#import "FLEXingDataViewController.h"
#import "FLEXingDesignSystem.h"
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingImportPreviewViewController.h"
#import "FLEXingRuleExportViewController.h"
#import "FLEXingRuleExporter.h"
#import "FLEXingNetworkRuleListViewController.h"
#import "FLEXingNetworkMatchTestViewController.h"
#import "FLEXingSubscriptionViewController.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#import "../Shared/FLEXingShareInbox.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingNavigationController.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"

/// 把 App 名转成可安全用于文件名的片段：去掉路径分隔符与非法字符，保留中文。
/// 全部导出不使用它，文件名保持 FLEXingRules-日期.json 不变。
static NSString *FLEXingExportFileSlug(NSString *appName, NSString *bundleID) {
    NSString *raw = appName.length > 0 ? appName : (bundleID.length > 0 ? bundleID : @"App");
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t "];
    NSString *slug = [[raw componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    while ([slug containsString:@"--"]) {
        slug = [slug stringByReplacingOccurrencesOfString:@"--" withString:@"-"];
    }
    slug = [slug stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-."]];
    if (slug.length > 40) slug = [slug substringToIndex:40];
    return slug.length > 0 ? slug : @"App";
}

@interface FLEXingDataViewController () <UIDocumentPickerDelegate>
@property (nonatomic, assign) BOOL networkImportPicker;
/// 0 = 方法规则分页，1 = 网络规则分页（订阅管理独立在页面顶部，不随分页切换）。
@property (nonatomic, assign) NSInteger displayMode;
@property (nonatomic, strong) UISegmentedControl *modeControl;
- (void)openShareInboxTapped;
- (void)importShareInboxItemAtPath:(NSString *)path;
- (void)applyDisplayMode:(NSInteger)mode;
- (void)modeControlChanged:(UISegmentedControl *)sender;
- (void)routeImportedPayload:(NSData *)payload
                     rawData:(NSData *)rawData
                  sourceName:(NSString *)sourceName
             fallbackToNetwork:(BOOL)fallbackToNetwork;
@end

/// 外部导入文件的内容类型（用于「用 FLEXing 打开」/ 文件选择器自动识别）。
typedef NS_ENUM(NSInteger, FLEXingExternalImportKind) {
    FLEXingExternalImportKindUnknown = 0,
    FLEXingExternalImportKindMethodRules = 1,   // 方法规则 JSON / Flex3 patches.plist
    FLEXingExternalImportKindNetworkRules = 2,  // 网络规则 / 订阅导出 JSON / 文本规则
};

/// 判断一份已解压数据是方法规则还是网络规则 / 订阅：
///   · 方法规则：JSON 数组 / 单对象 / {"rules":[...]}，对象带 bundleIdentifier / ruleUUID /
///     className+selector / typeEncoding 等字段；或 Flex3 patches.plist（非 JSON）。
///   · 网络规则：FLEXing 网络规则/订阅导出 JSON、sing-box JSON、Loon/Surge/Clash/AdGuard/
///     hosts/Dnsmasq 等文本规则。
static FLEXingExternalImportKind FLEXingClassifyImportedPayload(NSData *payload) {
    if (payload.length == 0) return FLEXingExternalImportKindUnknown;

    id json = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
    if (json) {
        NSArray *candidates = nil;
        if ([json isKindOfClass:NSArray.class]) {
            candidates = json;
        } else if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            candidates = [dict[@"rules"] isKindOfClass:NSArray.class] ? dict[@"rules"] : @[dict];
        }
        for (id item in candidates ?: @[]) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *dict = item;
            if (dict[@"bundleIdentifier"] != nil || dict[@"ruleUUID"] != nil ||
                dict[@"typeEncoding"] != nil ||
                (dict[@"className"] != nil && dict[@"selector"] != nil)) {
                return FLEXingExternalImportKindMethodRules;
            }
        }
        if (FLEXingNetworkRulesFromJSONObject(json).count > 0 ||
            [FLEXingNetworkRuleStore subscriptionsFromJSONObject:json].count > 0) {
            return FLEXingExternalImportKindNetworkRules;
        }
        if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            if ([dict[@"networkRules"] isKindOfClass:NSArray.class] ||
                [dict[@"localRules"] isKindOfClass:NSArray.class] ||
                [dict[@"subscriptions"] isKindOfClass:NSArray.class] ||
                [dict[@"appOverrides"] isKindOfClass:NSDictionary.class]) {
                return FLEXingExternalImportKindNetworkRules;
            }
        }
    }

    // 非 JSON（或 JSON 解析失败）：先试 Flex3 patches.plist，再试网络规则文本。
    NSUInteger flex3Skipped = 0;
    if ([FLEXingRuleStore rulesFromFlex3PlistData:payload skipped:&flex3Skipped].count > 0) {
        return FLEXingExternalImportKindMethodRules;
    }
    NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
    if (!text) {
        NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        text = [[NSString alloc] initWithData:payload encoding:gb];
    }
    if (text.length > 0 && FLEXingNetworkRulesFromText(text, NULL).count > 0) {
        return FLEXingExternalImportKindNetworkRules;
    }
    return FLEXingExternalImportKindUnknown;
}

@implementation FLEXingDataViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = @"导入导出";
    self.view.backgroundColor = FLEXingDSColorBackground();
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    // 副标题允许两行：默认 44pt 行高会把第二行裁掉并压到下一行上。
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;

    self.refreshControl = [[UIRefreshControl alloc] init];
    [self.refreshControl addTarget:self action:@selector(pullToRefresh) forControlEvents:UIControlEventValueChanged];

    self.displayMode = 0;
    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"方法规则", @"网络规则"]];
    self.modeControl.selectedSegmentIndex = 0;
    [self.modeControl addTarget:self action:@selector(modeControlChanged:)
               forControlEvents:UIControlEventValueChanged];

    // 注入侧（FLEX 面板）或订阅更新写入网络规则后，本页的数量摘要自动刷新。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(networkStoreDidChange:)
                                                 name:FLEXingNetworkRuleStoreDidChangeNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)networkStoreDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadData]; });
        return;
    }
    [self reloadData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadData];
}

- (void)pullToRefresh {
    [self reloadData];
    [self.refreshControl endRefreshing];
}

- (void)reloadData {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    [[FLEXingNetworkRuleStore sharedStore] reloadFromDisk];
    [self.tableView reloadData];
}

#pragma mark - 功能入口（网络规则 / 订阅管理）

- (void)openNetworkRules {
    FLEXingNetworkRuleListViewController *list =
        [[FLEXingNetworkRuleListViewController alloc] initWithSubscriptionFilterID:nil];
    [self.navigationController pushViewController:list animated:YES];
}

- (void)openNetworkMatchTest {
    FLEXingNetworkMatchTestViewController *test = [FLEXingNetworkMatchTestViewController new];
    [self.navigationController pushViewController:test animated:YES];
}

- (void)openSubscriptions {
    FLEXingSubscriptionViewController *subscriptions = [[FLEXingSubscriptionViewController alloc] init];
    [self.navigationController pushViewController:subscriptions animated:YES];
}

- (void)handleRoute:(NSString *)route {
    NSString *normalized = [route isKindOfClass:NSString.class] ? route.lowercaseString : @"";
    // flexing://import：分享扩展保存后唤起管理端，直接接住最新分享文件进导入预览。
    if (normalized.length == 0 || [normalized isEqualToString:@"import"] || [normalized isEqualToString:@"share"]) {
        [self autoImportNewestShareInboxItemIfNeeded];
        return;
    }
    if ([normalized isEqualToString:@"subscriptions"]) {
        [self openSubscriptions];
    } else if ([normalized isEqualToString:@"test"]) {
        [self applyDisplayMode:1];
        [self openNetworkMatchTest];
    } else if (normalized.length > 0) {
        [self applyDisplayMode:1];
        [self openNetworkRules];
    }
}

#pragma mark - 分页（方法规则 / 网络规则）

/// 切换分页：0 = 方法规则，1 = 网络规则。只切换本页表格数据源，不涉及其它页面。
- (void)applyDisplayMode:(NSInteger)mode {
    NSInteger normalized = (mode == 1) ? 1 : 0;
    if (self.displayMode == normalized) return;
    self.displayMode = normalized;
    if (self.modeControl) self.modeControl.selectedSegmentIndex = normalized;
    if (self.isViewLoaded) [self.tableView reloadData];
}

- (void)modeControlChanged:(UISegmentedControl *)sender {
    NSInteger mode = sender.selectedSegmentIndex == 1 ? 1 : 0;
    if (mode == self.displayMode) return;
    self.displayMode = mode;
    [self.tableView reloadData];
    // 两个分页行数不同，切换后回到顶部，避免停留在旧分页的滚动位置。
    CGFloat top = -self.tableView.adjustedContentInset.top;
    [self.tableView setContentOffset:CGPointMake(0, top) animated:NO];
}

#pragma mark - Import / Export

- (void)importFromPasteboardTapped {
    NSString *text = UIPasteboard.generalPasteboard.string;
    if (text.length == 0) {
        [self showAlert:@"剪贴板为空" message:@"先复制规则 JSON（数组或 {\"rules\": [...]}）再试。"];
        return;
    }
    [self importJSONData:[text dataUsingEncoding:NSUTF8StringEncoding] sourceName:@"剪贴板"];
}

- (void)importFromFileTapped {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.json", @"public.text", @"public.data"]
                       inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL isNetwork = self.networkImportPicker;
    self.networkImportPicker = NO;

    BOOL accessing = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (accessing) [url stopAccessingSecurityScopedResource];

    if (!data) {
        [self showAlert:@"读取失败" message:@"无法读取所选文件。"];
        return;
    }
    // 自动识别内容类型：选错入口（例如在方法规则分页选了网络规则文件）也能正确导入。
    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(data, &gunzipError);
    if (!payload) {
        [self showAlert:@"解压失败" message:gunzipError.localizedDescription ?: @"压缩文件损坏。"];
        return;
    }
    [self routeImportedPayload:payload
                       rawData:data
                    sourceName:url.lastPathComponent ?: @"文件"
               fallbackToNetwork:isNetwork];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.networkImportPicker = NO;
    // 用户取消，无需提示。
}

#pragma mark - 网络规则 / 订阅导入导出

- (void)networkImportFromPasteboardTapped {
    NSString *text = UIPasteboard.generalPasteboard.string;
    if (text.length == 0) {
        [self showAlert:@"剪贴板为空"
                 message:@"先复制 Loon / Surge / Shadowrocket / Quantumult X / Clash / AdGuard / hosts / sing-box 规则文本，或网络规则 JSON / 订阅配置再试。"];
        return;
    }
    [self importNetworkText:text sourceName:@"剪贴板"];
}

- (void)networkImportFromFileTapped {
    self.networkImportPicker = YES;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initWithDocumentTypes:@[@"public.json", @"public.text", @"public.data", @"public.plain-text"]
                       inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)importNetworkData:(NSData *)data sourceName:(NSString *)sourceName {
    if (data.length >= 4) {
        const uint8_t *magic = (const uint8_t *)data.bytes;
        if (magic[0] == 0x28 && magic[1] == 0xB5 && magic[2] == 0x2F && magic[3] == 0xFD) {
            [self showAlert:@"暂不支持 MRS 文件"
                     message:@"该文件是 Clash / Mihomo 的 .mrs（zstd 压缩二进制）规则集，当前无法直接解压导入。\n\n请改用同一份规则的 YAML / Classical 文本版本导入，或把远程 URL 添加为订阅源（会自动下载并解析文本格式）。"];
            return;
        }
    }
    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(data, &gunzipError);
    if (!payload) {
        [self showAlert:@"解压失败" message:gunzipError.localizedDescription ?: @"压缩文件损坏。"];
        return;
    }
    NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
    if (!text) {
        NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        text = [[NSString alloc] initWithData:payload encoding:gb];
    }
    if (text.length == 0) {
        [self showAlert:@"读取失败" message:@"无法识别文件编码。"];
        return;
    }
    [self importNetworkText:text sourceName:sourceName];
}

- (void)importNetworkText:(NSString *)text sourceName:(NSString *)sourceName {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed hasPrefix:@"\uFEFF"]) trimmed = [trimmed substringFromIndex:1];
    if (trimmed.length == 0) {
        [self showAlert:@"内容为空" message:@"没有可导入的内容。"];
        return;
    }

    id json = nil;
    unichar first = [trimmed characterAtIndex:0];
    if (first == '{' || first == '[') {
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        if (data) json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    }

    NSArray<FLEXingNetworkRule *> *rules = @[];
    NSArray<FLEXingNetworkSubscription *> *subs = @[];
    if (json) {
        if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = json;
            BOOL isSingleSubscription = dict[@"url"] != nil && dict[@"pattern"] == nil &&
                dict[@"type"] == nil && dict[@"subscriptions"] == nil;
            if (isSingleSubscription) {
                subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:@[dict]];
            } else {
                if ([dict[@"subscriptions"] isKindOfClass:NSArray.class]) {
                    subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:dict];
                }
                if ([dict[@"networkRules"] isKindOfClass:NSArray.class] ||
                    [dict[@"localRules"] isKindOfClass:NSArray.class] ||
                    [dict[@"rules"] isKindOfClass:NSArray.class] ||
                    dict[@"pattern"] != nil || dict[@"type"] != nil) {
                    rules = FLEXingNetworkRulesFromJSONObject(dict);
                }
            }
        } else if ([json isKindOfClass:NSArray.class]) {
            NSMutableArray *ruleItems = [NSMutableArray array];
            NSMutableArray *subItems = [NSMutableArray array];
            for (id item in (NSArray *)json) {
                if ([item isKindOfClass:NSDictionary.class]) {
                    NSDictionary *d = item;
                    BOOL looksLikeSubscription = d[@"url"] != nil && d[@"pattern"] == nil && d[@"type"] == nil;
                    if (looksLikeSubscription) [subItems addObject:d];
                    else [ruleItems addObject:d];
                }
            }
            if (ruleItems.count > 0) rules = FLEXingNetworkRulesFromJSONObject(ruleItems);
            if (subItems.count > 0) subs = [FLEXingNetworkRuleStore subscriptionsFromJSONObject:subItems];
        }
        if (rules.count == 0 && subs.count == 0) {
            NSString *parseError = nil;
            rules = FLEXingNetworkRulesFromText(trimmed, &parseError);
        }
    } else {
        rules = FLEXingNetworkRulesFromText(trimmed, nil);
    }

    if (rules.count == 0 && subs.count == 0) {
        [self showAlert:@"解析失败"
                 message:@"未识别到网络规则或订阅配置。支持：Loon / Surge / Shadowrocket 模块与规则集（DOMAIN / DOMAIN-SUFFIX / DOMAIN-KEYWORD / IP-CIDR / URL-REGEX）、Quantumult X、Clash YAML、AdGuard、hosts（含 RouterOS AdList）、Dnsmasq / SmartDNS / mosDNS / geosite 文本、sing-box JSON，以及网络规则 / 订阅导出 JSON。"];
        return;
    }

    // 统计新增 / 去重合并数量，便于确认后再写入
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSMutableSet<NSString *> *existingKeys = [NSMutableSet set];
    for (FLEXingNetworkRule *r in [store localRules]) [existingKeys addObject:[r dedupeKey]];
    NSUInteger newRules = 0, dupRules = 0;
    for (FLEXingNetworkRule *r in rules) {
        if ([existingKeys containsObject:[r dedupeKey]]) dupRules++;
        else { newRules++; [existingKeys addObject:[r dedupeKey]]; }
    }
    NSMutableSet<NSString *> *existingURLs = [NSMutableSet set];
    for (FLEXingNetworkSubscription *s in [store subscriptions]) {
        if (s.urlString.length > 0) [existingURLs addObject:s.urlString];
    }
    NSUInteger newSubs = 0, mergedSubs = 0;
    for (FLEXingNetworkSubscription *s in subs) {
        if ([existingURLs containsObject:s.urlString]) mergedSubs++;
        else { newSubs++; [existingURLs addObject:s.urlString]; }
    }

    NSString *title = [NSString stringWithFormat:@"导入自 %@", sourceName];
    NSString *message = [NSString stringWithFormat:@"网络规则 %lu 条（新增 %lu · 合并/去重 %lu）\n订阅源 %lu 个（新增 %lu · 按 URL 合并 %lu）\n\n导入后会按规则去重键合并，保留既有本地规则的 UUID 与启停状态；订阅按 URL 去重合并。",
                         (unsigned long)rules.count, (unsigned long)newRules, (unsigned long)dupRules,
                         (unsigned long)subs.count, (unsigned long)newSubs, (unsigned long)mergedSubs];
    __weak typeof(self) weakSelf = self;
    FLEXingShowConfirm(title, message, @"导入", @"取消", NO, ^{
        FLEXingDataViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        FLEXingNetworkRuleStore *s = [FLEXingNetworkRuleStore sharedStore];
        NSDictionary *ruleResult = [s mergeLocalRules:rules];
        NSDictionary *subResult = [s mergeSubscriptions:subs];
        [strongSelf reloadData];
        FLEXingShowNotice(@"导入完成",
            [NSString stringWithFormat:@"本地规则：新增 %@ 条，合并 %@ 条，跳过 %@ 条\n订阅源：新增 %@ 个，合并 %@ 个。",
             ruleResult[@"added"] ?: @0, ruleResult[@"updated"] ?: @0, ruleResult[@"skipped"] ?: @0,
             subResult[@"added"] ?: @0, subResult[@"updated"] ?: @0]);
    });
}

- (void)exportNetworkRulesAsFile {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSDictionary *bundle = [store exportBundleDictionary];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:bundle options:0 error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *fileName = [NSString stringWithFormat:@"FLEXingNetworkRules-%@.json", stamp];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    if (![data writeToFile:path atomically:YES]) {
        [self showAlert:@"导出失败" message:@"无法写入临时文件。"];
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    FLEXingPresentShareMenu(self, self.view, @[fileURL], nil, @"导出网络规则与订阅", ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

- (void)copyNetworkJSONToPasteboard {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSDictionary *bundle = [store exportBundleDictionary];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:bundle options:0 error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    UIPasteboard.generalPasteboard.string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSUInteger localCount = [[store localRules] count];
    NSUInteger subCount = [[store subscriptions] count];
    [self showAlert:@"已复制到剪贴板"
             message:[NSString stringWithFormat:@"已导出 %lu 条本地网络规则与 %lu 个订阅源，可粘贴保存或分享。",
                      (unsigned long)localCount, (unsigned long)subCount]];
}

/// 「用 FLEXing 打开」：系统把文件送进本 App（通常是容器的 Documents/Inbox），
/// 读取后按内容自动识别方法规则 / 网络规则（含订阅与文本规则），切到对应分页并走对应导入链路。
- (void)importExternalFileAtURL:(NSURL *)url {
    if (!url.isFileURL) return;
    // Inbox 兜底扫描与 openURL 回调可能同时命中同一个文件，先处理的会把它删掉；
    // 文件已不存在时静默返回，不再弹「读取失败」。
    if (!FLEXingPathExists(url.path)) return;

    BOOL accessing = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (accessing) [url stopAccessingSecurityScopedResource];

    NSString *sourceName = url.lastPathComponent ?: @"文件";
    if (!data) {
        FLEXingTraceLaunch(@"manager.importfile.read-failed", url.path ?: @"");
        [self showAlert:@"读取失败"
                 message:[NSString stringWithFormat:@"无法读取「%@」。", sourceName]];
        return;
    }
    FLEXingTraceLaunch(@"manager.importfile.received",
                       [NSString stringWithFormat:@"name=%@ bytes=%lu",
                        sourceName, (unsigned long)data.length]);
    // Inbox 里的文件读完即清理，避免下次回前台被兜底扫描重复导入。
    if ([url.path rangeOfString:@"/Documents/Inbox/"].location != NSNotFound) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    }

    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(data, &gunzipError);
    if (!payload) {
        [self showAlert:@"解压失败" message:gunzipError.localizedDescription ?: @"压缩文件损坏。"];
        return;
    }
    [self routeImportedPayload:payload rawData:data sourceName:sourceName fallbackToNetwork:NO];
}

/// 自动识别后的统一分流：方法规则 → 方法规则分页 + JSON/Flex3 导入；
/// 网络规则 / 订阅 → 网络规则分页 + 网络规则导入；无法识别时按调用方原分页兜底。
- (void)routeImportedPayload:(NSData *)payload
                     rawData:(NSData *)rawData
                  sourceName:(NSString *)sourceName
           fallbackToNetwork:(BOOL)fallbackToNetwork {
    FLEXingExternalImportKind kind = FLEXingClassifyImportedPayload(payload);
    FLEXingTraceLaunch(@"manager.importfile.classified",
                       [NSString stringWithFormat:@"name=%@ kind=%ld fallbackNetwork=%@",
                        sourceName ?: @"", (long)kind, fallbackToNetwork ? @"YES" : @"NO"]);

    BOOL network = (kind == FLEXingExternalImportKindNetworkRules) ||
                   (kind == FLEXingExternalImportKindUnknown && fallbackToNetwork);
    if (kind == FLEXingExternalImportKindUnknown && !fallbackToNetwork) {
        [self showAlert:@"无法识别的文件"
                 message:[NSString stringWithFormat:
                          @"「%@」既不是 FLEXing 方法规则 JSON / Flex3 patches.plist，也不是可识别的网络规则或订阅配置。\n\n支持：FLEXing 导出的方法规则 JSON（数组 / {\"rules\":[...]}）、Flex3 patches.plist、FLEXing 网络规则与订阅导出 JSON，以及 Loon / Surge / Clash / AdGuard / hosts / sing-box 等规则文本。",
                          sourceName ?: @"文件"]];
        return;
    }
    [self applyDisplayMode:network ? 1 : 0];
    [self reloadData];
    if (network) {
        [self importNetworkData:rawData sourceName:sourceName];
    } else {
        [self importJSONData:rawData sourceName:sourceName];
    }
}

- (void)importJSONData:(NSData *)data sourceName:(NSString *)sourceName {
    // 导出文件可能是 gzip（.json.gz）：按魔数自动识别并解压；不是 gzip 原样返回。
    NSError *gunzipError = nil;
    NSData *payload = FLEXingGunzipIfNeeded(data, &gunzipError);
    if (!payload) {
        [self showAlert:@"解压失败" message:gunzipError.localizedDescription ?: @"压缩文件损坏。"];
        return;
    }
    data = payload;

    NSError *error = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (!json) {
        // 不是 JSON 时尝试按 Flex3 patches.plist 解析（同一个导入入口）。
        NSUInteger flex3Skipped = 0;
        NSArray<FLEXingRule *> *flex3Rules =
            [FLEXingRuleStore rulesFromFlex3PlistData:data skipped:&flex3Skipped];
        if (flex3Rules.count > 0) {
            FLEXingImportPreviewViewController *preview =
                [[FLEXingImportPreviewViewController alloc] initWithRules:flex3Rules
                                                               sourceName:@"Flex3 补丁"
                                                             skippedCount:flex3Skipped];
            [self.navigationController pushViewController:preview animated:YES];
            return;
        }
        [self showAlert:@"解析失败"
                 message:@"内容既不是规则 JSON，也不是 Flex3 patches.plist。"];
        return;
    }

    NSArray *rawRules = nil;
    if ([json isKindOfClass:NSArray.class]) {
        rawRules = json;
    } else if ([json isKindOfClass:NSDictionary.class] && [json[@"rules"] isKindOfClass:NSArray.class]) {
        rawRules = json[@"rules"];
    } else if ([json isKindOfClass:NSDictionary.class]) {
        rawRules = @[json];
    }

    if (!rawRules) {
        [self showAlert:@"格式不支持" message:@"需要规则数组、单个规则对象，或 {\"rules\": [...]}。"];
        return;
    }

    NSMutableArray<FLEXingRule *> *imported = [NSMutableArray array];
    NSUInteger skipped = 0;
    for (id item in rawRules) {
        if (![item isKindOfClass:NSDictionary.class]) {
            skipped++;
            continue;
        }
        FLEXingRule *rule = [FLEXingRule fromDictionary:item];
        if (!rule || rule.bundleIdentifier.length == 0) {
            skipped++;
            continue;
        }
        rule.source = FLEXingRuleSourceLocal;
        // 导入的规则一律作为本地规则，清掉可能随导出文件带回来的订阅归属。
        rule.subscriptionID = nil;
        rule.subscriptionName = nil;
        [imported addObject:rule];
    }

    if (imported.count == 0) {
        [self showAlert:@"没有可导入的规则"
                 message:[NSString stringWithFormat:@"%@ 中没有包含 bundleIdentifier 的规则（跳过 %lu 条）。",
                          sourceName, (unsigned long)skipped]];
        return;
    }

    // 先进入预览页逐条确认，再由预览页统一合并写入，避免导入即覆盖。
    FLEXingImportPreviewViewController *preview =
        [[FLEXingImportPreviewViewController alloc] initWithRules:imported
                                                       sourceName:sourceName
                                                     skippedCount:skipped];
    [self.navigationController pushViewController:preview animated:YES];
}

/// 把给定规则序列化为导出用 JSON（顶层数组，紧凑字段 + 不缩进，与导入端完全一致）；空数组返回 nil。
- (NSData *)exportJSONDataForRules:(NSArray<FLEXingRule *> *)rules error:(NSError **)outError {
    return FLEXingRuleExportJSONData(rules, outError);
}

/// 点击「导出本地规则」：先弹出范围选择页。
/// 默认「全部本地规则」；切到「仅指定 App」后可勾选一个或多个 App，只导出所选范围。
- (void)exportRulesAsFile {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (rules.count == 0) {
        [self showAlert:@"没有规则" message:@"当前没有可导出的本地规则。"];
        return;
    }

    FLEXingRuleExportViewController *picker =
        [[FLEXingRuleExportViewController alloc] initWithLocalRules:rules];
    __weak typeof(self) weakSelf = self;
    picker.onExport = ^(NSArray<NSString *> * _Nullable bundleIDs,
                        NSString * _Nullable appName,
                        NSInteger count,
                        BOOL gzipCompressed) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // 先收起选择页，再由本页调起分享面板，避免从正在 dismiss 的控制器上 present。
        [strongSelf dismissViewControllerAnimated:YES completion:^{
            [strongSelf exportRulesWithBundleIDs:bundleIDs
                                          appName:appName
                                   gzipCompressed:gzipCompressed];
        }];
    };

    UINavigationController *navigation =
        [[FLEXingNavigationController alloc] initWithRootViewController:picker];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

/// bundleIDs == nil 表示导出全部（空串是「未知应用」分组，仍属于指定范围）。
/// 重新读磁盘取最新规则，按范围过滤后生成 JSON 文件并调起系统分享。
/// gzipCompressed = YES 时输出 .json.gz（导入端按魔数自动解压）。
- (void)exportRulesWithBundleIDs:(nullable NSArray<NSString *> *)bundleIDs
                         appName:(nullable NSString *)appName
                  gzipCompressed:(BOOL)gzipCompressed {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *allRules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    NSArray<FLEXingRule *> *rules = allRules;
    if (bundleIDs) {
        NSSet<NSString *> *wanted = [NSSet setWithArray:bundleIDs];
        NSMutableArray<FLEXingRule *> *filtered = [NSMutableArray array];
        for (FLEXingRule *rule in allRules) {
            if ([wanted containsObject:(rule.bundleIdentifier ?: @"")]) [filtered addObject:rule];
        }
        rules = filtered; // 保持原有顺序，导出的 JSON 可原样再导入
        if (rules.count == 0) {
            [self showAlert:@"没有可导出的规则" message:@"所选 App 当前没有本地规则。"];
            return;
        }
    }

    NSError *error = nil;
    NSData *data = [self exportJSONDataForRules:rules error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    NSString *fileExtension = @"json";
    if (gzipCompressed) {
        NSData *compressed = FLEXingGzipCompress(data);
        if (!compressed) {
            [self showAlert:@"导出失败" message:@"gzip 压缩失败，请关闭压缩后重试。"];
            return;
        }
        data = compressed;
        fileExtension = @"json.gz";
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMdd-HHmm";
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *fileName;
    if (!bundleIDs) {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%@.%@", stamp, fileExtension];
    } else if (bundleIDs.count == 1) {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%@-%@.%@",
                    FLEXingExportFileSlug(appName, bundleIDs.firstObject), stamp, fileExtension];
    } else {
        fileName = [NSString stringWithFormat:@"FLEXingRules-%lu个应用-%@.%@",
                    (unsigned long)bundleIDs.count, stamp, fileExtension];
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];

    if (![data writeToFile:path atomically:YES]) {
        [self showAlert:@"导出失败" message:@"无法写入临时文件。"];
        return;
    }

    NSURL *fileURL = [NSURL fileURLWithPath:path];
    // 统一走分享出口：系统面板（微信 / QQ / AirDrop）+「存储到文件」+ 取消，
    // 系统面板那一层（尤其「更多」）在本机上不稳，所以必须留一条不经过它的通道。
    FLEXingPresentShareMenu(self, self.view, @[fileURL], nil, @"导出本地规则", ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

- (void)copyRulesToPasteboard {
    [[FLEXingRuleStore sharedStore] reloadFromDisk];
    NSArray<FLEXingRule *> *rules = [[FLEXingRuleStore sharedStore] allLocalRules] ?: @[];
    if (rules.count == 0) {
        [self showAlert:@"没有规则" message:@"当前没有可导出的本地规则。"];
        return;
    }
    NSError *error = nil;
    NSData *data = [self exportJSONDataForRules:rules error:&error];
    if (!data) {
        [self showAlert:@"导出失败" message:error.localizedDescription ?: @"序列化失败。"];
        return;
    }
    UIPasteboard.generalPasteboard.string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [self showAlert:@"已复制到剪贴板"
             message:[NSString stringWithFormat:@"已导出 %lu 条本地规则，可粘贴保存或分享。",
                      (unsigned long)rules.count]];
}

#pragma mark - Table

/// 两个分区：section 0 是独立的「订阅管理」入口；section 1 是随分页切换的导入导出操作列表。
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return nil;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section != 1) return nil;
    if (!self.modeControl) {
        self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"方法规则", @"网络规则"]];
        [self.modeControl addTarget:self action:@selector(modeControlChanged:)
                   forControlEvents:UIControlEventValueChanged];
    }
    self.modeControl.selectedSegmentIndex = self.displayMode == 1 ? 1 : 0;

    CGFloat width = CGRectGetWidth(tableView.bounds);
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, 48.0)];
    container.backgroundColor = UIColor.clearColor;
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    CGFloat inset = 20.0;
    self.modeControl.frame = CGRectMake(inset, 8.0, MAX(0.0, width - inset * 2.0), 32.0);
    self.modeControl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [container addSubview:self.modeControl];
    return container;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return section == 1 ? 48.0 : 20.0;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return nil;
    if (self.displayMode == 1) {
        return @"网络规则与方法 Hook 规则完全独立；订阅管理已单独放在本页顶部入口。网络规则分页集中管理：网络规则管理（新增 / 编辑 / 启停 / 删除）、网络规则匹配测试与导入导出。支持导入 Loon / Surge / Shadowrocket 模块与规则集（DOMAIN / DOMAIN-SUFFIX / DOMAIN-KEYWORD / IP-CIDR / URL-REGEX）、Quantumult X、Clash YAML、AdGuard、hosts（含 RouterOS AdList）、Dnsmasq / SmartDNS / mosDNS / geosite 文本、sing-box JSON、网络规则 JSON 与订阅配置；订阅按 URL 去重合并，规则按去重键合并并保留本地已有启停。在目标 App 的 FLEX 面板「FlexPatch — 网络规则」里探测并添加的规则也会同步到本页。导出为统一 JSON 包（本地规则 + 订阅源及规则），可再次导入。";
    }
    return @"导入会先进入预览页，可逐条勾选后再写入；同 UUID 或同目标规则自动合并去重，并保留本地的启停与置顶状态。导出默认包含全部本地规则，也可多选指定 App 只导出它们的规则；导出为紧凑 JSON（省掉默认字段，导入端自动补齐，与原规则读回一致），也可在导出页开启 gzip 压缩（.json.gz，体积约 1/10，导入时自动解压）。导出后可选「系统分享面板」或「存储到文件」，系统面板点「更多」若在本机闪退，请改用「存储到文件」。其它 App 分享进来的内容会先落在「分享收件箱」。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    return self.displayMode == 1 ? 6 : 5;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DataCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"DataCell"];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.textColor = UIColor.systemBlueColor;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.numberOfLines = 2;
    cell.textLabel.numberOfLines = 1;
    cell.detailTextLabel.text = nil;

    if (indexPath.section == 0) {
        NSUInteger subCount = [[[FLEXingNetworkRuleStore sharedStore] subscriptions] count];
        cell.textLabel.text = @"订阅管理";
        cell.detailTextLabel.text = [NSString stringWithFormat:
            @"订阅源 %lu 个 · 手动 / 到期自动更新 · 失败保留旧规则", (unsigned long)subCount];
        return cell;
    }

    if (self.displayMode == 1) {
        if (indexPath.row == 0) {
            FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
            NSUInteger localCount = [[store localRules] count];
            cell.textLabel.text = @"网络规则管理";
            cell.detailTextLabel.text = [NSString stringWithFormat:
                @"本地规则 %lu 条 · 新增 / 编辑 / 启停 / 删除",
                (unsigned long)localCount];
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"网络规则匹配测试";
            cell.detailTextLabel.text = @"按优先级 / 动作 / 类型精确度测试域名或 URL 的命中结果";
        } else if (indexPath.row == 2) {
            cell.textLabel.text = @"从剪贴板导入网络规则 / 订阅";
            cell.detailTextLabel.text = @"QX / Surge 规则、hosts、规则 JSON 与订阅配置";
        } else if (indexPath.row == 3) {
            cell.textLabel.text = @"从文件导入网络规则 / 订阅";
            cell.detailTextLabel.text = @"选择 .list / .txt / .json / .json.gz 文件";
        } else if (indexPath.row == 4) {
            cell.textLabel.text = @"导出网络规则与订阅（文件）";
            cell.detailTextLabel.text = @"导出本地网络规则 + 订阅源及规则为统一 JSON";
        } else {
            cell.textLabel.text = @"复制网络规则 JSON 到剪贴板";
            cell.detailTextLabel.text = @"复制统一导出包，适合直接粘贴保存或分享";
        }
        return cell;
    }

    if (indexPath.row == 0) {
        cell.textLabel.text = @"从剪贴板导入规则";
        cell.detailTextLabel.text = @"支持规则 JSON，也支持 Flex3 patches.plist 文本";
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"从文件导入规则";
        cell.detailTextLabel.text = @"选择 .json / .json.gz / .plist 规则文件";
    } else if (indexPath.row == 2) {
        cell.textLabel.text = @"导出本地规则（文件）";
        cell.detailTextLabel.text = @"默认导出全部，也可多选指定 App；可选 gzip 压缩";
    } else if (indexPath.row == 3) {
        cell.textLabel.text = @"复制规则 JSON 到剪贴板";
        cell.detailTextLabel.text = @"复制全部本地规则，适合直接粘贴到聊天或文本编辑";
    } else {
        NSUInteger inboxCount = FLEXingShareInboxItemCount();
        cell.textLabel.text = inboxCount > 0
            ? [NSString stringWithFormat:@"分享收件箱（%lu 个文件）", (unsigned long)inboxCount]
            : @"分享收件箱";
        cell.detailTextLabel.text = inboxCount > 0
            ? @"点开选择文件，逐条预览后导入"
            : @"其它 App 里「分享 → 更多 → 分享到 FLEXing」的内容会出现在这里";
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 0) {
        [self openSubscriptions];
        return;
    }

    if (self.displayMode == 1) {
        if (indexPath.row == 0) [self openNetworkRules];
        else if (indexPath.row == 1) [self openNetworkMatchTest];
        else if (indexPath.row == 2) [self networkImportFromPasteboardTapped];
        else if (indexPath.row == 3) [self networkImportFromFileTapped];
        else if (indexPath.row == 4) [self exportNetworkRulesAsFile];
        else [self copyNetworkJSONToPasteboard];
        return;
    }

    if (indexPath.row == 0) [self importFromPasteboardTapped];
    else if (indexPath.row == 1) [self importFromFileTapped];
    else if (indexPath.row == 2) [self exportRulesAsFile];
    else if (indexPath.row == 3) [self copyRulesToPasteboard];
    else [self openShareInboxTapped];
}

#pragma mark - 分享收件箱（分享扩展写入）

- (void)openShareInboxTapped {
    NSArray<NSDictionary *> *items = FLEXingShareInboxItems();
    if (items.count == 0) {
        FLEXingShowNotice(@"分享收件箱是空的",
                          @"在相册 / 文件 / 其它 App 里点「分享」→「更多」→「分享到 FLEXing」，"
                          @"内容就会存到这里，再从这里逐条导入。");
        return;
    }

    NSString *title = [NSString stringWithFormat:@"分享收件箱（%lu 个文件）", (unsigned long)items.count];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
                                                                   message:@"选择要导入的文件"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    NSUInteger limit = MIN(items.count, 8);
    for (NSUInteger index = 0; index < limit; index++) {
        NSDictionary *item = items[index];
        NSString *name = item[@"name"] ?: @"";
        long long size = [item[@"size"] longLongValue];
        NSString *sizeText = [NSByteCountFormatter stringFromByteCount:size
                                                            countStyle:NSByteCountFormatterCountStyleFile];
        NSString *rowTitle = [NSString stringWithFormat:@"%@ · %@", name, sizeText];
        [sheet addAction:[UIAlertAction actionWithTitle:rowTitle
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [self importShareInboxItemAtPath:item[@"path"]];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"清除全部收件箱"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        FLEXingShowConfirm(@"清除分享收件箱",
                           @"收件箱里的文件会全部删除，已导入的规则不受影响。",
                           @"清除", @"取消", YES, ^{
            NSUInteger removed = FLEXingShareInboxClearAll();
            [self reloadData];
            FLEXingShowNotice(@"已清除", [NSString stringWithFormat:@"删除了 %lu 个文件。", (unsigned long)removed]);
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)importShareInboxItemAtPath:(NSString *)path {
    if (path.length == 0) return;

    NSString *extension = path.pathExtension.lowercaseString;
    BOOL importable = [extension isEqualToString:@"json"]
                   || [extension isEqualToString:@"gz"]
                   || [extension isEqualToString:@"plist"]
                   || [extension isEqualToString:@"txt"];
    if (!importable) {
        FLEXingShowNotice(@"文件已保存",
                          [NSString stringWithFormat:@"这里只导入 .json / .json.gz / .plist 规则文件和 .txt 文本。\n\n文件位置：\n%@", path]);
        return;
    }

    // 复用文件导入同一条链路：读 → 解析（JSON / Flex3 plist）→ 预览页勾选写入。
    [self documentPicker:nil didPickDocumentsAtURLs:@[[NSURL fileURLWithPath:path]]];
}

/// 分享扩展 → 打开 FLEXing 时的自动导入：取收件箱里最新一条可导入文件直接进预览。
/// 用路径做去重标记：同一条文件只自动弹一次，用户取消/返回后不会再被反复弹窗。
- (void)autoImportNewestShareInboxItemIfNeeded {
    NSArray<NSDictionary *> *items = FLEXingShareInboxItems();
    if (items.count == 0) return;
    NSDictionary *newest = items.firstObject;
    NSString *path = [newest[@"path"] isKindOfClass:NSString.class] ? newest[@"path"] : nil;
    if (path.length == 0) return;

    static NSString * const autoPromptedPathKey = @"FLEXingShareInboxLastAutoImportPath";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([[defaults stringForKey:autoPromptedPathKey] isEqualToString:path]) return;
    [defaults setObject:path forKey:autoPromptedPathKey];

    FLEXingTraceLaunch(@"manager.shareinbox.auto",
                       [NSString stringWithFormat:@"name=%@", path.lastPathComponent ?: @""]);
    [self importShareInboxItemAtPath:path];
}

#pragma mark - Utilities

- (void)showAlert:(NSString *)title message:(NSString *)message {
    FLEXingShowNotice(title, message);
}

@end
