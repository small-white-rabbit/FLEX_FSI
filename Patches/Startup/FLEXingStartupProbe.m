#import "FLEXingStartupProbe.h"
#import "../../Shared/Startup/FLEXingStartupStore.h"
#import "../../Shared/Startup/FLEXingStartupProtocol.h"
#import <CoreFoundation/CoreFoundation.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <sys/file.h>

static uint64_t FLEXingStartupMonotonicNS(void) {
    static mach_timebase_info_data_t info;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ mach_timebase_info(&info); });
    uint64_t ticks = mach_absolute_time();
    return (uint64_t)(((__uint128_t)ticks * info.numer) / info.denom);
}

static NSString *FLEXingStartupUUID(void) {
    return NSUUID.UUID.UUIDString.lowercaseString;
}

@interface FLEXingStartupProbe ()
@property (nonatomic, assign, getter=isActive) BOOL active;
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *processStartID;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *eventsPath;
@property (nonatomic, copy) NSDictionary *configuration;
@property (nonatomic, assign) uint64_t sequence;
@property (nonatomic, assign) uint64_t processStartNS;
@property (nonatomic, assign) NSTimeInterval stopAt;
@property (nonatomic, strong) dispatch_queue_t writeQueue;
@property (nonatomic, strong) NSRegularExpression *countdownExpression;
@property (nonatomic, assign) uint64_t lastNotifyNS;
@property (nonatomic, strong) NSMutableSet<NSString *> *seenViewTokens;
@property (nonatomic, strong) NSMutableSet<NSString *> *candidateViewTokens;
@property (nonatomic, strong) NSMutableSet<NSString *> *candidateControllerTokens;
@end

static void FLEXingStartupProbeConfigurationChanged(CFNotificationCenterRef center,
                                                       void *observer,
                                                       CFStringRef name,
                                                       const void *object,
                                                       CFDictionaryRef userInfo) {
    FLEXingStartupProbe *probe = (__bridge FLEXingStartupProbe *)observer;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *configuration = [FLEXingStartupStore configurationForCurrentProcess];
        BOOL enabled = [configuration[FLEXingStartupKeyEnabled] boolValue];
        if (!enabled) [probe stopWithReason:@"manager_disabled_session"];
    });
}

@implementation FLEXingStartupProbe

+ (instancetype)sharedProbe {
    static FLEXingStartupProbe *probe;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ probe = [FLEXingStartupProbe new]; });
    return probe;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _writeQueue = dispatch_queue_create("com.flexing.startup.probe.write", DISPATCH_QUEUE_SERIAL);
        _processStartID = FLEXingStartupUUID();
        _processStartNS = FLEXingStartupMonotonicNS();
        _bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        _countdownExpression = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]{1,3}$" options:0 error:nil];
        _seenViewTokens = [NSMutableSet set];
        _candidateViewTokens = [NSMutableSet set];
        _candidateControllerTokens = [NSMutableSet set];
    }
    return self;
}

