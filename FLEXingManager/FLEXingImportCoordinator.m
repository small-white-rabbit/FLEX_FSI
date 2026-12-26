//
//  FLEXingImportCoordinator.m
//  FLEXingManager
//

#import "FLEXingImportCoordinator.h"
#import "FLEXingImportPresenter.h"
#import "../Shared/FLEXingImportInbox.h"
#import "../Shared/FLEXingConfig.h"
#import "../Shared/FLEXingNoticePanel.h"
#import "../Shared/FLEXingShareCenter.h"
#include <CommonCrypto/CommonDigest.h>

static const CFAbsoluteTime FLEXingImportDuplicateWindow = 3.0;

static NSString *FLEXingImportSHA256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// flexing://import?path= 的白名单：共享收件箱与 App 自己的 Documents/Inbox、Documents/Import。
static BOOL FLEXingImportPathAllowed(NSString *path) {
    if (path.length == 0) return NO;
    NSString *resolved = [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    NSArray<NSString *> *roots = @[
        [FLEXingImportInboxDirectory() stringByStandardizingPath],
        [[docs stringByAppendingPathComponent:@"Inbox"] stringByStandardizingPath],
        [[docs stringByAppendingPathComponent:@"Import"] stringByStandardizingPath],
    ];
    for (NSString *root in roots) {
        if (root.length == 0) continue;
        if ([resolved isEqualToString:root]) continue;
        if ([resolved hasPrefix:[root stringByAppendingString:@"/"]]) {
            BOOL isDir = NO;
            if (!FLEXingPathExistsAndIsDirectory(resolved, &isDir) || isDir) return NO;
            return YES;
        }
    }
    return NO;
}

@interface FLEXingImportCoordinator ()
/// 队列元素：@{@"token": NSString, @"autoCommit": NSNumber}
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingQueue;
@property (nonatomic, strong) NSMutableSet<NSString *> *queuedTokens;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *recentDigests;
@property (nonatomic, assign) BOOL draining;
@property (nonatomic, assign) BOOL uiReady;
@property (nonatomic, assign) NSUInteger hostRetryCount;
@end

@implementation FLEXingImportCoordinator

+ (instancetype)sharedCoordinator {
    static FLEXingImportCoordinator *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[FLEXingImportCoordinator alloc] initPrivate];
    });
    return instance;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _pendingQueue = [NSMutableArray array];
        _queuedTokens = [NSMutableSet set];
        _recentDigests = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)prepareImportDirectories {
    NSError *error = nil;
    FLEXingImportInboxEnsureDirectory(&error);
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length == 0) return;
    NSString *importDir = [docs stringByAppendingPathComponent:@"Import"];
    [[NSFileManager defaultManager] createDirectoryAtPath:importDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    // 恢复上次进程退出时尚未消费的收件箱条目（收件箱即持久化队列）。
    for (NSDictionary *item in FLEXingImportInboxPendingItems()) {
        NSString *token = item[@"token"];
        if (token.length) [self appendToken:token autoCommit:[FLEXingImportPresenter externalImportAutoCommit]];
    }
}

#pragma mark - 入队

/// 同步复制文件 URL 进收件箱，返回 token；失败返回 nil 并给出必要提示。
- (NSString *)copyFileURLToInbox:(NSURL *)url source:(NSString *)sourceTag {
    if (!url.isFileURL) return nil;
    FLEXingTraceLaunch(@"manager.import.received",
        [NSString stringWithFormat:@"source=%@ name=%@ path=%@",
         sourceTag, url.lastPathComponent ?: @"", url.path ?: @""]);

    // 立即同步复制：security-scoped URL 与 Documents/Inbox 原文件都可能失效。
    NSError *error = nil;
    NSString *token = FLEXingImportInboxStoreFileURL(url, url.lastPathComponent, &error);
    if (token.length == 0) {
        FLEXingTraceLaunch(@"manager.import.failed",
            [NSString stringWithFormat:@"source=%@ reason=store-failed detail=%@",
             sourceTag, error.localizedDescription ?: @""]);
        if ([error.domain isEqualToString:@"FLEXingImportInbox"] && error.code == 6) {
            FLEXingShowNotice(@"文件过大", @"规则文件不能超过 32MB。");
        }
        return nil;
    }
    // Documents/Inbox 由系统复制进来，读完即删，避免下次前台扫描重复入队。
    if ([url.path rangeOfString:@"/Documents/Inbox/"].location != NSNotFound) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    }
    return token;
}

