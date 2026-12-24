//
//  FLEXingShareViewController.m
//  FLEXingShare
//

#import "FLEXingShareViewController.h"
#import "../Shared/FLEXingShareInbox.h"
#import "../Shared/FLEXingConfig.h"
#import <dlfcn.h>

/// 宿主管理端 bundle id（FLEXingManager.app）。
static NSString * const FLEXingShareHostBundleID = @"com.github.devnoname120.flexing.manager";

@interface FLEXingShareViewController ()

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) NSArray<NSItemProvider *> *providers;
@property (nonatomic, assign) BOOL saving;

@end

@implementation FLEXingShareViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.providers = [self collectProviders];
    FLEXingTraceLaunch(@"share.ext.load",
                       [NSString stringWithFormat:@"providers=%lu inbox=%@",
                        (unsigned long)self.providers.count, FLEXingShareInboxDirectory() ?: @""]);

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"正在导入到 FLEXing";
    titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    titleLabel.textColor = UIColor.labelColor;
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *detailLabel = [[UILabel alloc] init];
    detailLabel.text = @"内容会自动送进 FLEXing 的导入预览并直接打开管理端，无需手动选择文件。";
    detailLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    detailLabel.textColor = UIColor.secondaryLabelColor;
    detailLabel.numberOfLines = 0;
    detailLabel.textAlignment = NSTextAlignmentCenter;
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *listLabel = [[UILabel alloc] init];
    listLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    listLabel.textColor = UIColor.labelColor;
    listLabel.numberOfLines = 0;
    listLabel.translatesAutoresizingMaskIntoConstraints = NO;
    listLabel.backgroundColor = UIColor.secondarySystemBackgroundColor;
    listLabel.layer.cornerRadius = 12.0;
    listLabel.clipsToBounds = YES;
    listLabel.textAlignment = NSTextAlignmentLeft;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.saveButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.saveButton setTitle:@"重试" forState:UIControlStateNormal];
    self.saveButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.saveButton.backgroundColor = UIColor.systemBlueColor;
    [self.saveButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.saveButton.layer.cornerRadius = 12.0;
    self.saveButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.saveButton addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];
    // 3.7.23：点分享面板里的 FLEXing 后不再让用户再点一次按钮 —— 进入即自动保存并打开管理端；
    // 只有保存失败时才把「重试」按钮露出来。
    self.saveButton.hidden = YES;

    self.cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelButton setTitle:@"关闭" forState:UIControlStateNormal];
    self.cancelButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    self.cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.cancelButton addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        titleLabel, detailLabel, listLabel, self.statusLabel, self.saveButton, self.cancelButton
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:22.0 afterView:listLabel];
    [self.view addSubview:stack];

    CGFloat margin = 24.0;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-20.0],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:margin],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-margin],

        [listLabel.heightAnchor constraintGreaterThanOrEqualToConstant:64.0],
        [self.saveButton.heightAnchor constraintEqualToConstant:48.0],
        [self.cancelButton.heightAnchor constraintEqualToConstant:40.0],
    ]];

    // 内边距：label 里的文字需要留白。
    listLabel.text = [NSString stringWithFormat:@"\n%@\n", [self providerSummaryText]];

    // 进入扩展即自动保存 → 打开管理端 → 管理端自动弹出导入预览。
    dispatch_async(dispatch_get_main_queue(), ^{
        [self saveTapped];
    });
}

- (NSArray<NSItemProvider *> *)collectProviders {
    NSMutableArray<NSItemProvider *> *providers = [NSMutableArray array];
    for (NSExtensionItem *item in self.extensionContext.inputItems) {
        for (NSItemProvider *provider in item.attachments) {
            if (provider) [providers addObject:provider];
        }
    }
    return providers;
}