- (BOOL)startIfConfigured {
    if (self.active) return YES;
    if (self.bundleID.length == 0 || [self.bundleID hasPrefix:@"com.apple."]) return NO;

    NSDictionary *config = [FLEXingStartupStore configurationForCurrentProcess];
    BOOL automatic = [config[FLEXingStartupKeyAutomatic] boolValue];
    BOOL manualArmed = [config[FLEXingStartupKeyManualArmed] boolValue];
    NSTimeInterval manualExpiry = [config[FLEXingStartupKeyManualExpiresAt] doubleValue];
    if (manualArmed && manualExpiry > 0 && manualExpiry < NSDate.date.timeIntervalSince1970) manualArmed = NO;
    if (!automatic && !manualArmed) return NO;
    if (![config[FLEXingStartupKeyEnabled] boolValue]) return NO;

    self.configuration = config;
    self.eventsPath = [FLEXingStartupStore eventsPathForBundleIdentifier:self.bundleID];
    if (self.eventsPath.length == 0) return NO;
    self.sessionID = FLEXingStartupUUID();
    self.sequence = 0;
    self.stopAt = NSDate.date.timeIntervalSince1970 + MAX(5.0, MIN(120.0, [config[FLEXingStartupKeyCaptureDuration] doubleValue] ?: 30.0));
    self.active = YES;

    if (manualArmed && !automatic) {
        NSMutableDictionary *consumed = [config mutableCopy];
        consumed[FLEXingStartupKeyManualArmed] = @NO;
        [FLEXingStartupStore saveConfigurationForCurrentProcess:consumed error:nil];
    }

    [self recordEvent:@"PROCESS" type:@"PROBE_STARTED" object:nil payload:@{
        @"mode": automatic ? @"automatic" : @"manual",
        @"deepCapture": @([config[FLEXingStartupKeyDeepCapture] boolValue]),
        @"processName": NSProcessInfo.processInfo.processName ?: @"",
        @"captureDuration": @(MAX(5.0, MIN(120.0, [config[FLEXingStartupKeyCaptureDuration] doubleValue] ?: 30.0)))
    }];
    [self recordEvent:@"PROCESS" type:@"PROCESS_START_OBSERVED" object:nil payload:@{
        @"executable": NSProcessInfo.processInfo.arguments.firstObject ?: @"",
        @"bundlePath": NSBundle.mainBundle.bundlePath ?: @""
    }];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(_applicationDidFinishLaunching:) name:UIApplicationDidFinishLaunchingNotification object:nil];
    [nc addObserver:self selector:@selector(_applicationDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(_applicationWillResignActive:) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(_applicationDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(_applicationWillTerminate:) name:UIApplicationWillTerminateNotification object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge const void *)self,
                                    FLEXingStartupProbeConfigurationChanged,
                                    (__bridge CFStringRef)FLEXingStartupConfigurationChangedNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((self.stopAt - NSDate.date.timeIntervalSince1970) * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.active) [self stopWithReason:@"capture_timeout"];
    });
    return YES;
}

- (BOOL)isDeepCaptureEnabled {
    return self.active && [self.configuration[FLEXingStartupKeyDeepCapture] boolValue];
}

- (void)_applicationDidFinishLaunching:(NSNotification *)note {
    [self recordEvent:@"APP_LIFECYCLE" type:@"DID_FINISH_LAUNCHING" object:nil payload:nil];
}
- (void)_applicationDidBecomeActive:(NSNotification *)note {
    [self recordEvent:@"APP_LIFECYCLE" type:@"DID_BECOME_ACTIVE" object:nil payload:nil];
}
- (void)_applicationWillResignActive:(NSNotification *)note {
    [self recordEvent:@"APP_LIFECYCLE" type:@"WILL_RESIGN_ACTIVE" object:nil payload:nil];
}
- (void)_applicationDidEnterBackground:(NSNotification *)note {
    [self recordEvent:@"APP_LIFECYCLE" type:@"DID_ENTER_BACKGROUND" object:nil payload:nil];
}
- (void)_applicationWillTerminate:(NSNotification *)note {
    [self stopWithReason:@"application_will_terminate"];
}

- (void)recordEvent:(NSString *)category type:(NSString *)type object:(id)object payload:(NSDictionary *)payload {
    if (!self.active || category.length == 0 || type.length == 0) return;
    uint64_t sequence = 0;
    @synchronized (self) { sequence = ++self.sequence; }
    uint64_t now = FLEXingStartupMonotonicNS();
    NSString *className = object ? NSStringFromClass([object class]) : @"";
    NSString *token = object ? [NSString stringWithFormat:@"%p", object] : @"";
    NSMutableDictionary *event = [@{
        FLEXingStartupEventKeyProtocol: @(FLEXingStartupProtocolVersion),
        FLEXingStartupEventKeySessionID: self.sessionID ?: @"",
        FLEXingStartupEventKeyProcessStartID: self.processStartID ?: @"",
        FLEXingStartupEventKeyBundleID: self.bundleID ?: @"",
        FLEXingStartupEventKeyPID: @(getpid()),
        FLEXingStartupEventKeySequence: @(sequence),
        FLEXingStartupEventKeyMonotonicNS: @(now),
        @"elapsedNS": @(now >= self.processStartNS ? now - self.processStartNS : 0),
        FLEXingStartupEventKeyWallTime: @([NSDate date].timeIntervalSince1970),
        FLEXingStartupEventKeyCategory: category,
        FLEXingStartupEventKeyType: type,
        FLEXingStartupEventKeyObjectToken: token,
        FLEXingStartupEventKeyClassName: className,
        FLEXingStartupEventKeyPayload: payload ?: @{}
    } mutableCopy];
    if (!event[FLEXingStartupEventKeyPayload]) event[FLEXingStartupEventKeyPayload] = @{};

    dispatch_async(self.writeQueue, ^{
        NSError *error = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:event options:NSJSONWritingFragmentsAllowed error:&error];
        if (!data || self.eventsPath.length == 0) return;
        NSMutableData *line = [data mutableCopy];
        const uint8_t newline = '\n';
        [line appendBytes:&newline length:1];
        NSString *directory = self.eventsPath.stringByDeletingLastPathComponent;
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
        int fd = open(self.eventsPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
        if (fd >= 0) {
            flock(fd, LOCK_EX);
            struct stat fileStat;
            if (fstat(fd, &fileStat) == 0 && fileStat.st_size > 2 * 1024 * 1024) {
                // 防止长期自动探索无限增长；保留最新事件，不把截断后的日志伪装成完整历史。
                ftruncate(fd, 0);
                lseek(fd, 0, SEEK_END);
            }
            const uint8_t *bytes = line.bytes;
            size_t remaining = line.length;
            while (remaining > 0) {
                ssize_t written = write(fd, bytes, remaining);
                if (written <= 0) break;
                bytes += written;
                remaining -= (size_t)written;
            }
            flock(fd, LOCK_UN);
            close(fd);
            [self _postEventNotificationThrottled];
        }
    });
}