- (void)enqueueFileURL:(NSURL *)url source:(NSString *)source {
    NSString *sourceTag = source ?: @"open-url";
    NSString *token = [self copyFileURLToInbox:url source:sourceTag];
    [self enqueueExistingToken:token source:sourceTag autoCommit:[FLEXingImportPresenter externalImportAutoCommit]];
}

- (void)enqueueData:(NSData *)data suggestedName:(NSString *)name source:(NSString *)source {
    if (data.length == 0) return;
    NSString *sourceTag = source ?: @"data";
    FLEXingTraceLaunch(@"manager.import.received",
        [NSString stringWithFormat:@"source=%@ name=%@ bytes=%lu",
         sourceTag, name ?: @"", (unsigned long)data.length]);
    if (data.length > FLEXingImportInboxMaxFileSize) {
        FLEXingTraceLaunch(@"manager.import.failed", @"reason=too-large");
        FLEXingShowNotice(@"文件过大", @"规则内容不能超过 32MB。");
        return;
    }
    NSString *digest = FLEXingImportSHA256Hex(data);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *last = self.recentDigests[digest];
    if (last && now - last.doubleValue < FLEXingImportDuplicateWindow) {
        FLEXingTraceLaunch(@"manager.import.duplicate",
            [NSString stringWithFormat:@"source=%@ hash=%@", sourceTag, digest]);
        return;
    }
    self.recentDigests[digest] = @(now);
    [self pruneRecentDigests];

    NSError *error = nil;
    NSString *token = FLEXingImportInboxStoreData(data, name, &error);
    if (token.length == 0) {
        FLEXingTraceLaunch(@"manager.import.failed",
            [NSString stringWithFormat:@"source=%@ reason=store-failed detail=%@",
             sourceTag, error.localizedDescription ?: @""]);
        return;
    }
    [self enqueueExistingToken:token source:sourceTag autoCommit:[FLEXingImportPresenter externalImportAutoCommit]];
}

- (void)enqueueClipboardWithSource:(NSString *)source {
    NSString *text = UIPasteboard.generalPasteboard.string;
    if (text.length == 0) {
        FLEXingShowNotice(@"剪贴板为空", @"先复制规则 JSON 或网络规则文本再试。");
        return;
    }
    [self enqueueData:[text dataUsingEncoding:NSUTF8StringEncoding]
        suggestedName:@"剪贴板规则.json"
               source:source ?: @"clipboard"];
}

/// token 已在收件箱里（启动恢复 / flexing://import?token=），直接入队，不重复写盘。
- (void)enqueueExistingToken:(NSString *)token source:(NSString *)source autoCommit:(BOOL)autoCommit {
    if (token.length == 0) return;
    FLEXingTraceLaunch(@"manager.import.enqueued",
        [NSString stringWithFormat:@"source=%@ token=%@ auto=%@",
         source ?: @"", token, autoCommit ? @"YES" : @"NO"]);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self appendToken:token autoCommit:autoCommit];
    });
}

- (void)appendToken:(NSString *)token autoCommit:(BOOL)autoCommit {
    if (token.length == 0 || [self.queuedTokens containsObject:token]) return;
    [self.queuedTokens addObject:token];
    [self.pendingQueue addObject:@{@"token": token, @"autoCommit": @(autoCommit)}];
    [self drainIfPossible];
}

