//
//  FLEXingLaunchGuard.m
//  FlexPatch
//

#import "FLEXingLaunchGuard.h"
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>

// 2026-12-25：安全模式已整体取消。本类现在只做两件事：
//  ① 清理旧版本留在容器 / 共享目录里的 safeMode / pending / 崩溃计数状态（老设备升级后
//     下一次启动自动解除，无需手动退出）；
//  ② 记录「本次启动是否已越过稳定点」（2 秒），仅用于 scope=launchOnly 规则的清理判断。
// 规则与启动广告处理是否生效完全由单 App 开关、总开关与逐条启停决定，不再有自动暂停。

@implementation FLEXingLaunchGuard

+ (instancetype)sharedGuard {
    static FLEXingLaunchGuard *g;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ g = [FLEXingLaunchGuard new]; });
    return g;
}

/// 守卫状态文件名（仅用于清理旧版本状态，见类头注释）。
+ (NSString *)fileNameForBundle:(NSString *)bundleID {
    NSString *safe = [bundleID stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [NSString stringWithFormat:@"com.roothide.flexpatch.guard.%@.plist", safe];
}

/// 状态文件写本进程容器（沙盒内一定可写，与启动 trace / Force Open 日志同一思路）。
- (NSString *)_containerPathForBundle:(NSString *)bundleID {
    NSString *home = NSHomeDirectory();
    if (home.length == 0) return nil;
    return [[[home stringByAppendingPathComponent:@"Library"]
             stringByAppendingPathComponent:@"Preferences"]
            stringByAppendingPathComponent:[FLEXingLaunchGuard fileNameForBundle:bundleID]];
}

/// 旧版本留在共享目录里的状态（只读兜底，兼容升级前已处于安全模式的设备）。
- (NSString *)_legacyPathForBundle:(NSString *)bundleID {
    return ROOT_PATH_NS([@"/var/mobile/Library/Preferences/"
                         stringByAppendingString:[FLEXingLaunchGuard fileNameForBundle:bundleID]]);
}

- (NSMutableDictionary *)_loadForBundle:(NSString *)bundleID {
    NSString *path = [self _containerPathForBundle:bundleID];
    NSDictionary *d = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    if (!d) {
        d = [NSDictionary dictionaryWithContentsOfFile:[self _legacyPathForBundle:bundleID]];
    }
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

- (BOOL)_save:(NSDictionary *)dict forBundle:(NSString *)bundleID {
    NSString *path = [self _containerPathForBundle:bundleID];
    if (path.length == 0) {
        NSLog(@"[FlexPatch] 启动守卫：容器路径不可用，状态未保存（%@）", bundleID);
        return NO;
    }
    NSString *directory = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *error = nil;
    BOOL saved = [dict writeToFile:path atomically:YES];
    if (!saved) {
        // writeToFile: 不带 error；再用 NSFileManager 写一次拿到具体原因。
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
        if (data) {
            saved = [data writeToFile:path options:NSDataWritingAtomic error:&error];
        }
        if (!saved) {
            NSLog(@"[FlexPatch] 启动守卫：状态写入失败 %@（%@）", path, error.localizedDescription ?: @"unknown");
        }
    }
    return saved;
}

- (void)beginLaunchForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];
    BOOL legacySafeMode = [d[@"safeMode"] boolValue] ||
                          [d[@"safeModeEnteredAt"] doubleValue] != 0 ||
                          [d[@"unstableCount"] integerValue] != 0;
    d[@"safeMode"] = @NO;
    d[@"safeModeEnteredAt"] = @0;
    d[@"unstableCount"] = @0;
    d[@"pending"] = @YES;   // 本次启动尚未到稳定点（仅 scope=launchOnly 规则清理用）
    [self _save:d forBundle:bundleID];
    if (legacySafeMode) {
        NSLog(@"[FlexPatch] 已清除旧版本安全模式状态（%@）", bundleID);
    }
}

- (void)markStableForBundle:(NSString *)bundleID {
    NSMutableDictionary *d = [self _loadForBundle:bundleID];
    d[@"pending"] = @NO;
    d[@"unstableCount"] = @0;
    [self _save:d forBundle:bundleID];
}

- (BOOL)isStableForBundle:(NSString *)bundleID {
    NSDictionary *d = [self _loadForBundle:bundleID];
    return ![d[@"pending"] boolValue];
}

@end