- (void)_postEventNotificationThrottled {
    uint64_t now = FLEXingStartupMonotonicNS();
    if (self.lastNotifyNS && now - self.lastNotifyNS < 300000000ULL) return;
    self.lastNotifyNS = now;
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)FLEXingStartupEventNotification, NULL, NULL, YES);
}

- (void)recordView:(UIView *)view {
    if (![self isDeepCaptureEnabled] || !view || !NSThread.isMainThread) return;
    NSString *token = [NSString stringWithFormat:@"%p", view];
    if (!view.window) {
        BOOL wasCandidate = NO;
        @synchronized (self.candidateViewTokens) { wasCandidate = [self.candidateViewTokens containsObject:token]; }
        if (wasCandidate) {
            [self recordEvent:@"VIEW" type:@"CANDIDATE_VIEW_LEFT_WINDOW" object:view payload:@{ @"className": NSStringFromClass(view.class) }];
            @synchronized (self.candidateViewTokens) { [self.candidateViewTokens removeObject:token]; }
            @synchronized (self.seenViewTokens) { [self.seenViewTokens removeObject:token]; }
        }
        return;
    }
    CGRect frame = [view convertRect:view.bounds toView:view.window];
    CGSize screen = UIScreen.mainScreen.bounds.size;
    BOOL fullScreenLike = frame.size.width >= screen.width * 0.78 && frame.size.height >= screen.height * 0.45;
    NSString *className = NSStringFromClass(view.class);
    NSString *lower = className.lowercaseString;
    BOOL nameHint = [lower containsString:@"splash"] || [lower containsString:@"launch"] ||
                    [lower containsString:@"advert"] || [lower containsString:@"banner"] || [lower containsString:@"adview"];
    NSString *candidateAncestorClass = nil;
    if (!fullScreenLike && !nameHint) {
        UIView *ancestor = view.superview;
        for (NSUInteger depth = 0; ancestor && depth < 8; depth++, ancestor = ancestor.superview) {
            NSString *ancestorName = NSStringFromClass(ancestor.class);
            NSString *ancestorLower = ancestorName.lowercaseString;
            CGRect ancestorFrame = [ancestor convertRect:ancestor.bounds toView:view.window];
            BOOL ancestorLarge = ancestorFrame.size.width >= screen.width * 0.78 && ancestorFrame.size.height >= screen.height * 0.45;
            BOOL ancestorHint = [ancestorLower containsString:@"splash"] || [ancestorLower containsString:@"launch"] ||
                                [ancestorLower containsString:@"advert"] || [ancestorLower containsString:@"adview"];
            if (ancestorLarge || ancestorHint) { candidateAncestorClass = ancestorName; break; }
        }
        if (candidateAncestorClass.length == 0) return;
    }
    @synchronized (self.seenViewTokens) {
        if ([self.seenViewTokens containsObject:token]) return;
        if (self.seenViewTokens.count >= 512) [self.seenViewTokens removeAllObjects];
        [self.seenViewTokens addObject:token];
    }

    @synchronized (self.candidateViewTokens) {
        if (self.candidateViewTokens.count >= 512) [self.candidateViewTokens removeAllObjects];
        [self.candidateViewTokens addObject:token];
    }
    UIViewController *controller = nil;
    UIResponder *responder = view.nextResponder;
    for (NSUInteger depth = 0; responder && depth < 16; depth++, responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) { controller = (UIViewController *)responder; break; }
    }
    NSMutableDictionary *payload = [@{
        @"frame": NSStringFromCGRect(frame),
        @"bounds": NSStringFromCGRect(view.bounds),
        @"alpha": @(view.alpha),
        @"hidden": @(view.hidden),
        @"fullScreenLike": @(fullScreenLike),
        @"nameHint": @(nameHint),
        @"candidateAncestorClass": candidateAncestorClass ?: @"",
        @"parentClass": view.superview ? NSStringFromClass(view.superview.class) : @"",
        @"windowClass": view.window ? NSStringFromClass(view.window.class) : @""
    } mutableCopy];
    if (controller) {
        NSString *controllerToken = [NSString stringWithFormat:@"vc-%p", controller];
        @synchronized (self.candidateControllerTokens) {
            if (self.candidateControllerTokens.count >= 256) [self.candidateControllerTokens removeAllObjects];
            [self.candidateControllerTokens addObject:controllerToken];
        }
        payload[@"responderControllerClass"] = NSStringFromClass(controller.class);
        if (fullScreenLike || nameHint) {
            payload[@"controllerClassChain"] = [self _classChainForClass:controller.class maxDepth:5];
            payload[@"controllerSelectorCandidates"] = [self _selectorMetadataForClass:controller.class limit:40];
        }
    }
    [self recordEvent:@"VIEW" type:@"CANDIDATE_VIEW_VISIBLE" object:view payload:payload];
}

