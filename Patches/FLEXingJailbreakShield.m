//
//  FLEXingJailbreakShield.m
//  FlexPatch — 开关式越狱检测屏蔽
//
//  与 FLEXingMotionAdShield 同构：用户显式打开本 App 的「越狱检测屏蔽」开关后，
//  才安装下面这些进程内钩子；关闭 / 撤销授权 / 热重载即还原，不写常驻规则。
//  C 层文件路径过滤复用 FLEXingPackRuntime 的原子过滤表（本模块把内置隐藏路径并入），
//  避免对 stat / lstat / access / fopen / opendir / getenv 重复挂钩子。
//

#import "FLEXingJailbreakShield.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <string.h>
#import <strings.h>
#import <stdlib.h>
#import <stdarg.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <pthread.h>
#import <sys/sysctl.h>
#import <sys/proc.h>
#import <sys/stat.h>
#import <sys/mount.h>
#import <sys/syscall.h>
#import <ifaddrs.h>
#import <limits.h>
#import <spawn.h>
#import <CoreFoundation/CoreFoundation.h>
#import "FLEXingAppConfig.h"
#import "FLEXingConfig.h"
#import "FLEXingPackManager.h"

#ifndef P_TRACED
#define P_TRACED 0x00080000
#endif

#pragma mark - 状态与钩子记录

@interface FLEXingJBSHookRecord : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP original;
@property (nonatomic, assign) IMP replacement;
@end

@implementation FLEXingJBSHookRecord
@end

static NSRecursiveLock *gJBSLock = nil;
static NSMutableArray<FLEXingJBSHookRecord *> *gJBSMethodHooks = nil;      // 显式 ObjC 钩子
static NSMutableArray<FLEXingJBSHookRecord *> *gJBSAutoMethodHooks = nil;  // 自动命中的越狱检测方法
static NSString *gJBSBundleID = nil;
static int gJBSActive = 0;                  // 原子读写：1 = 屏蔽生效中
static BOOL gJBSDyldCallbackRegistered = NO;
// 类 / 方法自动扫描时机：%ctor 阶段 ObjC 运行时尚未完成 dyld 初始化，强行 objc_getClassList
// 会触发 Swift 类元数据过早实例化而崩溃（途虎 7.85 案例）。因此扫描一律推迟到
// UIApplicationMain 入口（或延时兜底）这类运行时完全就绪的时刻。
static int gJBSRuntimeReady = 0;
static int gJBSNeedsScan = 1;
static int gJBSRescanScheduled = 0;
static void FLEXingJBSPerformScanIfNeeded(void);

static void FLEXingJBSEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gJBSLock = [NSRecursiveLock new];
        gJBSMethodHooks = [NSMutableArray array];
        gJBSAutoMethodHooks = [NSMutableArray array];
    });
}

static inline BOOL FLEXingJBSIsActive(void) {
    return __atomic_load_n(&gJBSActive, __ATOMIC_ACQUIRE) != 0;
}

#pragma mark - 内置路径 / Scheme 的 C 表

static char **gJBSHiddenPathCStrings = NULL;
static int gJBSHiddenPathCount = 0;
static pthread_once_t gJBSPathTableOnce = PTHREAD_ONCE_INIT;

static void FLEXingJBSBuildPathTableOnce(void) {
    NSArray<NSString *> *paths = FLEXingJailbreakShieldHiddenPaths();
    NSUInteger count = paths.count;
    if (count == 0) return;
    char **items = (char **)calloc(count, sizeof(char *));
    if (!items) return;
    int written = 0;
    for (NSString *path in paths) {
        const char *utf8 = path.UTF8String;
        if (!utf8 || strlen(utf8) == 0) continue;
        items[written] = strdup(utf8);
        if (items[written]) written++;
    }
    gJBSHiddenPathCStrings = items;
    gJBSHiddenPathCount = written;
}

static void FLEXingJBSBuildPathTable(void) {
    pthread_once(&gJBSPathTableOnce, FLEXingJBSBuildPathTableOnce);
}

/// 插件自身路径豁免：FLEXing 的配置 / 规则 / 框架都在 jbroot 下，被藏掉连工具自己都读不到。
static BOOL FLEXingJBSIsExemptPath(const char *path) {
    if (!path) return YES;
    return strcasestr(path, "flexing") || strcasestr(path, "flexpatch") ||
           strcasestr(path, "libflex") || strcasestr(path, "flex.framework") ||
           strcasestr(path, "reflex");
}

/// C 层越狱路径判定：只匹配绝对路径；不区分大小写子串匹配；自身路径放行。
/// caller 为 C 钩子的调用方返回地址（ObjC 钩子传 NULL）：rootless 下 libroothide 的
/// `jbroot()` 会因 `stat("/var/jb")` 被藏而断言 abort，加载器 / 注入框架 / 自身工具 /
/// 系统运行时的调用必须放行，宿主 App 自己的调用照常隐藏。
static int FLEXingJBSCPathHidden(const char *path, void *caller) {
    if (!path || path[0] != '/') return 0;
    if (FLEXingJBSIsExemptPath(path)) return 0;
    int count = __atomic_load_n(&gJBSHiddenPathCount, __ATOMIC_ACQUIRE);
    if (count <= 0) return 0;
    for (int i = 0; i < count; i++) {
        char *item = gJBSHiddenPathCStrings[i];
        if (item && strcasestr(path, item) != NULL) {
            if (caller && FLEXingJBCCallerShouldBypassPathHiding(caller)) return 0;
            return 1;
        }
    }
    return 0;
}

static BOOL FLEXingJBSPathShouldHide(NSString * _Nullable path) {
    if (![path isKindOfClass:NSString.class] || path.length == 0) return NO;
    return FLEXingJBSCPathHidden(path.UTF8String, NULL) != 0;
}

static BOOL FLEXingJBSSchemeShouldHide(NSURL * _Nullable url) {
    if (![url isKindOfClass:NSURL.class]) return NO;
    NSString *absolute = url.absoluteString.lowercaseString;
    if (absolute.length == 0) return NO;
    for (NSString *prefix in FLEXingJailbreakShieldHiddenSchemes()) {
        if (absolute.length >= prefix.length && [absolute hasPrefix:prefix.lowercaseString]) return YES;
    }
    return NO;
}

/// 镜像路径是否属于越狱 / 注入侧：dyld 枚举、类查找与类列表过滤共用。
static BOOL FLEXingJBSCImageHidden(const char *path) {
    if (!path || !path[0]) return NO;
    static const char *tokens[] = {
        "/var/jb", ".jbroot", "jbroot", "tweakinject", "mobilesubstrate", "substrate",
        "substitute", "libhooker", "ellekit", "cydia", "sileo", "zebra", "filza",
        "dopamine", "serotonin", "unc0ver", "checkra1n", "palera1n", "taurine",
        "odyssey", "procursus", "trollstore", "rocketbootstrap", "bfdecrypt",
        "sbinject", "pspawn", "cycript", "frida", "libjailbreak", "jailbreakd",
        "launchdhooks", "flexing", "libflex", "libreflex", "dynamiclibraries",
    };
    for (size_t i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        if (strcasestr(path, tokens[i]) != NULL) return YES;
    }
    return NO;
}

/// dlsym 需要隐藏的越狱 / hook 符号。
static BOOL FLEXingJBSSymbolHidden(const char *symbol) {
    if (!symbol || !symbol[0]) return NO;
    static const char *tokens[] = {
        "mshook", "substrate", "substitute", "cydia", "sileo", "ellekit", "libhooker",
        "jailbreak", "libjailbreak", "trollstore", "frida", "cycript", "sslkillswitch",
        "flexmanager", "flexing", "libflex", "flexexplorer", "flexwindow",
        "rocketbootstrap", "bfdecrypt", "pspawn", "sbinject",
    };
    for (size_t i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        if (strcasestr(symbol, tokens[i]) != NULL) return YES;
    }
    return NO;
}

static BOOL FLEXingJBSNameLooksSuspicious(NSString * _Nullable name) {
    if (![name isKindOfClass:NSString.class] || name.length == 0) return NO;
    NSString *lower = name.lowercaseString;
    if ([lower hasPrefix:@"flex"]) return YES;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"jailbreak", @"jailbroken", @"prisonbreak", @"cydia", @"sileo",
                   @"substrate", @"substitute", @"tweakinject", @"ellekit", @"libhooker",
                   @"flexing", @"trollstore", @"frida", @"cycript", @"libjailbreak"];
    });
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

static BOOL FLEXingJBSNameLooksSuspiciousC(const char *name) {
    if (!name || !name[0]) return NO;
    if (strncasecmp(name, "flex", 4) == 0) return YES;
    static const char *tokens[] = {
        "jailbreak", "jailbroken", "prisonbreak", "cydia", "sileo", "substrate",
        "substitute", "tweakinject", "ellekit", "libhooker", "flexing",
        "trollstore", "frida", "cycript", "libjailbreak",
    };
    for (size_t i = 0; i < sizeof(tokens) / sizeof(tokens[0]); i++) {
        if (strcasestr(name, tokens[i]) != NULL) return YES;
    }
    return NO;
}

static int FLEXingJBSDladdrRaw(const void *address, Dl_info *info);
static const char *FLEXingJBSClassGetImageNameRaw(Class cls);

