//
//  FLEXingNetworkSubscriptionManager.h
//  FLEXingManager
//
//  订阅源联网更新：手动刷新 / 自动到期刷新 / 失败保留旧规则。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingManagerNetworkSubscriptionManager : NSObject

+ (instancetype)sharedManager;

/// App 启动时调用一次：启动到期检查定时器并监听回前台。
- (void)start;

- (BOOL)isUpdatingSubscriptionID:(NSString *)subscriptionID;

/// 手动立即更新单个订阅（无论是否启用）。completion 主线程回调。
- (void)refreshSubscriptionWithID:(NSString *)subscriptionID
                       completion:(nullable void (^)(BOOL success, NSString * _Nullable message))completion;

/// 依次更新所有已启用订阅。completion 主线程回调。
- (void)refreshAllEnabledWithCompletion:(nullable void (^)(NSUInteger successCount,
                                                           NSUInteger failureCount))completion;

/// 只更新已启用且到期的订阅（含从未更新过的）。
- (void)updateDueSubscriptionsIfNeeded;

@end

NS_ASSUME_NONNULL_END
