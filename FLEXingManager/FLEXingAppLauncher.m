//
//  FLEXingAppLauncher.m
//  FLEXingManager
//

#import "FLEXingAppLauncher.h"

@implementation FLEXingAppLauncher

+ (BOOL)openApplicationWithBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) return NO;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) return NO;
    id workspace = [workspaceClass performSelector:@selector(defaultWorkspace)];
    SEL openSelector = NSSelectorFromString(@"openApplicationWithBundleID:");
    if (!workspace || ![workspace respondsToSelector:openSelector]) return NO;
    BOOL (*openFunction)(id, SEL, id) = (BOOL (*)(id, SEL, id))[workspace methodForSelector:openSelector];
    return openFunction(workspace, openSelector, bundleID);
}

@end