/// 调用方是否位于插件自身镜像（FLEXing.dylib / libFLEX / Reflex）。
/// 插件自己查 FLEX 类、查 MSHookFunction 必须放行，否则会把工具自身弄坏。
static BOOL FLEXingJBSAddressIsOwnTweak(void *address) {
    if (!address) return NO;
    Dl_info info;
    if (FLEXingJBSDladdrRaw(address, &info) == 0 || !info.dli_fname) return NO;
    const char *name = info.dli_fname;
    return strcasestr(name, "flexing") || strcasestr(name, "libflex") ||
           strcasestr(name, "flex.framework") || strcasestr(name, "reflex");
}

static BOOL FLEXingJBSClassIsFromHiddenImage(Class cls) {
    if (!cls) return NO;
    const char *image = FLEXingJBSClassGetImageNameRaw(cls);
    if (!image) return NO;
    return FLEXingJBSCImageHidden(image);
}

#pragma mark - C 层附加钩子：open / openat / sysctl / dyld / dlsym / 类查找

typedef void (*FLEXingJBSMSHookFunctionFn)(void *, void *, void **);
typedef int (*FLEXingJBSOpenFn)(const char *, int, ...);
typedef int (*FLEXingJBSOpenatFn)(int, const char *, int, ...);
typedef int (*FLEXingJBSSysctlFn)(int *, u_int, void *, size_t *, void *, size_t);
typedef int (*FLEXingJBSSysctlbynameFn)(const char *, void *, size_t *, void *, size_t);
typedef uint32_t (*FLEXingJBSDyldImageCountFn)(void);
typedef const char *(*FLEXingJBSDyldGetImageNameFn)(uint32_t);
typedef const struct mach_header *(*FLEXingJBSDyldGetImageHeaderFn)(uint32_t);
typedef intptr_t (*FLEXingJBSDyldGetImageSlideFn)(uint32_t);
typedef void *(*FLEXingJBSDlsymFn)(void *, const char *);
typedef Class (*FLEXingJBSNSClassFromStringFn)(NSString *);
typedef Class (*FLEXingJBSObjcGetClassFn)(const char *);
typedef int (*FLEXingJBSObjcGetClassListFn)(Class *, int);
typedef Class *(*FLEXingJBSObjcCopyClassListFn)(unsigned int *);
typedef int (*FLEXingJBSFaccessatFn)(int, const char *, int, int);
typedef int (*FLEXingJBSFstatatFn)(int, const char *, struct stat *, int);
typedef ssize_t (*FLEXingJBSReadlinkFn)(const char *, char *, size_t);
typedef char *(*FLEXingJBSRealpathFn)(const char *, char *);
typedef int (*FLEXingJBSStatfsFn)(const char *, struct statfs *);
typedef long (*FLEXingJBSSyscallFn)(int, ...);
typedef pid_t (*FLEXingJBSForkFn)(void);
typedef int (*FLEXingJBSPosixSpawnFn)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                                      const posix_spawnattr_t *, char *const[], char *const[]);
typedef void *(*FLEXingJBSDlopenFn)(const char *, int);
typedef const char **(*FLEXingJBSCopyImageNamesFn)(unsigned int *);
typedef const char **(*FLEXingJBSCopyClassNamesForImageFn)(const char *, unsigned int *);
typedef const char *(*FLEXingJBSClassGetImageNameFn)(Class);
typedef int (*FLEXingJBSDladdrFn)(const void *, Dl_info *);
typedef CFDictionaryRef (*FLEXingJBSCopySystemProxySettingsFn)(void);
typedef int (*FLEXingJBSGetifaddrsFn)(struct ifaddrs **);
typedef int (*FLEXingJBSUIApplicationMainFn)(int, char **, id, id);

static BOOL gJBSCHooksInstalled = NO;
static FLEXingJBSOpenFn gOrigOpen = NULL;
static FLEXingJBSOpenatFn gOrigOpenat = NULL;
static FLEXingJBSSysctlFn gOrigSysctl = NULL;
static FLEXingJBSSysctlbynameFn gOrigSysctlbyname = NULL;
static FLEXingJBSDyldImageCountFn gOrigDyldImageCount = NULL;
static FLEXingJBSDyldGetImageNameFn gOrigDyldGetImageName = NULL;
static FLEXingJBSDyldGetImageHeaderFn gOrigDyldGetImageHeader = NULL;
static FLEXingJBSDyldGetImageSlideFn gOrigDyldGetImageSlide = NULL;
static FLEXingJBSDlsymFn gOrigDlsym = NULL;
static FLEXingJBSNSClassFromStringFn gOrigNSClassFromString = NULL;
static FLEXingJBSObjcGetClassFn gOrigObjcGetClass = NULL;
static FLEXingJBSObjcGetClassFn gOrigObjcLookUpClass = NULL;
static FLEXingJBSObjcGetClassListFn gOrigObjcGetClassList = NULL;
static FLEXingJBSObjcCopyClassListFn gOrigObjcCopyClassList = NULL;
static FLEXingJBSFaccessatFn gOrigFaccessat = NULL;
static FLEXingJBSFstatatFn gOrigFstatat = NULL;
static FLEXingJBSReadlinkFn gOrigReadlink = NULL;
static FLEXingJBSRealpathFn gOrigRealpath = NULL;
static FLEXingJBSStatfsFn gOrigStatfs = NULL;
static FLEXingJBSSyscallFn gOrigSyscall = NULL;
static FLEXingJBSForkFn gOrigFork = NULL;
static FLEXingJBSPosixSpawnFn gOrigPosixSpawn = NULL;
static FLEXingJBSPosixSpawnFn gOrigPosixSpawnp = NULL;
static FLEXingJBSDlopenFn gOrigDlopen = NULL;
static FLEXingJBSCopyImageNamesFn gOrigCopyImageNames = NULL;
static FLEXingJBSCopyClassNamesForImageFn gOrigCopyClassNamesForImage = NULL;
static FLEXingJBSClassGetImageNameFn gOrigClassGetImageName = NULL;
static FLEXingJBSDladdrFn gOrigDladdr = NULL;
static FLEXingJBSCopySystemProxySettingsFn gOrigCopySystemProxySettings = NULL;
static FLEXingJBSGetifaddrsFn gOrigGetifaddrs = NULL;

// ── open / openat：越狱路径直接 ENOENT ──────────────────────────────────────
static int FLEXingJBSOpen(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    return gOrigOpen ? gOrigOpen(path, oflag, mode) : -1;
}

static int FLEXingJBSOpenat(int dirfd, const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    return gOrigOpenat ? gOrigOpenat(dirfd, path, oflag, mode) : -1;
}

// ── sysctl / sysctlbyname：清掉 P_TRACED ────────────────────────────────────
static void FLEXingJBSClearTracedFlag(void *buffer, size_t *oldlenp) {
    if (!buffer || !oldlenp) return;
    size_t length = *oldlenp;
    if (length < sizeof(struct kinfo_proc)) return;
    struct kinfo_proc *procs = (struct kinfo_proc *)buffer;
    size_t count = length / sizeof(struct kinfo_proc);
    for (size_t i = 0; i < count; i++) {
        procs[i].kp_proc.p_flag &= ~P_TRACED;
    }
}

static int FLEXingJBSSysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                            void *newp, size_t newlen) {
    int result = gOrigSysctl ? gOrigSysctl(name, namelen, oldp, oldlenp, newp, newlen) : -1;
    if (result == 0 && oldp && oldlenp && name && namelen >= 3 &&
        FLEXingJBSIsActive() && name[0] == CTL_KERN && name[1] == KERN_PROC) {
        FLEXingJBSClearTracedFlag(oldp, oldlenp);
    }
    return result;
}

static int FLEXingJBSSysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                                  void *newp, size_t newlen) {
    int result = gOrigSysctlbyname ? gOrigSysctlbyname(name, oldp, oldlenp, newp, newlen) : -1;
    if (result == 0 && oldp && oldlenp && name && FLEXingJBSIsActive() &&
        strncmp(name, "kern.proc", 9) == 0) {
        FLEXingJBSClearTracedFlag(oldp, oldlenp);
    }
    return result;
}

// ── dyld 镜像枚举：按过滤后的快照返回 ────────────────────────────────────────
typedef struct {
    const struct mach_header *header;
    const char *name;
    intptr_t slide;
} FLEXingJBSImageInfo;

static pthread_mutex_t gJBSDyldLock = PTHREAD_MUTEX_INITIALIZER;
static FLEXingJBSImageInfo *gJBSImages = NULL;
static uint32_t gJBSImageCount = 0;

static void FLEXingJBSRebuildImageSnapshotLocked(void) {
    if (!gOrigDyldImageCount) return;
    uint32_t total = gOrigDyldImageCount();
    FLEXingJBSImageInfo *kept = NULL;
    uint32_t keptCount = 0;
    if (total > 0) {
        kept = (FLEXingJBSImageInfo *)calloc(total, sizeof(FLEXingJBSImageInfo));
        if (kept) {
            for (uint32_t i = 0; i < total; i++) {
                const char *name = gOrigDyldGetImageName ? gOrigDyldGetImageName(i) : NULL;
                if (name && FLEXingJBSCImageHidden(name)) continue;
                kept[keptCount].header = gOrigDyldGetImageHeader ? gOrigDyldGetImageHeader(i) : NULL;
                kept[keptCount].name = name;
                kept[keptCount].slide = gOrigDyldGetImageSlide ? gOrigDyldGetImageSlide(i) : 0;
                keptCount++;
            }
        }
    }
    FLEXingJBSImageInfo *old = gJBSImages;
    gJBSImages = kept;
    gJBSImageCount = keptCount;
    if (old) free(old);
}

