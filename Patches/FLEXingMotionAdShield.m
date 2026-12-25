//
//  FLEXingMotionAdShield.m
//  FlexPatch — 摇一摇 / 传感器互动广告识别与可选屏蔽
//
//  识别：复用 FLEXingAdControlHeuristics 的「广告语境 + 运动语义词」判定，
//        只扫 App 自身镜像，系统类（CMMotionManager / CMGyroData …）永不命中。
//  屏蔽：用户显式开启本 App 开关后，才安装下面这些进程内钩子（关闭即还原）：
//        · CoreMotion CMMotionManager 的加速度计 / 陀螺仪 / 设备运动启动入口 → 空实现
//        · UIResponder -motionEnded:withEvent: 的 MotionShake 事件 → 吞掉不向下传递
//        只影响传感器互动，不碰广告展示与其它业务逻辑；不写常驻规则。
//

#import "FLEXingMotionAdShield.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <string.h>
#import "FLEXingAppConfig.h"
#import "FLEXingAdControlHeuristics.h"
#import "FLEXingElementPriors.h"

#pragma mark - 运行时钩子记录

@interface FLEXingMotionHookRecord : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP original;
@property (nonatomic, assign) IMP replacement;
@end

@implementation FLEXingMotionHookRecord
@end

static NSRecursiveLock *gMotionShieldLock = nil;
static NSMutableArray<FLEXingMotionHookRecord *> *gMotionHooks = nil;
static BOOL gMotionShieldEnabled = NO;
static NSString *gMotionShieldBundleID = nil;
static BOOL gMotionShieldDyldRegistered = NO;

/// 懒初始化锁与钩子记录表（+initialize 在子类 / 动态子类场景下容易出岔子，统一走 dispatch_once）。
static void FLEXingMotionEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gMotionShieldLock = [NSRecursiveLock new];
        gMotionHooks = [NSMutableArray array];
    });
}

// 吞掉传感器启动调用用的空实现（按参数个数 / 参数类型分别准备，避免 ARC 误把 NSInteger 当对象）。
static IMP gNoopVoid0 = NULL;
static IMP gNoopVoid1Obj = NULL;
static IMP gNoopVoid1Int = NULL;
static IMP gNoopVoid2Obj = NULL;
static IMP gNoopVoid3Obj = NULL;
static IMP gNoopVoid2IntObj = NULL;
static IMP gNoopVoidIntObjObj = NULL;

// 系统摇动手势：只吞 UIEventSubtypeMotionShake，其余事件原样转发。
static IMP gMotionEndedOriginal = NULL;

static void FLEXingMotionPrepareNoopIMPs(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gNoopVoid0 = imp_implementationWithBlock(^(__unsafe_unretained id selfObj) {});
        gNoopVoid1Obj = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                      __unsafe_unretained id arg1) {});
        gNoopVoid1Int = imp_implementationWithBlock(^(__unsafe_unretained id selfObj, NSInteger arg1) {});
        gNoopVoid2Obj = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                      __unsafe_unretained id arg1,
                                                      __unsafe_unretained id arg2) {});
        gNoopVoid3Obj = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                      __unsafe_unretained id arg1,
                                                      __unsafe_unretained id arg2,
                                                      __unsafe_unretained id arg3) {});
        gNoopVoid2IntObj = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                         NSInteger arg1,
                                                         __unsafe_unretained id arg2) {});
        gNoopVoidIntObjObj = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                           NSInteger arg1,
                                                           __unsafe_unretained id arg2,
                                                           __unsafe_unretained id arg3) {});
    });
}

static void FLEXingMotionSwallowMethodLocked(Class cls, NSString *selectorName, IMP replacement) {
    if (!cls || selectorName.length == 0 || !replacement) return;
    SEL sel = NSSelectorFromString(selectorName);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    for (FLEXingMotionHookRecord *record in gMotionHooks) {
        if (record.method == method) return;
    }
    FLEXingMotionHookRecord *record = [FLEXingMotionHookRecord new];
    record.label = selectorName;
    record.method = method;
    record.original = method_getImplementation(method);
    record.replacement = replacement;
    method_setImplementation(method, replacement);
    [gMotionHooks addObject:record];
}