- (void)pruneRecentDigests {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSArray<NSString *> *keys = self.recentDigests.allKeys;
    for (NSString *key in keys) {
        if (now - self.recentDigests[key].doubleValue > FLEXingImportDuplicateWindow * 2) {
            [self.recentDigests removeObjectForKey:key];
        }
    }
}

#pragma mark - flexing://import 路由

- (BOOL)handleFlexingURL:(NSURL *)url {
    if (![url.scheme.lowercaseString isEqualToString:@"flexing"]) return NO;
    if (![url.host.lowercaseString isEqualToString:@"import"]) return NO;

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        if (item.name.length && item.value.length) params[item.name.lowercaseString] = item.value;
    }
    NSString *src = params[@"src"].lowercaseString ?: @"inbox";
    BOOL autoCommit = ![params[@"auto"].lowercaseString isEqualToString:@"0"] &&
                      [FLEXingImportPresenter externalImportAutoCommit];
    FLEXingTraceLaunch(@"manager.import.url",
        [NSString stringWithFormat:@"src=%@ token=%@ hasPath=%@ auto=%@",
         src, params[@"token"] ?: @"", params[@"path"] ? @"1" : @"0", autoCommit ? @"YES" : @"NO"]);

    if ([src isEqualToString:@"clipboard"]) {
        [self enqueueClipboardWithSource:@"url-clipboard"];
        return YES;
    }
    if ([src isEqualToString:@"path"]) {
        NSString *path = params[@"path"];
        if (!FLEXingImportPathAllowed(path)) {
            FLEXingTraceLaunch(@"manager.import.failed", @"reason=path-not-allowed");
            FLEXingShowNotice(@"路径不允许", @"只支持导入收件箱或 FLEXing 文档目录下的文件。");
            return YES;
        }
        NSURL *fileURL = [NSURL fileURLWithPath:path];
        NSString *token = [self copyFileURLToInbox:fileURL source:@"url-path"];
        [self enqueueExistingToken:token source:@"url-path" autoCommit:autoCommit];
        return YES;
    }
    if ([src isEqualToString:@"inbox"]) {
        NSString *token = params[@"token"];
        if (token.length == 0) {
            NSArray<NSDictionary *> *items = FLEXingImportInboxPendingItems();
            token = items.lastObject[@"token"];
        }
        if (token.length == 0) {
            FLEXingShowNotice(@"没有待导入的文件", @"还没有文件投递到 FLEXing。");
            return YES;
        }
        [self enqueueExistingToken:token source:@"url-inbox" autoCommit:autoCommit];
        return YES;
    }
    if ([src isEqualToString:@"url"]) {
        NSString *urlString = params[@"url"];
        NSURL *remote = urlString.length ? [NSURL URLWithString:urlString] : nil;
        if (!remote || ![@[@"http", @"https"] containsObject:remote.scheme.lowercaseString ?: @""]) {
            FLEXingShowNotice(@"链接无效", @"需要 http:// 或 https:// 的规则下载链接。");
            return YES;
        }
        FLEXingTraceLaunch(@"manager.import.download", urlString ?: @"");
        [[[NSURLSession sharedSession] dataTaskWithURL:remote
                                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error || data.length == 0) {
                FLEXingTraceLaunch(@"manager.import.failed",
                    [NSString stringWithFormat:@"reason=download-failed detail=%@", error.localizedDescription ?: @"empty"]);
                FLEXingShowNotice(@"下载失败", error.localizedDescription ?: @"无法下载规则文件。");
                return;
            }
            if ([response isKindOfClass:NSHTTPURLResponse.class] &&
                ((NSHTTPURLResponse *)response).statusCode >= 400) {
                FLEXingShowNotice(@"下载失败",
                    [NSString stringWithFormat:@"服务器返回 %ld", (long)((NSHTTPURLResponse *)response).statusCode]);
                return;
            }
            NSString *name = remote.lastPathComponent.length ? remote.lastPathComponent : @"远程规则.json";
            [self enqueueData:data suggestedName:name source:@"url-remote"];
        }] resume];
        return YES;
    }

    FLEXingShowNotice(@"不支持的导入来源", [NSString stringWithFormat:@"未知 src=%@", src]);
    return YES;
}