static void FLEXingJBSEnsureImageSnapshotLocked(void) {
    if (gJBSImages == NULL) FLEXingJBSRebuildImageSnapshotLocked();
}

static uint32_t FLEXingJBSDyldImageCount(void) {
    if (!FLEXingJBSIsActive() || !gOrigDyldImageCount) {
        return gOrigDyldImageCount ? gOrigDyldImageCount() : 0;
    }
    pthread_mutex_lock(&gJBSDyldLock);
    FLEXingJBSRebuildImageSnapshotLocked();
    uint32_t count = gJBSImageCount;
    pthread_mutex_unlock(&gJBSDyldLock);
    return count;
}

static const char *FLEXingJBSDyldGetImageName(uint32_t index) {
    if (!FLEXingJBSIsActive() || !gOrigDyldGetImageName) {
        return gOrigDyldGetImageName ? gOrigDyldGetImageName(index) : NULL;
    }
    pthread_mutex_lock(&gJBSDyldLock);
    FLEXingJBSEnsureImageSnapshotLocked();
    const char *name = (index < gJBSImageCount) ? gJBSImages[index].name : NULL;
    pthread_mutex_unlock(&gJBSDyldLock);
    return name;
}

static const struct mach_header *FLEXingJBSDyldGetImageHeader(uint32_t index) {
    if (!FLEXingJBSIsActive() || !gOrigDyldGetImageHeader) {
        return gOrigDyldGetImageHeader ? gOrigDyldGetImageHeader(index) : NULL;
    }
    pthread_mutex_lock(&gJBSDyldLock);
    FLEXingJBSEnsureImageSnapshotLocked();
    const struct mach_header *header = (index < gJBSImageCount) ? gJBSImages[index].header : NULL;
    pthread_mutex_unlock(&gJBSDyldLock);
    return header;
}

static intptr_t FLEXingJBSDyldGetImageSlide(uint32_t index) {
    if (!FLEXingJBSIsActive() || !gOrigDyldGetImageSlide) {
        return gOrigDyldGetImageSlide ? gOrigDyldGetImageSlide(index) : 0;
    }
    pthread_mutex_lock(&gJBSDyldLock);
    FLEXingJBSEnsureImageSnapshotLocked();
    intptr_t slide = (index < gJBSImageCount) ? gJBSImages[index].slide : 0;
    pthread_mutex_unlock(&gJBSDyldLock);
    return slide;
}

// ── dlsym：越狱 / hook 符号返回 NULL ────────────────────────────────────────
static void *FLEXingJBSdlsym(void *handle, const char *symbol) {
    if (FLEXingJBSIsActive() && symbol && FLEXingJBSSymbolHidden(symbol) &&
        !FLEXingJBSAddressIsOwnTweak(__builtin_return_address(0))) {
        return NULL;
    }
    return gOrigDlsym ? gOrigDlsym(handle, symbol) : NULL;
}

// ── 类查找 / 类列表：隐藏注入镜像里的类 ──────────────────────────────────────
static __thread int tJBSSelfLookupDepth = 0;

static Class FLEXingJBSNSClassFromString(NSString *className) {
    if (!gOrigNSClassFromString) return Nil;
    BOOL active = FLEXingJBSIsActive();
    BOOL suspicious = active && FLEXingJBSNameLooksSuspicious(className);
    BOOL own = suspicious && FLEXingJBSAddressIsOwnTweak(__builtin_return_address(0));
    if (own) tJBSSelfLookupDepth++;
    Class cls = gOrigNSClassFromString(className);
    if (own) tJBSSelfLookupDepth--;
    if (active && !own && cls && FLEXingJBSClassIsFromHiddenImage(cls)) return Nil;
    return cls;
}

static Class FLEXingJBSObjcGetClass(const char *name) {
    if (!gOrigObjcGetClass) return Nil;
    if (FLEXingJBSIsActive() && tJBSSelfLookupDepth == 0 && name &&
        FLEXingJBSNameLooksSuspiciousC(name) &&
        !FLEXingJBSAddressIsOwnTweak(__builtin_return_address(0))) {
        Class cls = gOrigObjcGetClass(name);
        if (cls && FLEXingJBSClassIsFromHiddenImage(cls)) return Nil;
        return cls;
    }
    return gOrigObjcGetClass(name);
}

static Class FLEXingJBSObjcLookUpClass(const char *name) {
    if (!gOrigObjcLookUpClass) return Nil;
    if (FLEXingJBSIsActive() && tJBSSelfLookupDepth == 0 && name &&
        FLEXingJBSNameLooksSuspiciousC(name) &&
        !FLEXingJBSAddressIsOwnTweak(__builtin_return_address(0))) {
        Class cls = gOrigObjcLookUpClass(name);
        if (cls && FLEXingJBSClassIsFromHiddenImage(cls)) return Nil;
        return cls;
    }
    return gOrigObjcLookUpClass(name);
}

static int FLEXingJBSObjcGetClassList(Class *buffer, int bufferCount) {
    if (!gOrigObjcGetClassList) return 0;
    if (!FLEXingJBSIsActive()) return gOrigObjcGetClassList(buffer, bufferCount);
    int total = gOrigObjcGetClassList(NULL, 0);
    if (total <= 0) return 0;
    Class *all = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!all) return gOrigObjcGetClassList(buffer, bufferCount);
    int got = gOrigObjcGetClassList(all, total);
    int kept = 0;
    for (int i = 0; i < got; i++) {
        Class cls = all[i];
        if (!cls || FLEXingJBSClassIsFromHiddenImage(cls)) continue;
        if (buffer && kept < bufferCount) buffer[kept] = cls;
        kept++;
    }
    free(all);
    return kept;
}

static Class *FLEXingJBSObjcCopyClassList(unsigned int *outCount) {
    if (!gOrigObjcCopyClassList) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    Class *list = gOrigObjcCopyClassList(outCount);
    if (!FLEXingJBSIsActive() || !list || !outCount) return list;
    unsigned int kept = 0;
    unsigned int total = *outCount;
    for (unsigned int i = 0; i < total; i++) {
        Class cls = list[i];
        if (!cls || FLEXingJBSClassIsFromHiddenImage(cls)) continue;
        list[kept++] = cls;
    }
    *outCount = kept;
    return list;
}

// ── 文件路径类扩展：faccessat / fstatat / readlink / realpath / statfs / syscall / fork ──
static int FLEXingJBSFaccessat(int dirfd, const char *path, int mode, int flags) {
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) { errno = ENOENT; return -1; }
    return gOrigFaccessat ? gOrigFaccessat(dirfd, path, mode, flags) : -1;
}

static int FLEXingJBSFstatat(int dirfd, const char *path, struct stat *st, int flags) {
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) { errno = ENOENT; return -1; }
    return gOrigFstatat ? gOrigFstatat(dirfd, path, st, flags) : -1;
}

static ssize_t FLEXingJBSReadlink(const char *path, char *buf, size_t bufsize) {
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) { errno = ENOENT; return -1; }
    return gOrigReadlink ? gOrigReadlink(path, buf, bufsize) : -1;
}

static char *FLEXingJBSRealpath(const char *path, char *resolved) {
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) { errno = ENOENT; return NULL; }
    return gOrigRealpath ? gOrigRealpath(path, resolved) : NULL;
}

static int FLEXingJBSStatfs(const char *path, struct statfs *buf) {
    int result = gOrigStatfs ? gOrigStatfs(path, buf) : -1;
    // 根分区在正常设备上必须只读：把越狱后可写的根挂载伪装回只读。
    if (result == 0 && buf && FLEXingJBSIsActive() && path && strcmp(path, "/") == 0) {
        buf->f_flags |= MNT_RDONLY;
    }
    return result;
}

// syscall(SYS_stat64, ...) 这类绕过 libc 具名函数的直接系统调用包装。
static long FLEXingJBSSyscall(int number, ...) {
    va_list ap;
    va_start(ap, number);
    void *a0 = va_arg(ap, void *);
    void *a1 = va_arg(ap, void *);
    void *a2 = va_arg(ap, void *);
    void *a3 = va_arg(ap, void *);
    void *a4 = va_arg(ap, void *);
    void *a5 = va_arg(ap, void *);
    va_end(ap);
    if (FLEXingJBSIsActive()) {
        int pathArg = -1;
#ifdef SYS_stat
        if (number == SYS_stat) pathArg = 0;
#endif
#ifdef SYS_lstat
        if (number == SYS_lstat) pathArg = 0;
#endif
#ifdef SYS_stat64
        if (number == SYS_stat64) pathArg = 0;
#endif
#ifdef SYS_lstat64
        if (number == SYS_lstat64) pathArg = 0;
#endif
#ifdef SYS_access
        if (number == SYS_access) pathArg = 0;
#endif
#ifdef SYS_open
        if (number == SYS_open) pathArg = 0;
#endif
#ifdef SYS_readlink
        if (number == SYS_readlink) pathArg = 0;
#endif
#ifdef SYS_statfs
        if (number == SYS_statfs) pathArg = 0;
#endif
#ifdef SYS_openat
        if (number == SYS_openat) pathArg = 1;
#endif
#ifdef SYS_faccessat
        if (number == SYS_faccessat) pathArg = 1;
#endif
#ifdef SYS_fstatat
        if (number == SYS_fstatat) pathArg = 1;
#endif
#ifdef SYS_fstatat64
        if (number == SYS_fstatat64) pathArg = 1;
#endif
        const char *path = pathArg == 0 ? (const char *)a0 : (pathArg == 1 ? (const char *)a1 : NULL);
        if (path && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) { errno = ENOENT; return -1; }
    }
    return gOrigSyscall ? gOrigSyscall(number, a0, a1, a2, a3, a4, a5) : -1;
}