/// CoreMotion 的传感器启动入口。CMMotionManager 可能由广告 SDK 延迟 dlopen CoreMotion 才出现，
/// 所以这里可以被 dyld 加载回调重复调用（幂等，已装的直接跳过）。
static void FLEXingMotionInstallCoreMotionHooksLocked(void) {
    Class motionClass = objc_getClass("CMMotionManager");
    if (!motionClass) return;
    FLEXingMotionSwallowMethodLocked(motionClass, @"startAccelerometerUpdates", gNoopVoid0);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startAccelerometerUpdatesToQueue:withHandler:", gNoopVoid2Obj);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startGyroUpdates", gNoopVoid0);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startGyroUpdatesToQueue:withHandler:", gNoopVoid2Obj);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startDeviceMotionUpdates", gNoopVoid0);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startDeviceMotionUpdatesToQueue:withHandler:", gNoopVoid2Obj);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startDeviceMotionUpdatesUsingReferenceFrame:", gNoopVoid1Int);
    FLEXingMotionSwallowMethodLocked(motionClass, @"startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:", gNoopVoidIntObjObj);
}

/// 系统摇动手势（-motionEnded:withEvent: 的 UIEventSubtypeMotionShake）。UIResponder 的实现
/// 会被所有响应者继承，所以在 UIResponder 上装一次即可覆盖广告 VC / 广告视图的摇动回调。
static void FLEXingMotionInstallShakeGestureHookLocked(void) {
    if (gMotionEndedOriginal) return;
    SEL sel = @selector(motionEnded:withEvent:);
    Method method = class_getInstanceMethod(UIResponder.class, sel);
    if (!method) return;
    IMP original = method_getImplementation(method);
    void (^block)(__unsafe_unretained id, UIEventSubtype, __unsafe_unretained UIEvent *) =
        ^(__unsafe_unretained id selfObj, UIEventSubtype motion, __unsafe_unretained UIEvent *event) {
            if (motion == UIEventSubtypeMotionShake) return;
            if (gMotionEndedOriginal) {
                ((void (*)(id, SEL, UIEventSubtype, UIEvent *))gMotionEndedOriginal)(selfObj, sel, motion, event);
            }
        };
    IMP replacement = imp_implementationWithBlock(block);
    if (!replacement) return;
    gMotionEndedOriginal = original;
    FLEXingMotionHookRecord *record = [FLEXingMotionHookRecord new];
    record.label = @"UIResponder.motionEnded:withEvent:";
    record.method = method;
    record.original = original;
    record.replacement = replacement;
    method_setImplementation(method, replacement);
    [gMotionHooks addObject:record];
}

static void FLEXingMotionImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!gMotionShieldEnabled) return;
    FLEXingMotionEnsureState();
    [gMotionShieldLock lock];
    if (gMotionShieldEnabled) {
        FLEXingMotionInstallCoreMotionHooksLocked();
    }
    [gMotionShieldLock unlock];
}

#pragma mark - 类名 / 触发入口扫描

static BOOL FLEXingMotionClassInMainBundle(Class cls) {
    if (!cls) return NO;
    const char *image = class_getImageName(cls);
    if (!image) return NO;
    if (strstr(image, "/System/Library/") || strstr(image, "/usr/lib")) return NO;
    NSString *path = [NSString stringWithUTF8String:image];
    if (path.length == 0) return NO;
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    if (bundlePath.length == 0) return YES;
    return [path hasPrefix:bundlePath];
}

/// 把类名里的运动语义词翻成人读的传感器名，供 ADS 展示「靠什么识别出来的」。
static NSArray<NSString *> *FLEXingMotionSignalsForClassName(NSString *className) {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"shake": @"摇一摇", @"shaking": @"摇一摇", @"shaker": @"摇一摇", @"yaoyao": @"摇一摇",
            @"gyro": @"陀螺仪", @"gyroscope": @"陀螺仪",
            @"accelerometer": @"加速度计", @"accelerometers": @"加速度计", @"acceleration": @"加速度计",
            @"devicemotion": @"设备运动", @"motion": @"设备运动",
            @"twist": @"旋转/扭动", @"tilt": @"倾斜",
            @"sensor": @"传感器", @"sensors": @"传感器",
            @"vibrate": @"震动", @"vibration": @"震动",
            @"gravity": @"重力", @"gravitysensor": @"重力"
        };
    });
    NSMutableArray<NSString *> *signals = [NSMutableArray array];
    for (NSString *token in [FLEXingElementPriors classTokensForName:className]) {
        NSString *signal = map[token];
        if (signal && ![signals containsObject:signal]) [signals addObject:signal];
    }
    return signals;
}

