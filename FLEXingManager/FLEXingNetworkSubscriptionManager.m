//
//  FLEXingNetworkSubscriptionManager.m
//  FLEXingManager
//

#import "FLEXingNetworkSubscriptionManager.h"
#import "FLEXingNetworkPermission.h"
#import "FLEXingRuleExporter.h"
#import "../Shared/FLEXingNetworkRuleStore.h"
#import "../Shared/FLEXingNetworkRuleModel.h"
#import "../Shared/FLEXingConfig.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <string.h>

static const NSUInteger kFLEXingSubscriptionMaxBytes = 8 * 1024 * 1024;

/// 是否是 plist（二进制 bplist 或 XML plist），避免对普通规则文本做无谓的 plist 解析。
static BOOL FLEXingSubscriptionPayloadLooksLikePlist(NSData *data) {
    if (data.length == 0) return NO;
    if (data.length >= 6 && memcmp(data.bytes, "bplist", 6) == 0) return YES;
    const uint8_t *bytes = data.bytes;
    NSUInteger len = MIN(data.length, (NSUInteger)256);
    NSUInteger i = 0;
    while (i < len && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r' || bytes[i] == '\n' ||
                       bytes[i] == 0xEF || bytes[i] == 0xBB || bytes[i] == 0xBF)) {
        i++;
    }
    if (i + 5 <= len && memcmp(bytes + i, "<?xml", 5) == 0) return YES;
    if (i + 6 <= len && memcmp(bytes + i, "<plist", 6) == 0) return YES;
    return NO;
}

/// 判断 JSON 字典是否像一条方法规则（FLEXingRule）：必须有 bundleIdentifier，
/// 且带方法规则特征字段。网络规则 JSON 用 pattern / type / appScope，不会误判。
static BOOL FLEXingSubscriptionItemLooksLikeMethodRule(id item) {
    if (![item isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = item;
    id bundle = dict[@"bundleIdentifier"];
    if (![bundle isKindOfClass:NSString.class] || [(NSString *)bundle length] == 0) return NO;
    return dict[@"className"] != nil || dict[@"selector"] != nil || dict[@"layer"] != nil ||
           dict[@"action"] != nil || dict[@"ruleUUID"] != nil || dict[@"schemaVersion"] != nil;
}

/// 从订阅 JSON 中提取方法规则：支持规则数组、{"rules":[...]}、{"methodRules":[...]}、
/// 单个规则对象；同一个订阅内容里同时带网络规则与方法规则时各自解析。
static NSArray<FLEXingRule *> *FLEXingSubscriptionMethodRulesFromJSONObject(id json, NSUInteger *outSkipped) {
    NSMutableArray *candidates = [NSMutableArray array];
    if ([json isKindOfClass:NSArray.class]) {
        [candidates addObjectsFromArray:json];
    } else if ([json isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = json;
        if ([dict[@"methodRules"] isKindOfClass:NSArray.class]) {
            [candidates addObjectsFromArray:dict[@"methodRules"]];
        }
        if ([dict[@"rules"] isKindOfClass:NSArray.class]) {
            for (id item in dict[@"rules"]) {
                if (FLEXingSubscriptionItemLooksLikeMethodRule(item)) [candidates addObject:item];
            }
        }
        if (candidates.count == 0 && FLEXingSubscriptionItemLooksLikeMethodRule(dict)) {
            [candidates addObject:dict];
        }
    }
    NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger skipped = 0;
    for (id item in candidates) {
        if (!FLEXingSubscriptionItemLooksLikeMethodRule(item)) { skipped++; continue; }
        FLEXingRule *rule = [FLEXingRule fromDictionary:item];
        if (!rule || rule.bundleIdentifier.length == 0) { skipped++; continue; }
        NSString *key = [rule deduplicationKey];
        if (key.length > 0) {
            if ([seen containsObject:key]) { skipped++; continue; }
            [seen addObject:key];
        }
        [rules addObject:rule];
    }
    if (outSkipped) *outSkipped = skipped;
    return [rules copy];
}

/// User-Agent 里的版本号从 App 的 Info.plist 读取，避免像以前那样硬编码 `FLEXing/2.4` 与真实版本脱节。
static NSString *FLEXingSubscriptionUserAgent(void) {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![version isKindOfClass:NSString.class] || version.length == 0) version = @"0";
    return [NSString stringWithFormat:@"FLEXing/%@ SubscriptionUpdater", version];
}

@interface FLEXingManagerNetworkSubscriptionManager ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableSet<NSString *> *updatingIDs;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL started;
- (void)_finishRefreshForSubscriptionID:(NSString *)subscriptionID
                                   data:(NSData *)data
                               response:(NSURLResponse *)response
                                  error:(NSError *)requestError
                             completion:(void (^)(BOOL, NSString *))completion;
@end

@implementation FLEXingManagerNetworkSubscriptionManager

+ (instancetype)sharedManager {
    static FLEXingManagerNetworkSubscriptionManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [FLEXingManagerNetworkSubscriptionManager new]; });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _updatingIDs = [NSMutableSet set];
        _lock = [NSLock new];
        _queue = dispatch_queue_create("com.roothide.flexpatch.network-subscription", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (NSURLSession *)session {
    if (!_session) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 20.0;
        config.timeoutIntervalForResource = 40.0;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        // 显式放开蜂窝数据 / 昂贵网络 / 低数据模式：越狱 App 缺省配置下可能只走 WLAN，
        // 或者蜂窝权限刚授权时请求立刻失败；waitsForConnectivity 会等网络就绪而不是直接报错。
        config.allowsCellularAccess = YES;
        if (@available(iOS 13.0, *)) {
            config.allowsExpensiveNetworkAccess = YES;
            config.allowsConstrainedNetworkAccess = YES;
        }
        config.waitsForConnectivity = YES;
        _session = [NSURLSession sessionWithConfiguration:config];
    }
    return _session;
}

- (void)start {
    if (self.started) return;
    self.started = YES;
    // 蜂窝数据 / WLAN 权限：登记策略会同步走 CommCenter XPC，不能卡在启动首帧前。
    // 推迟到首帧之后再开始监听并登记（AppDelegate 的授权询问在更晚时间触发）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FLEXingNetworkPermission sharedPermission] startMonitoring];
        [FLEXingNetworkPermission registerAppForCellularUsagePolicy];
    });
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:60.0 repeats:YES block:^(NSTimer *t) {
        [weakSelf updateDueSubscriptionsIfNeeded];
    }];
    // 启动后稍等首帧，再检查到期订阅
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf updateDueSubscriptionsIfNeeded];
    });
    FLEXingTraceLaunch(@"netsub.manager.start", @"ok");
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self updateDueSubscriptionsIfNeeded];
}