// 正常 App 在沙盒里 fork / posix_spawn 必然失败：越狱环境常被用来做行为检测。
static pid_t FLEXingJBSFork(void) {
    if (FLEXingJBSIsActive()) { errno = EPERM; return -1; }
    return gOrigFork ? gOrigFork() : -1;
}

static int FLEXingJBSPosixSpawn(pid_t *pid, const char *path,
                                const posix_spawn_file_actions_t *actions,
                                const posix_spawnattr_t *attr,
                                char *const argv[], char *const envp[]) {
    if (FLEXingJBSIsActive()) return EPERM;
    return gOrigPosixSpawn ? gOrigPosixSpawn(pid, path, actions, attr, argv, envp) : ENOSYS;
}

static int FLEXingJBSPosixSpawnp(pid_t *pid, const char *path,
                                 const posix_spawn_file_actions_t *actions,
                                 const posix_spawnattr_t *attr,
                                 char *const argv[], char *const envp[]) {
    if (FLEXingJBSIsActive()) return EPERM;
    return gOrigPosixSpawnp ? gOrigPosixSpawnp(pid, path, actions, attr, argv, envp) : ENOSYS;
}

// dlopen(path, RTLD_NOLOAD) 探测越狱库：隐藏路径 / 镜像名直接当加载失败。
static void *FLEXingJBSDlopen(const char *path, int mode) {
    if (FLEXingJBSIsActive() && path && path[0] &&
        !FLEXingJBSIsExemptPath(path) && FLEXingJBSCImageHidden(path) &&
        !FLEXingJBCCallerShouldBypassPathHiding(__builtin_return_address(0))) {
        return NULL;
    }
    return gOrigDlopen ? gOrigDlopen(path, mode) : NULL;
}

// ── 镜像 / 类 / 符号来源：objc_copyImageNames / objc_copyClassNamesForImage / class_getImageName / dladdr ──
static const char **FLEXingJBSCopyImageNames(unsigned int *outCount) {
    if (!gOrigCopyImageNames) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    const char **list = gOrigCopyImageNames(outCount);
    if (!FLEXingJBSIsActive() || !list || !outCount) return list;
    unsigned int kept = 0;
    for (unsigned int i = 0; i < *outCount; i++) {
        const char *name = list[i];
        if (name && FLEXingJBSCImageHidden(name)) continue;
        list[kept++] = name;
    }
    *outCount = kept;
    return list;
}

static const char **FLEXingJBSCopyClassNamesForImage(const char *image, unsigned int *outCount) {
    if (!gOrigCopyClassNamesForImage) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    if (FLEXingJBSIsActive() && image && FLEXingJBSCImageHidden(image)) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    return gOrigCopyClassNamesForImage(image, outCount);
}

static const char *FLEXingJBSClassGetImageNameRaw(Class cls) {
    if (gOrigClassGetImageName) return gOrigClassGetImageName(cls);
    return class_getImageName(cls);
}

static const char *FLEXingJBSClassGetImageName(Class cls) {
    const char *name = FLEXingJBSClassGetImageNameRaw(cls);
    if (FLEXingJBSIsActive() && name && FLEXingJBSCImageHidden(name)) return NULL;
    return name;
}

static int FLEXingJBSDladdrRaw(const void *address, Dl_info *info) {
    if (gOrigDladdr) return gOrigDladdr(address, info);
    return dladdr(address, info);
}

static int FLEXingJBSDladdr(const void *address, Dl_info *info) {
    int result = FLEXingJBSDladdrRaw(address, info);
    // 用 dladdr 检查 IMP / 符号归属镜像时，把注入侧与越狱镜像伪装成系统库。
    if (result && FLEXingJBSIsActive() && info && info->dli_fname &&
        FLEXingJBSCImageHidden(info->dli_fname)) {
        info->dli_fname = "/usr/lib/libobjc.A.dylib";
        info->dli_sname = NULL;
    }
    return result;
}

// ── 代理 / VPN 环境伪装：CFNetworkCopySystemProxySettings 返回空设置，getifaddrs 摘掉虚拟网卡 ──
static CFDictionaryRef FLEXingJBSCopySystemProxySettings(void) {
    if (FLEXingJBSIsActive()) {
        return CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                                  &kCFTypeDictionaryKeyCallBacks,
                                  &kCFTypeDictionaryValueCallBacks);
    }
    return gOrigCopySystemProxySettings ? gOrigCopySystemProxySettings() : NULL;
}

static BOOL FLEXingJBSIsVirtualInterface(const char *name) {
    if (!name) return NO;
    return strncasecmp(name, "utun", 4) == 0 || strncasecmp(name, "tun", 3) == 0 ||
           strncasecmp(name, "tap", 3) == 0 || strncasecmp(name, "ppp", 3) == 0 ||
           strncasecmp(name, "ipsec", 5) == 0 || strncasecmp(name, "wg", 2) == 0;
}

static int FLEXingJBSGetifaddrs(struct ifaddrs **ifap) {
    int result = gOrigGetifaddrs ? gOrigGetifaddrs(ifap) : -1;
    if (result != 0 || !ifap || !FLEXingJBSIsActive()) return result;
    struct ifaddrs *prev = NULL;
    struct ifaddrs *cur = *ifap;
    while (cur) {
        if (FLEXingJBSIsVirtualInterface(cur->ifa_name)) {
            struct ifaddrs *next = cur->ifa_next;
            if (prev) prev->ifa_next = next;
            else *ifap = next;
            // 解除链接的节点不 free：freeifaddrs 只释放仍在链表里的节点，泄漏可忽略。
            cur = next;
        } else {
            prev = cur;
            cur = cur->ifa_next;
        }
    }
    return result;
}

static FLEXingJBSUIApplicationMainFn gOrigUIApplicationMain = NULL;

// App 进入 UIApplicationMain 时 dyld 初始化器已全部跑完、Swift/ObjC 运行时完全就绪，
// 在这里同步做首次类扫描既安全又能赶在 AppDelegate / 业务代码之前装好检测方法钩子。
static int FLEXingJBSUIApplicationMain(int argc, char **argv, id principal, id delegate) {
    __atomic_store_n(&gJBSRuntimeReady, 1, __ATOMIC_RELEASE);
    FLEXingJBSPerformScanIfNeeded();
    return gOrigUIApplicationMain ? gOrigUIApplicationMain(argc, argv, principal, delegate) : 0;
}