- (void)recordViewController:(UIViewController *)viewController {
    if (![self isDeepCaptureEnabled] || !viewController || !NSThread.isMainThread) return;
    NSString *className = NSStringFromClass(viewController.class);
    NSString *lower = className.lowercaseString;
    BOOL nameHint = [lower containsString:@"splash"] || [lower containsString:@"launch"] || [lower containsString:@"advert"] || [lower containsString:@"adpage"];
    if (!nameHint && viewController.presentingViewController == nil && viewController.parentViewController != nil) return;
    NSString *token = [NSString stringWithFormat:@"vc-%p", viewController];
    @synchronized (self.seenViewTokens) {
        if ([self.seenViewTokens containsObject:token]) return;
        if (self.seenViewTokens.count >= 512) [self.seenViewTokens removeAllObjects];
        [self.seenViewTokens addObject:token];
    }
    NSString *controllerToken = [NSString stringWithFormat:@"vc-%p", viewController];
    @synchronized (self.candidateControllerTokens) { [self.candidateControllerTokens addObject:controllerToken]; }
    [self recordEvent:@"CONTROLLER" type:@"VIEW_DID_APPEAR" object:viewController payload:@{
        @"classChain": [self _classChainForClass:viewController.class maxDepth:5],
        @"selectorCandidates": [self _selectorMetadataForClass:viewController.class limit:40],
        @"presented": @(viewController.presentingViewController != nil)
    }];
}

- (void)recordViewControllerDidDisappear:(UIViewController *)viewController {
    if (![self isDeepCaptureEnabled] || !viewController || !NSThread.isMainThread) return;
    NSString *token = [NSString stringWithFormat:@"vc-%p", viewController];
    BOOL wasCandidate = NO;
    @synchronized (self.candidateControllerTokens) { wasCandidate = [self.candidateControllerTokens containsObject:token]; }
    if (!wasCandidate) return;
    [self recordEvent:@"CONTROLLER" type:@"CANDIDATE_CONTROLLER_DID_DISAPPEAR" object:viewController payload:@{
        @"className": NSStringFromClass(viewController.class)
    }];
    @synchronized (self.candidateControllerTokens) { [self.candidateControllerTokens removeObject:token]; }
    @synchronized (self.seenViewTokens) { [self.seenViewTokens removeObject:token]; }
}