- (NSString *)providerSummaryText {
    if (self.providers.count == 0) {
        return @"没有收到可保存的内容。";
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"共 %lu 项：", (unsigned long)self.providers.count]];
    NSUInteger index = 1;
    for (NSItemProvider *provider in self.providers) {
        NSString *name = provider.suggestedName;
        if (name.length == 0) {
            name = [provider hasItemConformingToTypeIdentifier:@"public.file-url"] ? @"文件" : @"内容";
        }
        [lines addObject:[NSString stringWithFormat:@"%lu. %@", (unsigned long)index++, name]];
        if (index > 8) {
            [lines addObject:@"…"];
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

#pragma mark - 保存

- (void)saveTapped {
    if (self.saving) return;

    if (self.providers.count == 0) {
        self.statusLabel.textColor = UIColor.systemRedColor;
        self.statusLabel.text = @"没有可保存的内容。";
        return;
    }

    self.saving = YES;
    self.saveButton.enabled = NO;
    self.cancelButton.enabled = NO;
    self.saveButton.alpha = 0.5;
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = @"正在保存…";

    [self processProviderAtIndex:0 saved:0 errors:[NSMutableArray array]];
}

- (void)processProviderAtIndex:(NSUInteger)index
                         saved:(NSUInteger)saved
                        errors:(NSMutableArray<NSString *> *)errors {
    if (index >= self.providers.count) {
        [self finishWithSaved:saved errors:errors];
        return;
    }

    NSItemProvider *provider = self.providers[index];
    __weak typeof(self) weakSelf = self;
    [self saveProvider:provider completion:^(BOOL ok, NSString *message) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSUInteger nextSaved = saved + (ok ? 1 : 0);
        if (!ok && message.length > 0) [errors addObject:message];
        [strongSelf processProviderAtIndex:index + 1 saved:nextSaved errors:errors];
    }];
}

- (void)saveProvider:(NSItemProvider *)provider
          completion:(void (^)(BOOL ok, NSString *message))completion {
    NSArray<NSString *> *fileTypes = @[@"public.file-url", @"public.image", @"public.movie", @"public.data"];
    for (NSString *type in fileTypes) {
        if (![provider hasItemConformingToTypeIdentifier:type]) continue;

        [provider loadFileRepresentationForTypeIdentifier:type
                                       completionHandler:^(NSURL *url, NSError *error) {
            NSError *storeError = nil;
            // 必须在回调内同步复制：loadFileRepresentation 给的是临时文件，
            // 回调返回后系统就会删掉它。临时文件名常常没有扩展名，用 suggestedName 兜底。
            BOOL ok = (url != nil) && FLEXingShareInboxStoreItemAtURLWithName(url, provider.suggestedName, &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入收件箱失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    if ([provider hasItemConformingToTypeIdentifier:@"public.plain-text"]) {
        [provider loadItemForTypeIdentifier:@"public.plain-text" options:nil
                          completionHandler:^(id<NSSecureCoding> item, NSError *error) {
            // 协议限定的 id 发不了 isKindOfClass:（NSSecureCoding 不含 NSObject 协议），
            // 先转成裸 id 再判定；block 参数类型必须保持原样，否则与系统声明不兼容。
            id rawItem = (id)item;
            NSString *text = [rawItem isKindOfClass:NSString.class] ? (NSString *)rawItem : nil;
            NSError *storeError = nil;
            BOOL ok = (text.length > 0) && FLEXingShareInboxStoreText(text, provider.suggestedName, &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入文本失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    if ([provider hasItemConformingToTypeIdentifier:@"public.url"]) {
        [provider loadItemForTypeIdentifier:@"public.url" options:nil
                          completionHandler:^(id<NSSecureCoding> item, NSError *error) {
            id rawItem = (id)item;
            NSString *string = nil;
            if ([rawItem isKindOfClass:NSURL.class]) {
                string = [(NSURL *)rawItem absoluteString];
            } else if ([rawItem isKindOfClass:NSString.class]) {
                string = (NSString *)rawItem;
            }
            NSError *storeError = nil;
            BOOL ok = (string.length > 0) && FLEXingShareInboxStoreText(string, @"分享链接.txt", &storeError);
            NSString *message = ok ? nil
                                   : (storeError.localizedDescription ?: error.localizedDescription ?: @"写入链接失败");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, message);
            });
        }];
        return;
    }

    completion(NO, [NSString stringWithFormat:@"不支持的内容类型：%@",
                    provider.registeredTypeIdentifiers.firstObject ?: @"未知"]);
}

- (void)finishWithSaved:(NSUInteger)saved errors:(NSArray<NSString *> *)errors {
    self.saving = NO;

    if (saved == 0) {
        self.saveButton.hidden = NO;
        self.saveButton.enabled = YES;
        self.saveButton.alpha = 1.0;
        self.cancelButton.enabled = YES;
        self.statusLabel.textColor = UIColor.systemRedColor;
        self.statusLabel.text = errors.count > 0
            ? [NSString stringWithFormat:@"保存失败：%@", [errors componentsJoinedByString:@"；"]]
            : @"保存失败：没有可写入的内容。";
        FLEXingTraceLaunch(@"share.ext.save-failed",
                           [NSString stringWithFormat:@"providers=%lu errors=%@",
                            (unsigned long)self.providers.count,
                            [errors componentsJoinedByString:@" | "] ?: @""]);
        return;
    }

    self.statusLabel.textColor = UIColor.systemGreenColor;
    self.statusLabel.text = [NSString stringWithFormat:@"已保存 %lu 项，正在打开 FLEXing…",
                             (unsigned long)saved];
    FLEXingTraceLaunch(@"share.ext.saved",
                       [NSString stringWithFormat:@"saved=%lu dir=%@",
                        (unsigned long)saved, FLEXingShareInboxDirectory() ?: @""]);

    // 直接拉起管理端：它回前台时自动把刚保存的文件弹成导入预览。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self launchHostAppThenFinish];
    });
}

/// 自动唤起 FLEXingManager（管理端）。按可靠性依次尝试：
///   1) SpringBoardServices 的 SBSLaunchApplicationWithIdentifier（越狱设备最稳）；
///   2) LSApplicationWorkspace -openApplicationWithBundleID:；
///   3) NSExtensionContext 的私有 openURL:completionHandler:（flexing://import）。
/// 全部失败时保留界面并提示手动打开（文件已在收件箱，打开后同样自动进预览）。
- (void)launchHostAppThenFinish {
    BOOL launched = [self launchHostApplication];
    FLEXingTraceLaunch(@"share.ext.openhost", launched ? @"ok" : @"failed");
    if (!launched) {
        self.cancelButton.enabled = YES;
        self.statusLabel.textColor = UIColor.systemGreenColor;
        self.statusLabel.text = @"已保存。请手动打开 FLEXing，会自动进入导入预览。";
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self completeRequest];
    });
}

- (BOOL)launchHostApplication {
    // 1) SBSLaunchApplicationWithIdentifier(bundleID, suspended)
    void *sb = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if (sb) {
        typedef int (*FLEXingSBSLaunchFn)(CFStringRef, Boolean);
        FLEXingSBSLaunchFn launch = (FLEXingSBSLaunchFn)dlsym(sb, "SBSLaunchApplicationWithIdentifier");
        if (launch) {
            @try {
                int rc = launch((__bridge CFStringRef)FLEXingShareHostBundleID, false);
                if (rc == 0) return YES;
            } @catch (__unused NSException *e) { }
        }
    }

    // 2) LSApplicationWorkspace
    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!workspaceClass) {
            dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
            workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        }
        SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
        SEL openSel = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSel]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSel])(workspaceClass, defaultSel);
            if (workspace && [workspace respondsToSelector:openSel]) {
                BOOL ok = ((BOOL (*)(id, SEL, id))[workspace methodForSelector:openSel])(workspace, openSel, FLEXingShareHostBundleID);
                if (ok) return YES;
            }
        }
    } @catch (__unused NSException *e) { }

    // 3) NSExtensionContext 私有 openURL:completionHandler:（flexing://import 路由）
    NSURL *routeURL = [NSURL URLWithString:@"flexing://import"];
    SEL privateOpen = NSSelectorFromString(@"openURL:completionHandler:");
    if (routeURL && [self.extensionContext respondsToSelector:privateOpen]) {
        @try {
            void (^noop)(BOOL) = ^(BOOL success) { };
            ((void (*)(id, SEL, NSURL *, id))[self.extensionContext methodForSelector:privateOpen])(
                self.extensionContext, privateOpen, routeURL, noop);
            return YES;
        } @catch (__unused NSException *e) { }
    }
    return NO;
}

- (void)completeRequest {
    FLEXingTraceLaunch(@"share.ext.complete", @"");
    [self.extensionContext completeRequestReturningItems:@[] completionHandler:nil];
}

- (void)cancelTapped {
    NSError *error = [NSError errorWithDomain:@"FLEXingShare"
                                         code:0
                                     userInfo:@{NSLocalizedDescriptionKey: @"用户取消分享"}];
    [self.extensionContext cancelRequestWithError:error];
}

@end