static void FLEXingJBSInstallExtraCHooksIfNeeded(void) {
    if (gJBSCHooksInstalled) return;
    gJBSCHooksInstalled = YES;

    // 零越狱库依赖：与 PackRuntime 一样从进程里取 MSHookFunction，取不到就只保留 ObjC 钩子。
    void *msHook = dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!msHook) {
        FLEXingTraceLaunch(@"jbshield.c-hooks", @"MSHookFunction unavailable; ObjC hooks only");
        return;
    }
    FLEXingJBSMSHookFunctionFn hookFn = (FLEXingJBSMSHookFunctionFn)msHook;
    void *sym = NULL;

    sym = dlsym(RTLD_DEFAULT, "open");
    if (sym) hookFn(sym, (void *)FLEXingJBSOpen, (void **)&gOrigOpen);
    sym = dlsym(RTLD_DEFAULT, "openat");
    if (sym) hookFn(sym, (void *)FLEXingJBSOpenat, (void **)&gOrigOpenat);
    sym = dlsym(RTLD_DEFAULT, "sysctl");
    if (sym) hookFn(sym, (void *)FLEXingJBSSysctl, (void **)&gOrigSysctl);
    sym = dlsym(RTLD_DEFAULT, "sysctlbyname");
    if (sym) hookFn(sym, (void *)FLEXingJBSSysctlbyname, (void **)&gOrigSysctlbyname);
    sym = dlsym(RTLD_DEFAULT, "_dyld_image_count");
    if (sym) hookFn(sym, (void *)FLEXingJBSDyldImageCount, (void **)&gOrigDyldImageCount);
    sym = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
    if (sym) hookFn(sym, (void *)FLEXingJBSDyldGetImageName, (void **)&gOrigDyldGetImageName);
    sym = dlsym(RTLD_DEFAULT, "_dyld_get_image_header");
    if (sym) hookFn(sym, (void *)FLEXingJBSDyldGetImageHeader, (void **)&gOrigDyldGetImageHeader);
    sym = dlsym(RTLD_DEFAULT, "_dyld_get_image_vmaddr_slide");
    if (sym) hookFn(sym, (void *)FLEXingJBSDyldGetImageSlide, (void **)&gOrigDyldGetImageSlide);
    sym = dlsym(RTLD_DEFAULT, "NSClassFromString");
    if (sym) hookFn(sym, (void *)FLEXingJBSNSClassFromString, (void **)&gOrigNSClassFromString);
    sym = dlsym(RTLD_DEFAULT, "objc_getClass");
    if (sym) hookFn(sym, (void *)FLEXingJBSObjcGetClass, (void **)&gOrigObjcGetClass);
    sym = dlsym(RTLD_DEFAULT, "objc_lookUpClass");
    if (sym) hookFn(sym, (void *)FLEXingJBSObjcLookUpClass, (void **)&gOrigObjcLookUpClass);
    sym = dlsym(RTLD_DEFAULT, "objc_getClassList");
    if (sym) hookFn(sym, (void *)FLEXingJBSObjcGetClassList, (void **)&gOrigObjcGetClassList);
    sym = dlsym(RTLD_DEFAULT, "objc_copyClassList");
    if (sym) hookFn(sym, (void *)FLEXingJBSObjcCopyClassList, (void **)&gOrigObjcCopyClassList);
    sym = dlsym(RTLD_DEFAULT, "faccessat");
    if (sym) hookFn(sym, (void *)FLEXingJBSFaccessat, (void **)&gOrigFaccessat);
    sym = dlsym(RTLD_DEFAULT, "fstatat");
    if (sym) hookFn(sym, (void *)FLEXingJBSFstatat, (void **)&gOrigFstatat);
    sym = dlsym(RTLD_DEFAULT, "readlink");
    if (sym) hookFn(sym, (void *)FLEXingJBSReadlink, (void **)&gOrigReadlink);
    sym = dlsym(RTLD_DEFAULT, "realpath");
    if (sym) hookFn(sym, (void *)FLEXingJBSRealpath, (void **)&gOrigRealpath);
    sym = dlsym(RTLD_DEFAULT, "statfs");
    if (sym) hookFn(sym, (void *)FLEXingJBSStatfs, (void **)&gOrigStatfs);
    sym = dlsym(RTLD_DEFAULT, "syscall");
    if (sym) hookFn(sym, (void *)FLEXingJBSSyscall, (void **)&gOrigSyscall);
    sym = dlsym(RTLD_DEFAULT, "fork");
    if (sym) hookFn(sym, (void *)FLEXingJBSFork, (void **)&gOrigFork);
    sym = dlsym(RTLD_DEFAULT, "posix_spawn");
    if (sym) hookFn(sym, (void *)FLEXingJBSPosixSpawn, (void **)&gOrigPosixSpawn);
    sym = dlsym(RTLD_DEFAULT, "posix_spawnp");
    if (sym) hookFn(sym, (void *)FLEXingJBSPosixSpawnp, (void **)&gOrigPosixSpawnp);
    sym = dlsym(RTLD_DEFAULT, "dlopen");
    if (sym) hookFn(sym, (void *)FLEXingJBSDlopen, (void **)&gOrigDlopen);
    sym = dlsym(RTLD_DEFAULT, "objc_copyImageNames");
    if (sym) hookFn(sym, (void *)FLEXingJBSCopyImageNames, (void **)&gOrigCopyImageNames);
    sym = dlsym(RTLD_DEFAULT, "objc_copyClassNamesForImage");
    if (sym) hookFn(sym, (void *)FLEXingJBSCopyClassNamesForImage, (void **)&gOrigCopyClassNamesForImage);
    sym = dlsym(RTLD_DEFAULT, "class_getImageName");
    if (sym) hookFn(sym, (void *)FLEXingJBSClassGetImageName, (void **)&gOrigClassGetImageName);
    sym = dlsym(RTLD_DEFAULT, "dladdr");
    if (sym) hookFn(sym, (void *)FLEXingJBSDladdr, (void **)&gOrigDladdr);
    sym = dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");
    if (sym) hookFn(sym, (void *)FLEXingJBSCopySystemProxySettings, (void **)&gOrigCopySystemProxySettings);
    sym = dlsym(RTLD_DEFAULT, "getifaddrs");
    if (sym) hookFn(sym, (void *)FLEXingJBSGetifaddrs, (void **)&gOrigGetifaddrs);
    sym = dlsym(RTLD_DEFAULT, "UIApplicationMain");
    if (sym) hookFn(sym, (void *)FLEXingJBSUIApplicationMain, (void **)&gOrigUIApplicationMain);
    // dlsym 放最后挂钩：上面的符号解析必须先走真实 dlsym。
    sym = dlsym(RTLD_DEFAULT, "dlsym");
    if (sym) hookFn(sym, (void *)FLEXingJBSdlsym, (void **)&gOrigDlsym);
}

#pragma mark - 显式 ObjC 钩子：文件 / Scheme / 环境 / 弹窗

static IMP gJBSOrigFileExistsAtPath = NULL;
static IMP gJBSOrigFileExistsAtPathIsDir = NULL;
static IMP gJBSOrigIsReadable = NULL;
static IMP gJBSOrigIsWritable = NULL;
static IMP gJBSOrigIsExecutable = NULL;
static IMP gJBSOrigContentsOfDirectory = NULL;
static IMP gJBSOrigAttributesOfItem = NULL;
static IMP gJBSOrigSubpathsOfDirectory = NULL;
static IMP gJBSOrigEnumeratorAtPath = NULL;
static IMP gJBSOrigDestinationOfSymlink = NULL;
static IMP gJBSOrigCanOpenURL = NULL;
static IMP gJBSOrigEnvironment = NULL;
static IMP gJBSOrigPresentViewController = NULL;
static IMP gJBSOrigCreateFile = NULL;
static IMP gJBSOrigContentsOfDirectoryAtURL = NULL;
static IMP gJBSOrigSubpathsAtPath = NULL;
static IMP gJBSOrigIsDeletable = NULL;
static IMP gJBSOrigURLReachable = NULL;
static IMP gJBSOrigNSStringWrite = NULL;
static IMP gJBSOrigNSDataWrite = NULL;
static IMP gJBSOrigOpenURL = NULL;
static IMP gJBSOrigOpenURLOptions = NULL;
static IMP gJBSOrigConnectionProxyDictionary = NULL;

static BOOL FLEXingJBSHasHookForMethod(Method method) {
    for (FLEXingJBSHookRecord *record in gJBSMethodHooks) {
        if (record.method == method) return YES;
    }
    for (FLEXingJBSHookRecord *record in gJBSAutoMethodHooks) {
        if (record.method == method) return YES;
    }
    return NO;
}

static void FLEXingJBSInstallMethodHookLocked(Class cls, NSString *selectorName, IMP replacement) {
    if (!cls || selectorName.length == 0 || !replacement) return;
    SEL sel = NSSelectorFromString(selectorName);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method || FLEXingJBSHasHookForMethod(method)) return;
    IMP original = method_getImplementation(method);
    if (original == replacement) return;
    FLEXingJBSHookRecord *record = [FLEXingJBSHookRecord new];
    record.label = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(cls), selectorName];
    record.method = method;
    record.original = original;
    record.replacement = replacement;
    method_setImplementation(method, replacement);
    [gJBSMethodHooks addObject:record];
}

static void FLEXingJBSSetNoSuchFileError(NSError * __autoreleasing *error, NSString *path) {
    if (!error) return;
    *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                 code:NSFileReadNoSuchFileError
                             userInfo:@{NSFilePathErrorKey: path ?: @""}];
}

static BOOL FLEXingJBSAlertShouldSwallow(id presenter, id presented) {
    if (![presented isKindOfClass:UIAlertController.class]) return NO;
    // 插件自己的弹窗（FLEXing 规则编辑器 / 提示）不吞，避免把工具自己的说明当越狱提示。
    NSString *presenterClass = NSStringFromClass(object_getClass(presenter)) ?: @"";
    if ([presenterClass hasPrefix:@"FLEX"]) return NO;
    NSString *presentedClass = NSStringFromClass(object_getClass(presented)) ?: @"";
    if ([presentedClass hasPrefix:@"FLEX"]) return NO;

    UIAlertController *alert = (UIAlertController *)presented;
    NSString *text = [[NSString stringWithFormat:@"%@ %@",
                       alert.title ?: @"", alert.message ?: @""] lowercaseString];
    if (text.length == 0) return NO;
    static NSArray<NSString *> *keywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keywords = @[@"越狱", @"jailbreak", @"jailbroken", @"设备风险", @"风险设备",
                     @"非正版", @"破解版", @"已被修改", @"不安全环境", @"设备环境异常",
                     @"运行环境异常", @"环境异常", @"安全检测", @"设备异常", @"非官方",
                     @"篡改", @"代理检测", @"vpn", @"抓包", @"模拟器", @"frida", @"cydia",
                     @"注入", @"trollstore", @"root", @"hook"];
    });
    for (NSString *keyword in keywords) {
        if ([text containsString:keyword]) return YES;
    }
    return NO;
}