/// 枚举类的实例 / 类方法，挑出传感器启动 / 摇动触发入口，并给出可选屏蔽的推荐动作。
static NSArray<NSDictionary<NSString *, id> *> *FLEXingMotionTriggerRows(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) return @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSInteger pass = 0; pass < 2; pass++) {
        Class target = pass == 0 ? cls : object_getClass(cls);
        unsigned int count = 0;
        Method *methods = class_copyMethodList(target, &count);
        if (!methods) continue;
        for (unsigned int i = 0; i < count && rows.count < 6; i++) {
            NSString *sel = NSStringFromSelector(method_getName(methods[i]));
            if (sel.length == 0 || [seen containsObject:sel]) continue;
            if (![FLEXingAdControlHeuristics selectorLooksLikeMotionTrigger:sel]) continue;
            NSString *lower = sel.lowercaseString;
            if ([lower hasPrefix:@"init"] || [lower hasPrefix:@"dealloc"] ||
                [lower hasPrefix:@"shared"] || [lower hasPrefix:@".cxx_destruct"] ||
                [lower hasPrefix:@"setdelegate"] || [lower hasPrefix:@"addobserver"] ||
                [lower hasPrefix:@"removeobserver"] || [lower hasPrefix:@"setframe"]) continue;
            const char *encC = method_getTypeEncoding(methods[i]);
            NSString *enc = encC ? [NSString stringWithUTF8String:encC] : @"";
            if (enc.length == 0) continue;
            unichar ret = [enc characterAtIndex:0];
            NSString *suggested = nil;
            if (ret == 'v') {
                suggested = @"Skip";
            } else if (ret == 'B' || ret == 'c') {
                suggested = @"ReturnValue:NO";
            } else if (ret == '@') {
                if (enc.length > 1 && [enc characterAtIndex:1] == '?') continue;   // 返回 block 的方法拦截会崩
                suggested = @"ReturnValue:nil";
            } else if (ret == 'q' || ret == 'i' || ret == 'I' || ret == 'Q' || ret == 'l' ||
                       ret == 'L' || ret == 's' || ret == 'S' || ret == 'f' || ret == 'd') {
                suggested = @"ReturnValue:0";
            }
            if (!suggested) continue;
            [seen addObject:sel];
            [rows addObject:@{
                @"selector": sel,
                @"typeEncoding": enc,
                @"isClassMethod": @(pass == 1),
                @"suggestedAction": suggested,
                @"optional": @YES
            }];
        }
        free(methods);
    }
    return rows;
}

@implementation FLEXingMotionAdShield

+ (instancetype)sharedShield {
    static FLEXingMotionAdShield *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [FLEXingMotionAdShield new]; });
    return shared;
}

+ (BOOL)classNameLooksLikeMotionAd:(NSString *)className {
    return [FLEXingAdControlHeuristics classNameLooksLikeMotionAd:className];
}

+ (NSArray<NSString *> *)detectedMotionAdClassNames {
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (unsigned int i = 0; i < classCount; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (!cls) continue;
            if (!FLEXingMotionClassInMainBundle(cls)) continue;
            NSString *name = NSStringFromClass(cls);
            if (name.length == 0 || [seen containsObject:name]) continue;
            if (![self classNameLooksLikeMotionAd:name]) continue;
            [seen addObject:name];
            [names addObject:name];
        }
    }
    free(classes);
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

