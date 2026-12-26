//
//  FLEXingImportPresenter.h
//  FLEXingManager
//
//  导入内容的统一落盘与展示：自动完成导入（外部打开默认）与预览勾选导入（手动导入 /
//  设置里关闭自动导入时）共用同一份合并口径，不产生第二套写入逻辑。
//

#import <Foundation/Foundation.h>
#import "FLEXingImportClassifier.h"

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingImportPresenter : NSObject

/// 外部文件打开时的自动导入开关（存 NSUserDefaults，默认 YES）。
+ (BOOL)externalImportAutoCommit;
+ (void)setExternalImportAutoCommit:(BOOL)enabled;

/// 方法规则合并写入（同 UUID 或同目标覆盖，保留本地 UUID / 名称 / 启停 / 置顶）。
/// disableNewRules=YES 时新增规则强制停用（自动导入安全默认）；返回 @{@"added", @"updated"}。
+ (nullable NSDictionary<NSString *, NSNumber *> *)commitMethodRules:(NSArray<FLEXingRule *> *)rules
                                                     disableNewRules:(BOOL)disableNewRules
                                                               error:(NSError **)outError;

/// 网络规则 / 订阅合并写入，返回 @{@"added", @"updated", @"skipped", @"subAdded", @"subUpdated"}。
+ (NSDictionary<NSString *, NSNumber *> *)commitNetworkRules:(NSArray<FLEXingNetworkRule *> *)rules
                                                subscriptions:(NSArray<FLEXingNetworkSubscription *> *)subs;

/// 入口：接收**原始字节**（内部自动 gunzip）→ 分类 → 自动完成导入或进入预览 / 确认。
/// autoCommit=YES 时方法规则与网络规则不弹预览直接合并并提示结果；扩展包仍走三选一。
/// onPresented 在用户可见的界面已经弹出（或提示已展示）后回调，供协调器消费 token。
+ (void)presentRawData:(NSData *)rawData
            sourceName:(NSString *)sourceName
            autoCommit:(BOOL)autoCommit
           onPresented:(void (^)(BOOL presented))onPresented;

/// 指定分类的变体（例如用户在网络规则分页选了无法识别的文本时按网络规则兜底）。
+ (void)presentRawData:(NSData *)rawData
            sourceName:(NSString *)sourceName
            forcedKind:(FLEXingExternalImportKind)forcedKind
            autoCommit:(BOOL)autoCommit
           onPresented:(void (^)(BOOL presented))onPresented;

@end

NS_ASSUME_NONNULL_END