static void FLEXingJBSInstallObjCHooksLocked(void) {
    SEL sel;
    Method method;
    IMP replacement;

    // ── NSFileManager：存在性 / 可读可写 / 目录枚举 / 属性查询 ──
    Class fmClass = NSClassFromString(@"NSFileManager");
    if (fmClass) {
        sel = @selector(fileExistsAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigFileExistsAtPath = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *))gJBSOrigFileExistsAtPath)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(fileExistsAtPath:isDirectory:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigFileExistsAtPathIsDir = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path,
                                                           BOOL *isDirectory) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    if (isDirectory) *isDirectory = NO;
                    return NO;
                }
                return ((BOOL (*)(id, SEL, NSString *, BOOL *))gJBSOrigFileExistsAtPathIsDir)(selfObj, sel, path, isDirectory);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(isReadableFileAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigIsReadable = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *))gJBSOrigIsReadable)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(isWritableFileAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigIsWritable = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *))gJBSOrigIsWritable)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(isExecutableFileAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigIsExecutable = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *))gJBSOrigIsExecutable)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(contentsOfDirectoryAtPath:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigContentsOfDirectory = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    FLEXingJBSSetNoSuchFileError(error, path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigContentsOfDirectory)(selfObj, sel, path, error);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(attributesOfItemAtPath:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigAttributesOfItem = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    FLEXingJBSSetNoSuchFileError(error, path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigAttributesOfItem)(selfObj, sel, path, error);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(subpathsOfDirectoryAtPath:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigSubpathsOfDirectory = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    FLEXingJBSSetNoSuchFileError(error, path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigSubpathsOfDirectory)(selfObj, sel, path, error);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(enumeratorAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigEnumeratorAtPath = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return nil;
                return ((id (*)(id, SEL, NSString *))gJBSOrigEnumeratorAtPath)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(destinationOfSymbolicLinkAtPath:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigDestinationOfSymlink = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    FLEXingJBSSetNoSuchFileError(error, path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigDestinationOfSymlink)(selfObj, sel, path, error);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        // 写入测试（往 /private/jailbreak.txt 等路径写文件成功即判越狱）：隐藏路径一律失败。
        sel = @selector(createFileAtPath:contents:attributes:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigCreateFile = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path,
                                                           __unsafe_unretained NSData *contents,
                                                           __unsafe_unretained NSDictionary *attributes) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *, NSData *, NSDictionary *))gJBSOrigCreateFile)(selfObj, sel, path, contents, attributes);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigContentsOfDirectoryAtURL = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSURL *url,
                                                         __unsafe_unretained NSArray *keys,
                                                         NSDirectoryEnumerationOptions options,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && [url isKindOfClass:NSURL.class] &&
                    FLEXingJBSPathShouldHide(url.path)) {
                    FLEXingJBSSetNoSuchFileError(error, url.path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSURL *, NSArray *, NSDirectoryEnumerationOptions, NSError **))gJBSOrigContentsOfDirectoryAtURL)(selfObj, sel, url, keys, options, error);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(subpathsAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigSubpathsAtPath = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return nil;
                return ((id (*)(id, SEL, NSString *))gJBSOrigSubpathsAtPath)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        sel = @selector(isDeletableFileAtPath:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigIsDeletable = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                           __unsafe_unretained NSString *path) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) return NO;
                return ((BOOL (*)(id, SEL, NSString *))gJBSOrigIsDeletable)(selfObj, sel, path);
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }
    }

    // ── NSURL -checkResourceIsReachableAndReturnError:：隐藏路径视为不可达 ──
    Class urlClass = NSClassFromString(@"NSURL");
    sel = @selector(checkResourceIsReachableAndReturnError:);
    method = urlClass ? class_getInstanceMethod(urlClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigURLReachable = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                       NSError * __autoreleasing *error) {
            if (FLEXingJBSIsActive() && [selfObj isKindOfClass:NSURL.class] &&
                FLEXingJBSPathShouldHide(((NSURL *)selfObj).path)) {
                FLEXingJBSSetNoSuchFileError(error, ((NSURL *)selfObj).path);
                return NO;
            }
            return ((BOOL (*)(id, SEL, NSError **))gJBSOrigURLReachable)(selfObj, sel, error);
        });
        FLEXingJBSInstallMethodHookLocked(urlClass, NSStringFromSelector(sel), replacement);
    }

    // ── NSString / NSData 写入测试：隐藏路径写入失败 ──
    Class stringClass = NSClassFromString(@"NSString");
    sel = @selector(writeToFile:atomically:encoding:error:);
    method = stringClass ? class_getInstanceMethod(stringClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigNSStringWrite = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                        __unsafe_unretained NSString *path,
                                                        BOOL useAuxiliaryFile,
                                                        NSStringEncoding enc,
                                                        NSError * __autoreleasing *error) {
            if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                FLEXingJBSSetNoSuchFileError(error, path);
                return NO;
            }
            return ((BOOL (*)(id, SEL, NSString *, BOOL, NSStringEncoding, NSError **))gJBSOrigNSStringWrite)(selfObj, sel, path, useAuxiliaryFile, enc, error);
        });
        FLEXingJBSInstallMethodHookLocked(stringClass, NSStringFromSelector(sel), replacement);
    }

    Class dataClass = NSClassFromString(@"NSData");
    sel = @selector(writeToFile:options:error:);
    method = dataClass ? class_getInstanceMethod(dataClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigNSDataWrite = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                        __unsafe_unretained NSString *path,
                                                        NSDataWritingOptions options,
                                                        NSError * __autoreleasing *error) {
            if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                FLEXingJBSSetNoSuchFileError(error, path);
                return NO;
            }
            return ((BOOL (*)(id, SEL, NSString *, NSDataWritingOptions, NSError **))gJBSOrigNSDataWrite)(selfObj, sel, path, options, error);
        });
        FLEXingJBSInstallMethodHookLocked(dataClass, NSStringFromSelector(sel), replacement);
    }

    // ── NSURLSessionConfiguration -connectionProxyDictionary：屏蔽系统代理配置 ──
    Class configClass = NSClassFromString(@"NSURLSessionConfiguration");
    sel = @selector(connectionProxyDictionary);
    method = configClass ? class_getInstanceMethod(configClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigConnectionProxyDictionary = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) {
            if (FLEXingJBSIsActive()) return nil;
            return ((id (*)(id, SEL))gJBSOrigConnectionProxyDictionary)(selfObj, sel);
        });
        FLEXingJBSInstallMethodHookLocked(configClass, NSStringFromSelector(sel), replacement);
    }

    // ── UIApplication -canOpenURL:：越狱工具 scheme 返回 NO ──
    Class appClass = NSClassFromString(@"UIApplication");
    sel = @selector(canOpenURL:);
    method = appClass ? class_getInstanceMethod(appClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigCanOpenURL = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                       __unsafe_unretained NSURL *url) {
            if (FLEXingJBSIsActive() && FLEXingJBSSchemeShouldHide(url)) return NO;
            return ((BOOL (*)(id, SEL, NSURL *))gJBSOrigCanOpenURL)(selfObj, sel, url);
        });
        FLEXingJBSInstallMethodHookLocked(appClass, NSStringFromSelector(sel), replacement);
    }

    // 直接 openURL 打开越狱工具 scheme 同样吞掉（部分检测不走 canOpenURL）。
    sel = @selector(openURL:options:completionHandler:);
    method = appClass ? class_getInstanceMethod(appClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigOpenURLOptions = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                    __unsafe_unretained NSURL *url,
                                                    __unsafe_unretained NSDictionary *options,
                                                    void (^completion)(BOOL)) {
            if (FLEXingJBSIsActive() && FLEXingJBSSchemeShouldHide(url)) {
                if (completion) completion(NO);
                return;
            }
            ((void (*)(id, SEL, NSURL *, NSDictionary *, id))gJBSOrigOpenURLOptions)(selfObj, sel, url, options, completion);
        });
        FLEXingJBSInstallMethodHookLocked(appClass, NSStringFromSelector(sel), replacement);
    }

    sel = @selector(openURL:);
    method = appClass ? class_getInstanceMethod(appClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigOpenURL = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                       __unsafe_unretained NSURL *url) {
            if (FLEXingJBSIsActive() && FLEXingJBSSchemeShouldHide(url)) return NO;
            return ((BOOL (*)(id, SEL, NSURL *))gJBSOrigOpenURL)(selfObj, sel, url);
        });
        FLEXingJBSInstallMethodHookLocked(appClass, NSStringFromSelector(sel), replacement);
    }

    // ── NSProcessInfo -environment：去掉 DYLD_* / JB_* ──
    Class infoClass = NSClassFromString(@"NSProcessInfo");
    sel = @selector(environment);
    method = infoClass ? class_getInstanceMethod(infoClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigEnvironment = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) {
            id env = ((id (*)(id, SEL))gJBSOrigEnvironment)(selfObj, sel);
            if (!FLEXingJBSIsActive() || ![env isKindOfClass:NSDictionary.class]) return env;
            NSDictionary *dictionary = (NSDictionary *)env;
            if (dictionary.count == 0) return env;
            NSMutableDictionary *filtered = [NSMutableDictionary dictionaryWithCapacity:dictionary.count];
            for (id key in dictionary) {
                if (![key isKindOfClass:NSString.class]) continue;
                NSString *name = (NSString *)key;
                if ([name hasPrefix:@"DYLD_"] || [name hasPrefix:@"JB_"] ||
                    [name isEqualToString:@"JBROOT"] || [name isEqualToString:@"_MSSafeMode"] ||
                    [name isEqualToString:@"_SafeMode"]) continue;
                filtered[name] = dictionary[key];
            }
            return [filtered copy];
        });
        FLEXingJBSInstallMethodHookLocked(infoClass, NSStringFromSelector(sel), replacement);
    }

    // ── UIViewController -presentViewController:animated:completion:：吞越狱提示弹窗 ──
    Class vcClass = NSClassFromString(@"UIViewController");
    sel = @selector(presentViewController:animated:completion:);
    method = vcClass ? class_getInstanceMethod(vcClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigPresentViewController = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^(__unsafe_unretained id selfObj,
                                                    __unsafe_unretained id presented,
                                                    BOOL animated,
                                                    __unsafe_unretained id completion) {
            if (FLEXingJBSIsActive() && FLEXingJBSAlertShouldSwallow(selfObj, presented)) {
                FLEXingTraceLaunch(@"jbshield.alert.swallowed", @"jailbreak alert suppressed");
                return;
            }
            ((void (*)(id, SEL, id, BOOL, id))gJBSOrigPresentViewController)(selfObj, sel, presented, animated, completion);
        });
        FLEXingJBSInstallMethodHookLocked(vcClass, NSStringFromSelector(sel), replacement);
    }
}