- (BOOL)isUpdatingSubscriptionID:(NSString *)subscriptionID {
    if (subscriptionID.length == 0) return NO;
    [self.lock lock];
    BOOL updating = [self.updatingIDs containsObject:subscriptionID];
    [self.lock unlock];
    return updating;
}

- (BOOL)_beginUpdateForID:(NSString *)sid {
    [self.lock lock];
    BOOL already = [self.updatingIDs containsObject:sid];
    if (!already) [self.updatingIDs addObject:sid];
    [self.lock unlock];
    return !already;
}

- (void)_endUpdateForID:(NSString *)sid {
    [self.lock lock];
    [self.updatingIDs removeObject:sid];
    [self.lock unlock];
}

- (void)refreshSubscriptionWithID:(NSString *)subscriptionID
                       completion:(void (^)(BOOL, NSString *))completion {
    if (subscriptionID.length == 0) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"订阅不存在"); });
        return;
    }
    if (![self _beginUpdateForID:subscriptionID]) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"正在更新中"); });
        return;
    }

    dispatch_async(self.queue, ^{
        FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
        FLEXingNetworkSubscription *sub = [store subscriptionWithID:subscriptionID];
        if (!sub) {
            [self _endUpdateForID:subscriptionID];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"订阅不存在"); });
            return;
        }
        NSString *urlString = [sub.urlString stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSURL *url = [NSURL URLWithString:urlString];
        NSString *scheme = url.scheme.lowercaseString;
        if (!url || (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"])) {
            NSString *message = @"订阅地址必须是 http/https URL";
            [store finishUpdateForSubscriptionID:subscriptionID rules:nil errorMessage:message
                                          atDate:[NSDate date] error:nil];
            [self _endUpdateForID:subscriptionID];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, message); });
            return;
        }

        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                               cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                           timeoutInterval:20.0];
        request.HTTPMethod = @"GET";
        [request setValue:FLEXingSubscriptionUserAgent() forHTTPHeaderField:@"User-Agent"];

        // 纯异步：不再用信号量在串行队列上阻塞等待（原先 45s 超时后既会卡住其它订阅刷新，
        // 又会让超时后的读取与 completionHandler 的回调写入并发访问同一组 __block 变量）。
        // 请求超时由 NSURLSession 配置（timeoutIntervalForRequest=20 / timeoutIntervalForResource=40）保证。
        NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                [self _finishRefreshForSubscriptionID:subscriptionID
                                                 data:data
                                             response:response
                                                error:error
                                           completion:completion];
            }];
        if (!task) {
            [self _endUpdateForID:subscriptionID];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"无法创建订阅请求"); });
            return;
        }
        [task resume];
    });
}