#pragma mark - 兜底扫描

- (void)scanFallbackInboxes {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length == 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *sub in @[@"Inbox", @"Import"]) {
        NSString *dir = [docs stringByAppendingPathComponent:sub];
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        NSMutableArray<NSString *> *sorted = [names mutableCopy];
        [sorted sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            NSDate *da = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:a] error:nil][NSFileModificationDate];
            NSDate *db = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:b] error:nil][NSFileModificationDate];
            return [da compare:db ?: NSDate.distantPast];
        }];
        for (NSString *name in sorted) {
            if ([name hasPrefix:@"."]) continue;
            NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
            [self enqueueFileURL:url source:@"inbox-scan"];
        }
    }
    // 恢复收件箱里尚未入队的残留条目（例如上次进程被杀）。
    for (NSDictionary *item in FLEXingImportInboxPendingItems()) {
        NSString *token = item[@"token"];
        if (token.length) [self appendToken:token autoCommit:[FLEXingImportPresenter externalImportAutoCommit]];
    }
}

#pragma mark - UI 就绪与消费

- (void)noteUIReady {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self noteUIReady]; });
        return;
    }
    self.uiReady = (UIApplication.sharedApplication.applicationState == UIApplicationStateActive);
    self.hostRetryCount = 0;
    [self drainIfPossible];
}

- (void)drainIfPossible {
    if (!self.uiReady || self.draining || self.pendingQueue.count == 0) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;

    UIViewController *host = FLEXingShareResolveHost(nil);
    if (!host || host.isBeingPresented || host.isBeingDismissed) {
        if (self.hostRetryCount < 20) {
            self.hostRetryCount += 1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self drainIfPossible]; });
        } else {
            FLEXingTraceLaunch(@"manager.import.failed", @"reason=host-not-ready");
            self.hostRetryCount = 0;
        }
        return;
    }
    self.hostRetryCount = 0;

    NSDictionary *entry = self.pendingQueue.firstObject;
    [self.pendingQueue removeObjectAtIndex:0];
    NSString *token = entry[@"token"];
    BOOL autoCommit = [entry[@"autoCommit"] boolValue];
    if (token.length == 0) {
        [self.queuedTokens removeObject:token ?: @""];
        [self drainIfPossible];
        return;
    }

    NSData *raw = FLEXingImportInboxReadItem(token, nil);
    if (raw.length == 0) {
        [self.queuedTokens removeObject:token];
        FLEXingTraceLaunch(@"manager.import.failed",
            [NSString stringWithFormat:@"token=%@ reason=read-failed", token]);
        [self drainIfPossible];
        return;
    }

    self.draining = YES;
    FLEXingTraceLaunch(@"manager.import.drain",
        [NSString stringWithFormat:@"token=%@ bytes=%lu auto=%@",
         token, (unsigned long)raw.length, autoCommit ? @"YES" : @"NO"]);

    __weak typeof(self) weakSelf = self;
    [FLEXingImportPresenter presentRawData:raw
                                sourceName:FLEXingImportDisplayNameFromToken(token)
                               autoCommit:autoCommit
                              onPresented:^(BOOL presented) {
        FLEXingImportCoordinator *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.draining = NO;
        if (presented) {
            FLEXingImportInboxConsumeItem(token);
            [strongSelf.queuedTokens removeObject:token];
            FLEXingTraceLaunch(@"manager.import.presented",
                [NSString stringWithFormat:@"token=%@ auto=%@", token, autoCommit ? @"YES" : @"NO"]);
            [strongSelf drainIfPossible];
        } else {
            // 展示失败：放回队首，等下一次 noteUIReady 重试，不消费 token。
            [strongSelf.pendingQueue insertObject:entry atIndex:0];
            [strongSelf drainIfPossible];
        }
    }];
}

@end
