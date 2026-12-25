//
//  FLEXingLaunchGuard.h
//  FlexPatch — 启动守卫（安全模式已取消）
//
//  2026-12-25：安全模式已取消（「连续未到稳定点自动暂停全部规则」会把用户快速划掉 App /
//  排查期崩溃误判成规则故障，插件直接失效）。规则启停完全交给单 App 开关、总开关与逐条规则；
//  本类仅保留旧状态清理与 scope=launchOnly 规则的稳定点记录。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingLaunchGuard : NSObject

+ (instancetype)sharedGuard;

/// 启动时调用：清除旧版本安全模式残留状态，并标记本次启动尚未到稳定点
- (void)beginLaunchForBundle:(NSString *)bundleID;

/// App 达到稳定点（2 秒）后调用
- (void)markStableForBundle:(NSString *)bundleID;

/// 本次启动是否已越过稳定点（只读；供 scope=launchOnly 规则清理判断）
- (BOOL)isStableForBundle:(NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