+ (NSDictionary<NSString *, id> *)analysisReport {
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSArray<NSString *> *names = [self detectedMotionAdClassNames];
    NSMutableArray<NSDictionary<NSString *, id> *> *classRows = [NSMutableArray array];
    for (NSString *name in names) {
        if (classRows.count >= 60) break;
        [classRows addObject:@{
            @"className": name,
            @"signals": FLEXingMotionSignalsForClassName(name) ?: @[],
            @"triggers": FLEXingMotionTriggerRows(name) ?: @[]
        }];
    }
    BOOL detected = classRows.count > 0;
    BOOL shieldEnabled = FLEXingIsAdMotionShieldEnabledForBundle(bundleID);
    NSMutableArray<NSString *> *recommendations = [NSMutableArray array];
    if (detected) {
        [recommendations addObject:
            @"ADS 识别到摇一摇 / 传感器互动广告类：它们靠加速度计 / 陀螺仪 / 设备运动或系统摇动手势触发跳转外部 App。"
            @"这是可选屏蔽：在 ADS 页右上角「摇一摇屏蔽」或 App 设置里开启后，插件停止本 App 的传感器启动调用并屏蔽系统摇动手势，"
            @"广告仍可正常展示；关闭即还原。triggers 里列出的方法也可单独生成规则，只拦某一个入口。"];
    } else {
        [recommendations addObject:
            @"本次快照未在 App 自身镜像里发现摇一摇 / 传感器互动广告类；若广告实际是 H5/WebView 内摇一摇，见 webViews 说明。"];
    }
    return @{
        @"detected": @(detected),
        @"shieldOptional": @YES,
        @"shieldEnabled": @(shieldEnabled),
        @"sensors": @[@"accelerometer", @"gyroscope", @"devicemotion", @"motionShakeGesture"],
        @"classCount": @(classRows.count),
        @"classes": classRows,
        @"recommendations": recommendations,
        @"note": @"摇一摇 / 传感器互动识别只看 App 自身镜像里的类名（广告语境 + 运动 / 传感器语义词）；系统类 CMMotionManager 不会被当成广告类，也不会生成规则。屏蔽由「摇一摇屏蔽」开关执行，不写常驻规则。"
    };
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;
    FLEXingMotionEnsureState();
    BOOL allowed = FLEXingIsPatchesEnabled(bundleIdentifier) &&
                   FLEXingIsAdMotionShieldEnabledForBundle(bundleIdentifier);
    if (!allowed) {
        [self stop];
        return;
    }
    BOOL shouldRegisterDyld = NO;
    [gMotionShieldLock lock];
    gMotionShieldEnabled = YES;
    gMotionShieldBundleID = [bundleIdentifier copy];
    FLEXingMotionPrepareNoopIMPs();
    FLEXingMotionInstallShakeGestureHookLocked();
    FLEXingMotionInstallCoreMotionHooksLocked();
    if (!gMotionShieldDyldRegistered) {
        gMotionShieldDyldRegistered = YES;
        shouldRegisterDyld = YES;
    }
    [gMotionShieldLock unlock];

    if (shouldRegisterDyld) {
        // 注册时 dyld 会对已加载 image 立刻同步回调一遍；回调里只做幂等的补装，不会重入 startForBundle。
        _dyld_register_func_for_add_image(FLEXingMotionImageAdded);
    }
}

- (void)stop {
    FLEXingMotionEnsureState();
    [gMotionShieldLock lock];
    gMotionShieldEnabled = NO;
    gMotionShieldBundleID = nil;
    for (FLEXingMotionHookRecord *record in gMotionHooks) {
        if (!record.method) continue;
        // 只还原仍然指向本模块替换 IMP 的方法，避免覆盖其它模块后来装的钩子。
        if (method_getImplementation(record.method) == record.replacement) {
            method_setImplementation(record.method, record.original);
        }
    }
    [gMotionHooks removeAllObjects];
    gMotionEndedOriginal = NULL;
    [gMotionShieldLock unlock];
}

- (NSDictionary<NSString *, id> *)diagnostics {
    FLEXingMotionEnsureState();
    [gMotionShieldLock lock];
    NSMutableArray<NSString *> *hooks = [NSMutableArray array];
    for (FLEXingMotionHookRecord *record in gMotionHooks) {
        if (record.label.length > 0) [hooks addObject:record.label];
    }
    BOOL enabled = gMotionShieldEnabled;
    NSString *bundleID = gMotionShieldBundleID ?: @"";
    [gMotionShieldLock unlock];
    return @{
        @"enabled": @(enabled),
        @"bundle": bundleID,
        @"hooks": hooks,
        @"detectedClassCount": @([self.class detectedMotionAdClassNames].count)
    };
}

@end
