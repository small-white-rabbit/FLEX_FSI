//
//  FLEXingAppLauncher.h
//  FLEXingManager
//
//  统一的目标 App 启动入口：设置页与「测试台」共用一套 LSApplicationWorkspace 调用，
//  避免两处各自维护一份私有接口桥接代码。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingAppLauncher : NSObject

/// 越狱环境通过 LSApplicationWorkspace 启动指定 Bundle ID。
/// bundleID 为空、系统无 LSApplicationWorkspace 或调用被拒绝时返回 NO。
+ (BOOL)openApplicationWithBundleID:(nullable NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