- (void)_finishRefreshForSubscriptionID:(NSString *)subscriptionID
                                   data:(NSData *)responseData
                               response:(NSURLResponse *)response
                                  error:(NSError *)requestError
                             completion:(void (^)(BOOL, NSString *))completion {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    BOOL success = NO;
    NSString *message = nil;
    NSArray<FLEXingNetworkRule *> *parsedRules = nil;
    NSArray<FLEXingRule *> *parsedMethodRules = nil;

    if (requestError) {
        // 独立 App 没有联网权限 / 蜂窝权限被系统拒绝时，底层报错为
        // “A data connection is not currently allowed.”（或 NSURLErrorNotConnectedToInternet）。
        // 这种时候不是订阅地址的问题，结合当前 CTCellularData 状态给出可操作提示，
        // 并顺手让 CommCenter 刷新一次策略记录（用户允许后下次重试即可成功）。
        message = [FLEXingNetworkPermission actionableMessageForNetworkError:requestError];
        NSString *lower = (requestError.localizedDescription ?: @"").lowercaseString;
        if (requestError.code == NSURLErrorNotConnectedToInternet ||
            [lower containsString:@"data connection"] ||
            [lower containsString:@"not currently allowed"]) {
            [FLEXingNetworkPermission refreshNetworkPermission];
        }
    } else if (![response isKindOfClass:NSHTTPURLResponse.class]) {
        message = @"服务器响应无效";
    } else {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        if (status != 200) {
            message = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        } else if (responseData.length > kFLEXingSubscriptionMaxBytes) {
            message = @"订阅内容超过 8MB 上限";
        } else if (responseData.length == 0) {
            message = @"订阅内容为空";
        } else if (responseData.length >= 4 && ((const uint8_t *)responseData.bytes)[0] == 0x28 &&
                   ((const uint8_t *)responseData.bytes)[1] == 0xB5 &&
                   ((const uint8_t *)responseData.bytes)[2] == 0x2F &&
                   ((const uint8_t *)responseData.bytes)[3] == 0xFD) {
            message = @"该订阅是 Clash / Mihomo 的 MRS（zstd 压缩）规则集，暂不支持直接解析，请改用 YAML / 文本格式的订阅地址";
        } else {
            // 部分订阅源会返回 gzip 压缩内容，先尝试解压
            NSError *gunzipError = nil;
            NSData *payload = FLEXingGunzipIfNeeded(responseData, &gunzipError) ?: responseData;
            NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
            if (!text) {
                NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                text = [[NSString alloc] initWithData:payload encoding:gb];
            }

            // ① 先按 JSON 解析：可能是方法规则（规则数组 / {"rules":[...]} / {"methodRules":[...]}），
            //    也可能是统一导出包（同时带 networkRules 与方法规则）。
            id json = nil;
            if (text.length > 0) {
                NSData *jsonData = [text dataUsingEncoding:NSUTF8StringEncoding];
                if (jsonData.length > 0) {
                    NSError *jsonError = nil;
                    id parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];
                    if ([parsed isKindOfClass:NSArray.class] || [parsed isKindOfClass:NSDictionary.class]) {
                        json = parsed;
                    }
                }
            }
            NSUInteger methodSkipped = 0;
            if (json) {
                parsedMethodRules = FLEXingSubscriptionMethodRulesFromJSONObject(json, &methodSkipped);
            } else if (FLEXingSubscriptionPayloadLooksLikePlist(payload)) {
                // ② 不是 JSON 时尝试 Flex3 patches.plist；不是 Flex3 格式返回 nil。
                parsedMethodRules = [FLEXingRuleStore rulesFromFlex3PlistData:payload skipped:&methodSkipped];
            }

            // ③ 网络规则：文本 / JSON 统一走网络规则解析器；已从 Flex3 plist 解析出方法规则时
            //    不再把二进制 plist 当文本解析。
            NSString *parseError = nil;
            if (json || parsedMethodRules.count == 0) {
                if (text.length > 0) parsedRules = FLEXingNetworkRulesFromText(text, &parseError);
            }

            if (parsedRules.count == 0 && parsedMethodRules.count == 0) {
                if (text.length == 0) {
                    message = @"无法识别订阅文本编码";
                } else if (json) {
                    message = @"JSON 中没有可识别的网络规则或方法规则";
                } else {
                    message = parseError ?: @"未解析到有效规则";
                }
            } else {
                success = YES;
            }
        }
    }

    if (success) {
        FLEXingNetworkSubscription *sub = [store subscriptionWithID:subscriptionID];
        if (!sub) {
            success = NO;
            message = @"订阅不存在";
        } else {
            // 方法规则写入规则库（与本地规则同一份文件、同一套执行引擎），按订阅整体替换。
            NSError *methodError = nil;
            NSDictionary<NSString *, NSNumber *> *methodResult =
                [[FLEXingRuleStore sharedStore] replaceSubscriptionRules:(parsedMethodRules ?: @[])
                                                         subscriptionID:subscriptionID
                                                       subscriptionName:sub.name
                                                    subscriptionEnabled:sub.enabled
                                                            deletedKeys:sub.deletedMethodRuleKeys
                                                                  error:&methodError];
            if (![methodResult[@"ok"] boolValue]) {
                success = NO;
                message = [NSString stringWithFormat:@"方法规则写入失败：%@",
                           methodError.localizedDescription ?: @"无法写入规则文件"];
            } else {
                NSError *networkError = nil;
                BOOL networkOK = [store finishUpdateForSubscriptionID:subscriptionID
                                                                rules:(parsedRules ?: @[])
                                                         errorMessage:nil
                                                               atDate:[NSDate date]
                                                                error:&networkError];
                if (!networkOK) {
                    success = NO;
                    message = [NSString stringWithFormat:@"网络规则写入失败：%@",
                               networkError.localizedDescription ?: @"无法写入网络规则文件"];
                } else {
                    NSMutableArray<NSString *> *parts = [NSMutableArray array];
                    if (parsedRules.count > 0) {
                        [parts addObject:[NSString stringWithFormat:@"网络规则 %lu 条",
                                          (unsigned long)parsedRules.count]];
                    }
                    if (parsedMethodRules.count > 0) {
                        [parts addObject:[NSString stringWithFormat:@"方法规则 %lu 条",
                                          (unsigned long)parsedMethodRules.count]];
                    }
                    message = parts.count > 0
                        ? [NSString stringWithFormat:@"已更新 %@", [parts componentsJoinedByString:@" · "]]
                        : @"已更新 0 条规则";
                }
            }
        }
    }

    if (!success) {
        // 失败保留旧规则，仅记录错误与下次重试时间
        [store finishUpdateForSubscriptionID:subscriptionID
                                       rules:nil
                                errorMessage:message ?: @"更新失败"
                                      atDate:[NSDate date]
                                       error:nil];
    }
    FLEXingTraceLaunch(@"netsub.refresh",
        [NSString stringWithFormat:@"id=%@ ok=%@ msg=%@", subscriptionID,
            success ? @"YES" : @"NO", message ?: @""]);
    [self _endUpdateForID:subscriptionID];
    if (completion) {
        NSString *finalMessage = message;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success, finalMessage);
        });
    }
}