- (void)recordLabel:(UILabel *)label text:(NSString *)text {
    if (![self isDeepCaptureEnabled] || !label || ![text isKindOfClass:NSString.class] || text.length == 0) return;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange range = NSMakeRange(0, trimmed.length);
    if (![self.countdownExpression firstMatchInString:trimmed options:0 range:range]) return;
    NSInteger value = trimmed.integerValue;
    if (value < 0 || value > 999) return;

    // 只记录位于全屏/广告候选容器内部的纯数字 Label，避免收集普通页面计数、
    // 消息未读数等无关信息。不会保存 Label 的任意业务文本。
    UIView *ancestor = label.superview;
    NSString *candidateAncestor = nil;
    for (NSUInteger depth = 0; ancestor && depth < 10; depth++, ancestor = ancestor.superview) {
        NSString *name = NSStringFromClass(ancestor.class).lowercaseString;
        CGRect frame = ancestor.window ? [ancestor convertRect:ancestor.bounds toView:ancestor.window] : ancestor.frame;
        CGSize screen = UIScreen.mainScreen.bounds.size;
        BOOL large = frame.size.width >= screen.width * 0.78 && frame.size.height >= screen.height * 0.45;
        BOOL hint = [name containsString:@"splash"] || [name containsString:@"launch"] ||
                    [name containsString:@"advert"] || [name containsString:@"adview"];
        if (large || hint) { candidateAncestor = NSStringFromClass(ancestor.class); break; }
    }
    if (candidateAncestor.length == 0) return;
    [self recordEvent:@"COUNTDOWN" type:@"NUMERIC_LABEL_CHANGED" object:label payload:@{
        @"numericValue": @(value),
        @"labelClass": NSStringFromClass(label.class),
        @"candidateAncestorClass": candidateAncestor,
        @"superviewClass": label.superview ? NSStringFromClass(label.superview.class) : @"",
        @"frame": NSStringFromCGRect(label.frame)
    }];
}

- (NSArray<NSString *> *)_classChainForClass:(Class)cls maxDepth:(NSUInteger)maxDepth {
    NSMutableArray *chain = [NSMutableArray array];
    for (NSUInteger depth = 0; cls && depth < maxDepth; depth++, cls = class_getSuperclass(cls)) {
        NSString *name = NSStringFromClass(cls);
        if (name.length) [chain addObject:name];
    }
    return chain;
}

- (NSArray<NSDictionary *> *)_selectorMetadataForClass:(Class)cls limit:(NSUInteger)limit {
    NSMutableArray *items = [NSMutableArray array];
    Class cursor = cls;
    for (NSUInteger depth = 0; cursor && depth < 2 && items.count < limit; depth++, cursor = class_getSuperclass(cursor)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cursor, &count);
        for (unsigned int i = 0; methods && i < count && items.count < limit; i++) {
            SEL selector = method_getName(methods[i]);
            NSString *name = NSStringFromSelector(selector);
            if (name.length == 0) continue;
            // 仅记录方法元数据，不调用宿主方法。
            [items addObject:@{ @"owner": NSStringFromClass(cursor), @"selector": name,
                                @"argumentCount": @(method_getNumberOfArguments(methods[i])) }];
        }
        if (methods) free(methods);
    }
    return items;
}

- (void)stopWithReason:(NSString *)reason {
    if (!self.active) return;
    [self recordEvent:@"PROCESS" type:@"PROBE_FINISHED" object:nil payload:@{ @"reason": reason ?: @"unknown" }];
    self.active = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self,
                                       (__bridge CFStringRef)FLEXingStartupConfigurationChangedNotification,
                                       NULL);
}

@end

BOOL FLEXingStartupProbeStartIfConfigured(void) { return [[FLEXingStartupProbe sharedProbe] startIfConfigured]; }
BOOL FLEXingStartupProbeIsActive(void) { return [FLEXingStartupProbe sharedProbe].isActive; }
BOOL FLEXingStartupProbeDeepCaptureEnabled(void) { return [[FLEXingStartupProbe sharedProbe] isDeepCaptureEnabled]; }
void FLEXingStartupProbeRecordView(UIView *view) { [[FLEXingStartupProbe sharedProbe] recordView:view]; }
void FLEXingStartupProbeRecordViewController(UIViewController *viewController) { [[FLEXingStartupProbe sharedProbe] recordViewController:viewController]; }
void FLEXingStartupProbeRecordViewControllerDidDisappear(UIViewController *viewController) { [[FLEXingStartupProbe sharedProbe] recordViewControllerDidDisappear:viewController]; }
void FLEXingStartupProbeRecordLabel(UILabel *label, NSString *text) { [[FLEXingStartupProbe sharedProbe] recordLabel:label text:text]; }