static void FLEXingJBSRestoreHooksLocked(NSMutableArray<FLEXingJBSHookRecord *> *hooks) {
    for (FLEXingJBSHookRecord *record in hooks) {
        if (!record.method) continue;
        // 只还原仍然指向本模块替换 IMP 的方法，避免覆盖其它模块后来装的钩子。
        if (method_getImplementation(record.method) == record.replacement) {
            method_setImplementation(record.method, record.original);
        }
    }
    [hooks removeAllObjects];
}

#pragma mark - 越狱命名检测方法自动挂钩

/// 选择器是否像「越狱检测」入口：只看零参方法；命中 jail / prison / cydia /
/// rooted / checkRoot / dangerousEnv… 等整词（小写包含）。
static BOOL FLEXingJBSSelectorLooksLikeJailbreakCheck(NSString *selectorName) {
    if (selectorName.length == 0) return NO;
    NSString *lower = selectorName.lowercaseString;
    if ([lower containsString:@":"]) return NO;
    if ([lower hasPrefix:@"set"] || [lower hasPrefix:@"init"] || [lower hasPrefix:@"dealloc"] ||
        [lower hasPrefix:@"copy"] || [lower hasPrefix:@"mutablecopy"] || [lower hasPrefix:@"new"] ||
        [lower hasPrefix:@"alloc"] || [lower hasPrefix:@"shared"] || [lower hasPrefix:@"default"] ||
        [lower hasPrefix:@"description"] || [lower hasPrefix:@"debugdescription"] ||
        [lower hasPrefix:@"hash"] || [lower hasPrefix:@"isequal"] || [lower hasPrefix:@"class"] ||
        [lower hasPrefix:@"responds"]) return NO;
    // 排除 UI 根控制器等正常命名，避免把 isRootViewController 误当越狱检测。
    if ([lower containsString:@"rootview"] || [lower containsString:@"rootcontroller"] ||
        [lower containsString:@"rootnav"] || [lower containsString:@"rootwindow"] ||
        [lower containsString:@"roottab"] || [lower containsString:@"rootstack"]) return NO;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"jail", @"prison", @"cydia", @"sileo", @"zebra", @"filza",
                   @"isroot", @"rooted", @"checkroot", @"rootcheck", @"rootstatus",
                   @"dangerousenv", @"dangerouslink", @"dangerousimage", @"dangerousfile",
                   @"dangerousapp", @"dangerouspath", @"dangeroustool",
                   @"substrate", @"substitute", @"ellekit", @"libhooker",
                   @"frida", @"cycript", @"trollstore", @"yueyu"];
    });
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

/// 选择器是否像「代理 / VPN 检测」入口：同时出现 proxy/vpn 与检测语义词（status / check /
/// detect / alert / isProxy / hasProxy / vpnConnect…），允许带 1 个参数（如 checkHttpProxyStatusWithUserLocalScenario:）。
static BOOL FLEXingJBSSelectorLooksLikeProxyCheck(NSString *selectorName) {
    if (selectorName.length == 0) return NO;
    NSString *lower = selectorName.lowercaseString;
    if ([lower hasPrefix:@"set"] || [lower hasPrefix:@"init"] || [lower hasPrefix:@"dealloc"] ||
        [lower hasPrefix:@"copy"] || [lower hasPrefix:@"new"] || [lower hasPrefix:@"alloc"] ||
        [lower hasPrefix:@"description"] || [lower hasPrefix:@"hash"] ||
        [lower hasPrefix:@"isequal"] || [lower hasPrefix:@"class"] ||
        [lower hasPrefix:@"responds"]) return NO;
    if (![lower containsString:@"proxy"] && ![lower containsString:@"vpn"]) return NO;
    // 排除按 URL / Host / Request 解析代理的正常网络方法，只处理「检测 / 状态」语义。
    if ([lower containsString:@"forurl"] || [lower containsString:@"forhost"] ||
        [lower containsString:@"forrequest"] || [lower containsString:@"delegate"] ||
        [lower containsString:@"handler"]) return NO;
    static NSArray<NSString *> *signals;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        signals = @[@"status", @"check", @"detect", @"alert", @"isproxy", @"hasproxy",
                    @"proxyenable", @"proxystate", @"proxysetting", @"usingproxy",
                    @"getproxy", @"vpnconnect", @"isvpn", @"vpnstate", @"vpnenable"];
    });
    for (NSString *signal in signals) {
        if ([lower containsString:signal]) return YES;
    }
    return NO;
}

/// 类名本身像越狱检测器（JailbreakChecker / JailBreakDetect…）：类里零参 BOOL 方法一律按检测处理。
static BOOL FLEXingJBSClassNameLooksLikeJailbreakDetector(NSString *className) {
    if (className.length == 0) return NO;
    NSString *lower = className.lowercaseString;
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"jailbreak", @"jaildetect", @"jailcheck", @"jailbroken",
                   @"prisonbreak", @"cydia", @"rootdetect"];
    });
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

/// 代理 / VPN 检测结果对象：同时带上常见字段（checked / detail / action / isProxy / vpn…），
/// 让「返回字典表示未检测到代理」的检测器读到「已检查、无代理」。
static id FLEXingJBSFakeProxyResult(void) {
    return @{@"checked": @NO, @"detail": @[], @"action": @0, @"status": @0,
             @"isProxy": @NO, @"hasProxy": @NO, @"proxy": @NO, @"vpn": @NO};
}

static BOOL FLEXingJBSClassShouldScan(Class cls) {
    if (!cls) return NO;
    const char *image = FLEXingJBSClassGetImageNameRaw(cls);
    if (!image) return NO;
    // 只扫 App 自身镜像（主程序 / 内嵌 Framework）；系统类与注入镜像跳过。
    if (strncmp(image, "/System/Library/", 16) == 0 || strncmp(image, "/usr/lib/", 9) == 0) return NO;
    if (FLEXingJBSCImageHidden(image)) return NO;
    return YES;
}

static void FLEXingJBSTryAutoHookMethodLocked(Class cls, Method method, BOOL isClassMethod) {
    if (!cls || !method) return;
    if (!FLEXingJBSClassShouldScan(cls)) return;
    NSString *selectorName = NSStringFromSelector(method_getName(method));
    NSString *lower = selectorName.lowercaseString;
    unsigned int argCount = method_getNumberOfArguments(method);
    BOOL jailbreakName = FLEXingJBSSelectorLooksLikeJailbreakCheck(selectorName);
    BOOL proxyName = !jailbreakName && FLEXingJBSSelectorLooksLikeProxyCheck(selectorName);

    const char *encoding = method_getTypeEncoding(method);
    if (!encoding || !encoding[0]) return;
    char ret = encoding[0];
    if (ret == 'r' && encoding[1]) ret = encoding[1];

    if (!jailbreakName && !proxyName) {
        // 类名本身像越狱检测器：类里零参 BOOL 方法都当检测入口（覆盖随机命名的检测方法）。
        if (argCount > 2 || !FLEXingJBSClassNameLooksLikeJailbreakDetector(NSStringFromClass(cls))) return;
        if (ret != 'B' && ret != 'c') return;
        jailbreakName = YES;
    }
    if (jailbreakName && argCount > 2) return;
    if (proxyName && argCount > 3) return;
    if (FLEXingJBSHasHookForMethod(method)) return;

    IMP replacement = NULL;
    if (jailbreakName) {
        if (ret == 'B' || ret == 'c') {
            replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj) { return NO; });
        } else if (ret == '@') {
            BOOL looksDict = [lower containsString:@"info"] || [lower containsString:@"dict"] ||
                             [lower containsString:@"map"] || [lower containsString:@"detail"];
            BOOL looksArray = [lower containsString:@"tool"] || [lower containsString:@"env"] ||
                              [lower containsString:@"file"] || [lower containsString:@"path"] ||
                              [lower containsString:@"image"] || [lower containsString:@"app"] ||
                              [lower containsString:@"url"] || [lower containsString:@"list"] ||
                              [lower containsString:@"link"] || [lower containsString:@"name"] ||
                              [lower containsString:@"item"] || [lower containsString:@"dir"];
            if (looksDict) {
                replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) { return @{}; });
            } else if (looksArray) {
                replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) { return @[]; });
            } else {
                replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) { return nil; });
            }
        } else if (ret == 'i' || ret == 'q' || ret == 'I' || ret == 'Q' ||
                   ret == 'l' || ret == 'L' || ret == 's' || ret == 'S') {
            replacement = imp_implementationWithBlock(^long long(__unsafe_unretained id selfObj) { return 0; });
        }
    } else if (proxyName) {
        BOOL oneArg = argCount >= 3;
        if (ret == 'B' || ret == 'c') {
            if (oneArg) {
                replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj,
                                                                __unsafe_unretained id arg) { return NO; });
            } else {
                replacement = imp_implementationWithBlock(^BOOL(__unsafe_unretained id selfObj) { return NO; });
            }
        } else if (ret == '@') {
            if (oneArg) {
                replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                              __unsafe_unretained id arg) { return FLEXingJBSFakeProxyResult(); });
            } else {
                replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj) { return FLEXingJBSFakeProxyResult(); });
            }
        } else if (ret == 'v') {
            BOOL silent = !oneArg && ([lower containsString:@"alert"] || [lower containsString:@"show"] ||
                                      [lower containsString:@"detect"] || [lower containsString:@"check"]);
            if (silent) {
                replacement = imp_implementationWithBlock(^(__unsafe_unretained id selfObj) { });
            }
        } else if (ret == 'i' || ret == 'q' || ret == 'I' || ret == 'Q' ||
                   ret == 'l' || ret == 'L' || ret == 's' || ret == 'S') {
            if (oneArg) {
                replacement = imp_implementationWithBlock(^long long(__unsafe_unretained id selfObj,
                                                                     __unsafe_unretained id arg) { return 0; });
            } else {
                replacement = imp_implementationWithBlock(^long long(__unsafe_unretained id selfObj) { return 0; });
            }
        }
    }
    if (!replacement) return;

    IMP original = method_getImplementation(method);
    if (original == replacement) return;
    method_setImplementation(method, replacement);
    FLEXingJBSHookRecord *record = [FLEXingJBSHookRecord new];
    record.label = [NSString stringWithFormat:@"%@[%@ %@]",
                    isClassMethod ? @"+" : @"-", NSStringFromClass(cls), selectorName];
    record.method = method;
    record.original = original;
    record.replacement = replacement;
    [gJBSAutoMethodHooks addObject:record];
}