- (void)refreshIDs:(NSArray<NSString *> *)ids
        completion:(void (^)(NSUInteger, NSUInteger))completion {
    if (ids.count == 0) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, 0); });
        return;
    }
    __block NSUInteger successCount = 0, failureCount = 0;
    __block void (^next)(NSUInteger);
    next = ^(NSUInteger index) {
        if (index >= ids.count) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(successCount, failureCount);
                });
            }
            return;
        }
        [self refreshSubscriptionWithID:ids[index] completion:^(BOOL success, NSString *message) {
            if (success) successCount++; else failureCount++;
            next(index + 1);
        }];
    };
    next(0);
}

- (void)refreshAllEnabledWithCompletion:(void (^)(NSUInteger, NSUInteger))completion {
    [[FLEXingNetworkRuleStore sharedStore] reloadFromDisk];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (FLEXingNetworkSubscription *sub in [[FLEXingNetworkRuleStore sharedStore] subscriptions]) {
        if (sub.enabled) [ids addObject:sub.subscriptionID];
    }
    [self refreshIDs:[ids copy] completion:completion];
}

- (void)updateDueSubscriptionsIfNeeded {
    FLEXingNetworkRuleStore *store = [FLEXingNetworkRuleStore sharedStore];
    [store reloadFromDisk];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (FLEXingNetworkSubscription *sub in [store subscriptions]) {
        if (!sub.enabled) continue;
        if (sub.nextUpdateAt <= 0 || sub.nextUpdateAt <= now) {
            [ids addObject:sub.subscriptionID];
        }
    }
    if (ids.count == 0) return;
    FLEXingTraceLaunch(@"netsub.due",
        [NSString stringWithFormat:@"count=%lu", (unsigned long)ids.count]);
    [self refreshIDs:[ids copy] completion:nil];
}

@end