static void FLEXingJBSScanJailbreakMethodsLocked(void) {
    if (!FLEXingJBSIsActive()) return;
    // 直接走原始 objc_getClassList（本模块也 hook 了它），避免扫描自身套娃过滤。
    FLEXingJBSObjcGetClassListFn getClassList = gOrigObjcGetClassList;
    int capacity = getClassList ? getClassList(NULL, 0) : objc_getClassList(NULL, 0);
    if (capacity <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)capacity);
    if (!classes) return;
    int count = getClassList ? getClassList(classes, capacity) : objc_getClassList(classes, capacity);
    for (int i = 0; i < count; i++) {
        @autoreleasepool {
            Class cls = classes[i];
            if (!FLEXingJBSClassShouldScan(cls)) continue;
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(cls, &methodCount);
            if (methods) {
                for (unsigned int j = 0; j < methodCount; j++) {
                    FLEXingJBSTryAutoHookMethodLocked(cls, methods[j], NO);
                }
                free(methods);
            }
            Class meta = object_getClass(cls);
            if (meta && meta != cls) {
                methods = class_copyMethodList(meta, &methodCount);
                if (methods) {
                    for (unsigned int j = 0; j < methodCount; j++) {
                        FLEXingJBSTryAutoHookMethodLocked(cls, methods[j], YES);
                    }
                    free(methods);
                }
            }
        }
    }
    free(classes);
}

#pragma mark - 扫描调度（dyld 回调只置位，安全时机再扫）+ 安全时机执行

static void FLEXingJBSPerformScanIfNeeded(void) {
    if (!FLEXingJBSIsActive()) return;
    if (!__atomic_exchange_n(&gJBSNeedsScan, 0, __ATOMIC_ACQ_REL)) return;
    FLEXingJBSEnsureState();
    [gJBSLock lock];
    if (FLEXingJBSIsActive()) FLEXingJBSScanJailbreakMethodsLocked();
    [gJBSLock unlock];
}

static void FLEXingJBSScheduleInitialScan(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 非 UIApplicationMain 入口（或钩子没装上）时的兜底：启动 0.35s 后在主线程补扫。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __atomic_store_n(&gJBSRuntimeReady, 1, __ATOMIC_RELEASE);
            FLEXingJBSPerformScanIfNeeded();
        });
    });
}

static void FLEXingJBSImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!FLEXingJBSIsActive()) return;
    __atomic_store_n(&gJBSNeedsScan, 1, __ATOMIC_RELEASE);
    // 回调处于 dyld 内部锁内：%ctor 注册回调时会立刻对已有镜像同步回调，且此时
    // 运行时还没就绪，只置位；只有在 UIApplicationMain 之后（运行时已就绪）才允许
    // 派发延时补扫，绝不在回调线程上碰 ObjC / Swift 运行时。
    if (!__atomic_load_n(&gJBSRuntimeReady, __ATOMIC_ACQUIRE)) return;
    if (__atomic_exchange_n(&gJBSRescanScheduled, 1, __ATOMIC_ACQ_REL)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __atomic_store_n(&gJBSRescanScheduled, 0, __ATOMIC_RELEASE);
        FLEXingJBSPerformScanIfNeeded();
    });
}

#pragma mark - 对外接口

@implementation FLEXingJailbreakShield

+ (instancetype)sharedShield {
    static FLEXingJailbreakShield *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [FLEXingJailbreakShield new]; });
    return shared;
}

- (void)startForBundle:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0) return;
    FLEXingJBSEnsureState();
    if (!FLEXingIsJailbreakShieldEnabledForBundle(bundleIdentifier)) {
        [self stop];
        return;
    }

    FLEXingJBSBuildPathTable();

    // C 层路径过滤（stat/lstat/access/fopen/opendir/getenv）：并入内置隐藏路径。
    // 必须在额外 C 钩子之前调用：PackRuntime 要先通过真实 dlsym 拿到 MSHookFunction。
    [FLEXingPackRuntime startForBundle:bundleIdentifier];

    BOOL needInstall = NO;
    [gJBSLock lock];
    if (!FLEXingJBSIsActive() || ![gJBSBundleID isEqualToString:bundleIdentifier]) {
        gJBSBundleID = [bundleIdentifier copy];
        __atomic_store_n(&gJBSActive, 1, __ATOMIC_RELEASE);
        needInstall = YES;
    }
    if (needInstall) {
        FLEXingJBSInstallObjCHooksLocked();
    }
    [gJBSLock unlock];

    if (needInstall) {
        FLEXingJBSInstallExtraCHooksIfNeeded();
        if (!gJBSDyldCallbackRegistered) {
            gJBSDyldCallbackRegistered = YES;
            _dyld_register_func_for_add_image(FLEXingJBSImageAdded);
        }
        FLEXingJBSScheduleInitialScan();
    }

    // 注意：这里绝不能在 %ctor 阶段同步做 objc_getClassList 全量扫描 ——
    // 途虎 7.85（Swift）在 dyld 初始化器里被迫实例化 Swift 类元数据直接 SIGSEGV。
    // 只置位，等 UIApplicationMain 入口或 0.35s 兜底（运行时完全就绪）再扫；
    // 热重载 / 启动后再开时运行时已就绪，这里会立即补扫。
    __atomic_store_n(&gJBSNeedsScan, 1, __ATOMIC_RELEASE);
    if (__atomic_load_n(&gJBSRuntimeReady, __ATOMIC_ACQUIRE)) {
        FLEXingJBSPerformScanIfNeeded();
    }

    [gJBSLock lock];
    NSUInteger objcHookCount = gJBSMethodHooks.count;
    NSUInteger autoHookCount = gJBSAutoMethodHooks.count;
    [gJBSLock unlock];

    FLEXingTraceLaunch(@"jbshield.start",
        [NSString stringWithFormat:@"bundle=%@ objcHooks=%lu methodHooks=%lu cPathFilter=%@ scan=%@",
            bundleIdentifier, (unsigned long)objcHookCount, (unsigned long)autoHookCount,
            [FLEXingPackRuntime isCPathFilterActive] ? @"YES" : @"NO",
            __atomic_load_n(&gJBSRuntimeReady, __ATOMIC_ACQUIRE) ? @"sync" : @"deferred"]);
}

- (void)stop {
    FLEXingJBSEnsureState();
    BOOL wasActive = FLEXingJBSIsActive();
    __atomic_store_n(&gJBSActive, 0, __ATOMIC_RELEASE);
    [gJBSLock lock];
    FLEXingJBSRestoreHooksLocked(gJBSMethodHooks);
    FLEXingJBSRestoreHooksLocked(gJBSAutoMethodHooks);
    gJBSBundleID = nil;
    [gJBSLock unlock];

    pthread_mutex_lock(&gJBSDyldLock);
    if (gJBSImages) { free(gJBSImages); gJBSImages = NULL; }
    gJBSImageCount = 0;
    pthread_mutex_unlock(&gJBSDyldLock);

    // 让 C 层过滤表去掉本模块的内置路径（仍保留已启用扩展包画像）。
    [FLEXingPackRuntime reload];
    if (wasActive) FLEXingTraceLaunch(@"jbshield.stop", @"hooks restored");
}

- (NSDictionary<NSString *, id> *)diagnostics {
    FLEXingJBSEnsureState();
    [gJBSLock lock];
    NSMutableArray<NSString *> *hooks = [NSMutableArray array];
    for (FLEXingJBSHookRecord *record in gJBSMethodHooks) {
        if (record.label.length > 0) [hooks addObject:record.label];
    }
    NSMutableArray<NSString *> *autoHooks = [NSMutableArray array];
    for (FLEXingJBSHookRecord *record in gJBSAutoMethodHooks) {
        if (record.label.length > 0 && autoHooks.count < 40) [autoHooks addObject:record.label];
    }
    NSUInteger autoCount = gJBSAutoMethodHooks.count;
    BOOL enabled = FLEXingJBSIsActive();
    NSString *bundleID = gJBSBundleID ?: @"";
    [gJBSLock unlock];
    return @{
        @"enabled": @(enabled),
        @"bundle": bundleID,
        @"hooks": hooks,
        @"autoMethodHookCount": @(autoCount),
        @"autoMethodHooks": autoHooks,
        @"cPathFilterActive": @([FLEXingPackRuntime isCPathFilterActive])
    };
}

@end
