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
#import <stdint.h>
#import <stddef.h>
#import <stdio.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <dirent.h>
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
#import "FLEXingJailbreakProbes.h"
#import "FLEXingPackManager.h"

#ifndef P_TRACED
#define P_TRACED 0x00080000
#endif
#ifndef KERN_PROCARGS2
#define KERN_PROCARGS2 49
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
static NSString *gJBSBundleID = nil;
static int gJBSActive = 0;                  // 原子读写：1 = 屏蔽生效中

// 3.10.51 稳定性重写：不再 hook ObjC 运行时 / dyld / dlsym / dladdr 等自举热路径，
// 也不再在启动期做全量类枚举（会触发 Swift 类元数据过早实例化，对 Swift App 直接
// SIGSEGV；在类查找钩子里调用 ObjC / dispatch_once 还会在 +initialize 期间造成递归
// dispatch_once 崩溃 —— 途虎 7.85 / 农行 11.3 两份 .ips 的根因）。
static void FLEXingJBSEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gJBSLock = [NSRecursiveLock new];
        gJBSMethodHooks = [NSMutableArray array];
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

// ─── 3.10.54 命中即时 trace ────────────────────────────────────────────────
// 加固 App（途虎）在启动 0.2~0.5s 就可能直接崩掉，等不到 4s 的 jbshield.hits 快照。
// ObjC 钩子命中时立刻同步写一行 jbshield.hit（去重、最多 24 条、严格无可重入），
// 这样即使进程随即闪退，诊断页也能看到崩溃前最后被隐藏的探针（路径 / 目录项 / 环境
// 变量 / 弹窗），用来判断 App 到底在查什么。C 钩子热路径不调用本函数。
static NSMutableSet<NSString *> *gJBSHotHitSeen = nil;
static int gJBSHotHitCount = 0;

static void FLEXingJBSLogHotHit(NSString *kind, NSString * _Nullable sample) {
    static __thread BOOL inLog = NO;
    if (inLog || sample.length == 0) return;
    NSString *line = [NSString stringWithFormat:@"%@:%@", kind ?: @"hit", sample];
    if (line.length > 160) line = [line substringToIndex:160];
    @synchronized (FLEXingJailbreakShield.class) {
        if (!gJBSHotHitSeen) gJBSHotHitSeen = [NSMutableSet set];
        if (gJBSHotHitCount >= 24) return;
        if ([gJBSHotHitSeen containsObject:line]) return;
        [gJBSHotHitSeen addObject:line];
        gJBSHotHitCount++;
    }
    inLog = YES;
    FLEXingTraceLaunch(@"jbshield.hit", line);
    inLog = NO;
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
            // 命中遥测：C 热路径安全的原子计数（不分配、不碰 ObjC）。
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, path);
            return 1;
        }
    }
    return 0;
}

static BOOL FLEXingJBSPathShouldHide(NSString * _Nullable path) {
    if (![path isKindOfClass:NSString.class] || path.length == 0) return NO;
    if (FLEXingJBSCPathHidden(path.UTF8String, NULL) != 0) {
        FLEXingJBSLogHotHit(@"path", path);
        return YES;
    }
    return NO;
}

#pragma mark - 目录项名过滤（readdir / NSFileManager 目录枚举共用）

/// 目录项名（或相对子路径的一段）是否属于越狱痕迹。
/// 只匹配高信号 token：短词（apt / dpkg / xcon）要求整词或 `.` / `-` / `_` 前缀，
/// 避免误伤普通文件名（如 chapter 里的 apt）；其余专有词不区分大小写子串匹配。
/// 纯 C、无分配、无 ObjC，可在 readdir 热路径调用。
static int FLEXingJBSDirEntryNameHidden(const char *name, size_t length) {
    if (!name || length == 0) return 0;
    char buffer[NAME_MAX + 1];
    if (length > NAME_MAX) length = NAME_MAX;
    memcpy(buffer, name, length);
    buffer[length] = '\0';
    static const char * const prefixOnly[] = {"apt", "dpkg", "xcon"};
    for (size_t i = 0; i < sizeof(prefixOnly) / sizeof(prefixOnly[0]); i++) {
        const char *token = prefixOnly[i];
        size_t tokenLength = strlen(token);
        if (strncasecmp(buffer, token, tokenLength) != 0) continue;
        char next = buffer[tokenLength];
        if (next == '\0' || next == '.' || next == '-' || next == '_') return 1;
    }
    static const char * const substrings[] = {
        "cydia", "sileo", "zebra", "filza", "substrate", "substitute", "libhooker", "ellekit",
        "libpreferenceloader", "preferenceloader", "applist", "jailbreak", "cycript", "frida",
        "trollstore", "trollhelper", "saurik", "procursus", "roothide", "xinaa15",
        "evasi0n", "pangu", "activator", "rocketbootstrap", "bfdecrypt", "sbinject",
        "appsdump", "launchdhooks", "libkrw", "libkernrw", "basebin",
        // roothide / rootless 环境泄漏：/var/containers/Bundle/Application 下会出现
        // .jbroot-<hash> 目录，枚举该目录的设备容易据此判定越狱（3.10.54 途虎）。
        "jbroot",
        // 旧越狱工具根目录 / 应用名（目录项专用，不进路径子串表避免误伤）。
        "dopamine", "serotonin", "unc0ver", "checkra1n", "palera1n", "taurine", "odyssey",
    };
    for (size_t i = 0; i < sizeof(substrings) / sizeof(substrings[0]); i++) {
        if (strcasestr(buffer, substrings[i]) != NULL) return 1;
    }
    return 0;
}

/// 相对子路径（如 "cydia/Library"）逐段判断目录项名。
static int FLEXingJBSRelativePathHidden(const char *relative) {
    if (!relative || !relative[0]) return 0;
    const char *cursor = relative;
    while (*cursor) {
        while (*cursor == '/') cursor++;
        if (!*cursor) break;
        const char *slash = strchr(cursor, '/');
        size_t length = slash ? (size_t)(slash - cursor) : strlen(cursor);
        if (length > 0 && FLEXingJBSDirEntryNameHidden(cursor, length)) return 1;
        if (!slash) break;
        cursor = slash + 1;
    }
    return 0;
}

/// 过滤 NSFileManager 目录枚举结果里的越狱条目（NSString 路径或 NSURL 数组）。
/// 一整个数组都不需要过滤时原样返回原对象，避免无谓拷贝。
static id FLEXingJBSFilterDirectoryResult(id _Nullable result, BOOL isURLArray) {
    if (![result isKindOfClass:NSArray.class]) return result;
    NSArray *array = (NSArray *)result;
    if (array.count == 0) return result;
    NSMutableArray *filtered = nil;
    for (id item in array) {
        NSString *name = nil;
        if (isURLArray) {
            if ([item isKindOfClass:NSURL.class]) name = ((NSURL *)item).lastPathComponent;
        } else if ([item isKindOfClass:NSString.class]) {
            name = (NSString *)item;
        }
        if (name.length > 0 && FLEXingJBSRelativePathHidden(name.UTF8String)) {
            FLEXingJBSLogHotHit(@"dir", name);
            if (!filtered) filtered = [NSMutableArray arrayWithCapacity:array.count];
            continue;
        }
        if (filtered) [filtered addObject:item];
    }
    return filtered ? [filtered copy] : result;
}

static BOOL FLEXingJBSSchemeShouldHide(NSURL * _Nullable url) {
    if (![url isKindOfClass:NSURL.class]) return NO;
    NSString *absolute = url.absoluteString.lowercaseString;
    if (absolute.length == 0) return NO;
    for (NSString *prefix in FLEXingJailbreakShieldHiddenSchemes()) {
        if (absolute.length >= prefix.length && [absolute hasPrefix:prefix.lowercaseString]) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindScheme, absolute.UTF8String);
            FLEXingJBSLogHotHit(@"scheme", absolute);
            return YES;
        }
    }
    return NO;
}

// 镜像路径隐藏词表：启动时（ObjC 上下文）从声明式探针目录构建 C 表，
// dyld / objc 镜像钩子内的 FLEXingJBSCImageHidden 只做纯 C 子串比较。
static char **gJBSImageTokenCStrings = NULL;
static int gJBSImageTokenCount = 0;
static pthread_once_t gJBSImageTokenOnce = PTHREAD_ONCE_INIT;

static void FLEXingJBSBuildImageTokenTableOnce(void) {
    NSArray<NSString *> *tokens = FLEXingJBProbePresetImageTokens();
    NSUInteger count = tokens.count;
    if (count == 0) return;
    char **items = (char **)calloc(count, sizeof(char *));
    if (!items) return;
    int written = 0;
    for (NSString *token in tokens) {
        const char *utf8 = token.UTF8String;
        if (!utf8 || strlen(utf8) == 0) continue;
        items[written] = strdup(utf8);
        if (items[written]) written++;
    }
    gJBSImageTokenCStrings = items;
    __atomic_store_n(&gJBSImageTokenCount, written, __ATOMIC_RELEASE);
}

static void FLEXingJBSBuildImageTokenTable(void) {
    pthread_once(&gJBSImageTokenOnce, FLEXingJBSBuildImageTokenTableOnce);
}

/// 镜像路径是否属于越狱 / 注入侧：dyld 枚举、类查找与类列表过滤共用。
static BOOL FLEXingJBSCImageHidden(const char *path) {
    if (!path || !path[0]) return NO;
    int count = __atomic_load_n(&gJBSImageTokenCount, __ATOMIC_ACQUIRE);
    for (int i = 0; i < count; i++) {
        char *item = gJBSImageTokenCStrings[i];
        if (item && strcasestr(path, item) != NULL) return YES;
    }
    return NO;
}

#pragma mark - C 层附加钩子（纯 C，绝不在钩子里调用 ObjC / dispatch_once / dladdr）

typedef void (*FLEXingJBSMSHookFunctionFn)(void *, void *, void **);
typedef int (*FLEXingJBSOpenFn)(const char *, int, ...);
typedef int (*FLEXingJBSOpenatFn)(int, const char *, int, ...);
typedef int (*FLEXingJBSSysctlFn)(int *, u_int, void *, size_t *, void *, size_t);
typedef int (*FLEXingJBSSysctlbynameFn)(const char *, void *, size_t *, void *, size_t);
typedef const char *(*FLEXingJBSDyldGetImageNameFn)(uint32_t);
typedef const char **(*FLEXingJBSCopyImageNamesFn)(unsigned int *);
typedef int (*FLEXingJBSFaccessatFn)(int, const char *, int, int);
typedef int (*FLEXingJBSFstatatFn)(int, const char *, struct stat *, int);
typedef ssize_t (*FLEXingJBSReadlinkFn)(const char *, char *, size_t);
typedef char *(*FLEXingJBSRealpathFn)(const char *, char *);
typedef int (*FLEXingJBSStatfsFn)(const char *, struct statfs *);
typedef long (*FLEXingJBSSyscallFn)(int, ...);
typedef pid_t (*FLEXingJBSForkFn)(void);
typedef CFDictionaryRef (*FLEXingJBSCopySystemProxySettingsFn)(void);
typedef int (*FLEXingJBSSystemFn)(const char *);
typedef FILE *(*FLEXingJBSPopenFn)(const char *, const char *);
typedef struct dirent *(*FLEXingJBSReaddirFn)(DIR *);
typedef int (*FLEXingJBSReaddirRFn)(DIR *, struct dirent *, struct dirent **);
typedef ssize_t (*FLEXingJBSGetDirentries64Fn)(int, void *, size_t, int64_t *);
typedef int (*FLEXingJBSChdirFn)(const char *);
typedef int (*FLEXingJBSDladdrFn)(const void *, Dl_info *);
typedef const void *(*FLEXingJBSDyldGetImageHeaderFn)(uint32_t);
typedef int (*FLEXingJBSPhdrCallbackFn)(void *, size_t, void *);
typedef int (*FLEXingJBSIteratePhdrFn)(FLEXingJBSPhdrCallbackFn, void *);
typedef intptr_t (*FLEXingJBSDyldGetImageSlideFn)(uint32_t);
typedef const void *(*FLEXingJBSDyldGetAllImageInfosFn)(void);
typedef char ***(*FLEXingJBSNSGetEnvironFn)(void);
typedef int (*FLEXingJBSScandirFn)(const char *, struct dirent ***,
                                   int (*)(const struct dirent *),
                                   int (*)(const struct dirent **, const struct dirent **));

static BOOL gJBSCHooksInstalled = NO;
static FLEXingJBSOpenFn gOrigOpen = NULL;
static FLEXingJBSOpenatFn gOrigOpenat = NULL;
static FLEXingJBSSysctlFn gOrigSysctl = NULL;
static FLEXingJBSSysctlbynameFn gOrigSysctlbyname = NULL;
static FLEXingJBSDyldGetImageNameFn gOrigDyldGetImageName = NULL;
static FLEXingJBSCopyImageNamesFn gOrigCopyImageNames = NULL;
static FLEXingJBSFaccessatFn gOrigFaccessat = NULL;
static FLEXingJBSFstatatFn gOrigFstatat = NULL;
static FLEXingJBSReadlinkFn gOrigReadlink = NULL;
static FLEXingJBSRealpathFn gOrigRealpath = NULL;
static FLEXingJBSStatfsFn gOrigStatfs = NULL;
static FLEXingJBSSyscallFn gOrigSyscall = NULL;
static FLEXingJBSForkFn gOrigFork = NULL;
static FLEXingJBSCopySystemProxySettingsFn gOrigCopySystemProxySettings = NULL;
static FLEXingJBSSystemFn gOrigSystem = NULL;
static FLEXingJBSPopenFn gOrigPopen = NULL;
static FLEXingJBSReaddirFn gOrigReaddir = NULL;
static FLEXingJBSReaddirFn gOrigReaddir64 = NULL;
static FLEXingJBSReaddirRFn gOrigReaddirR = NULL;
static FLEXingJBSReaddirRFn gOrigReaddirR64 = NULL;
static FLEXingJBSGetDirentries64Fn gOrigGetDirentries64 = NULL;
static FLEXingJBSChdirFn gOrigChdir = NULL;
static FLEXingJBSDladdrFn gOrigDladdr = NULL;
static FLEXingJBSDyldGetImageHeaderFn gOrigDyldGetImageHeader = NULL;
static FLEXingJBSDyldGetImageSlideFn gOrigDyldGetImageSlide = NULL;
static FLEXingJBSDyldGetAllImageInfosFn gOrigDyldGetAllImageInfos = NULL;
static FLEXingJBSIteratePhdrFn gOrigIteratePhdr = NULL;
static FLEXingJBSNSGetEnvironFn gOrigNSGetEnviron = NULL;
static FLEXingJBSScandirFn gOrigScandir = NULL;
static FLEXingJBSScandirFn gOrigScandir64 = NULL;
static const void *gJBSBenignImageHeader = NULL;
static intptr_t gJBSBenignImageSlide = 0;
static char **gJBSFilteredEnviron = NULL;
static __thread FLEXingJBSPhdrCallbackFn gJBSPhdrCbStack[4];
static __thread int gJBSPhdrCbDepth = 0;
static CFDictionaryRef gJBSProxyEmptySettings = NULL;

// ─── 3.10.59 镜像伪装「封面表」──────────────────────────────────────────────
// 3.10.55–3.10.58 把所有隐藏镜像的 `_dyld_get_image_name` 一律替成同一个 Foundation 路径，
// header / slide 也全指向同一个「无害镜像」。加固 SDK 只要检查「镜像名是否重复 / 名字与
// header 里的 LC_ID_DYLIB 是否对得上 / 两个 index 是否拿到同一个 header」就能反推被 hook。
// 这里启动时从真实系统库（/usr/lib、/System/Library 下、非隐藏）挑一组不同的「封面」，
// 隐藏镜像按 index 取模分配：名字、header、slide 三者始终来自同一个真实系统镜像，且
// 不同 index 尽量落到不同封面。无封面可用时仍退回旧的无害单例。
#define FLEXING_JBS_COVER_MAX 16
typedef struct {
    char *name;
    const void *header;
    intptr_t slide;
} FLEXingJBSCoverImage;
static FLEXingJBSCoverImage gJBSCoverImages[FLEXING_JBS_COVER_MAX];
static int gJBSCoverImageCount = 0;

static int FLEXingJBSCoverSlotForIndex(uint32_t index) {
    int count = __atomic_load_n(&gJBSCoverImageCount, __ATOMIC_ACQUIRE);
    if (count <= 0) return -1;
    return (int)(index % (uint32_t)count);
}

static const char * _Nullable FLEXingJBSCoverNameForIndex(uint32_t index) {
    int slot = FLEXingJBSCoverSlotForIndex(index);
    return slot >= 0 ? gJBSCoverImages[slot].name : NULL;
}

static const void * _Nullable FLEXingJBSCoverHeaderForIndex(uint32_t index) {
    int slot = FLEXingJBSCoverSlotForIndex(index);
    return slot >= 0 ? gJBSCoverImages[slot].header : NULL;
}

static intptr_t FLEXingJBSCoverSlideForIndex(uint32_t index) {
    int slot = FLEXingJBSCoverSlotForIndex(index);
    return slot >= 0 ? gJBSCoverImages[slot].slide : 0;
}

// 崩溃处理器内不得做 ObjC 日志：进程退出类钩子在信号上下文里触发时直接跳过。
static int FLEXingJBSInCrashContext(void) {
    return FLEXingCrashHandlerIsActive();
}

// ─── 3.10.59 进程静默退出取证 ───────────────────────────────────────────────
// 工行 3.10.58 trace 跑到 8.382s 后没有任何 crash.signal / crash.exception 行就没了：
// 不是内存崩溃，而是进程自己 exit()/_exit()/abort()/kill(self)/raise() 或被自己 kill。
// 这里记录调用方镜像 + 偏移 + 前几帧，用来区分「App 风控判定后主动退出」与「被系统杀掉」。
typedef void (*FLEXingJBSExitFn)(int);
typedef void (*FLEXingJBSAbortFn)(void);
typedef int (*FLEXingJBSKillFn)(pid_t, int);
typedef int (*FLEXingJBSRaiseFn)(int);
extern int backtrace(void **buffer, int size) __attribute__((weak_import));

static FLEXingJBSExitFn gOrigExit = NULL;
static FLEXingJBSExitFn gOrigUnderscoreExit = NULL;
static FLEXingJBSAbortFn gOrigAbort = NULL;
static FLEXingJBSKillFn gOrigKill = NULL;
static FLEXingJBSRaiseFn gOrigRaise = NULL;
static int gJBSDeathLogCount = 0;

static void FLEXingJBSLogProcDeath(const char *fn, const char *argText, void *caller) {
    if (FLEXingJBSInCrashContext()) return;
    static __thread int inDeathLog = 0;
    if (inDeathLog) return;
    if (__atomic_load_n(&gJBSDeathLogCount, __ATOMIC_RELAXED) >= 12) return;
    inDeathLog = 1;
    char detail[512];
    Dl_info info;
    const char *image = "?";
    unsigned long offset = 0;
    if (caller && gOrigDladdr && gOrigDladdr(caller, &info) && info.dli_fname) {
        const char *base = strrchr(info.dli_fname, '/');
        image = base ? base + 1 : info.dli_fname;
        offset = (unsigned long)((uintptr_t)caller - (uintptr_t)info.dli_fbase);
    }
    int len = snprintf(detail, sizeof(detail), "fn=%s %s caller=%s+0x%lx",
                       fn ? fn : "?", argText ? argText : "", image, offset);
    if (backtrace) {
        void *frames[8];
        int n = backtrace(frames, 8);
        for (int i = 0; i < n && i < 6; i++) {
            if (len <= 0 || (size_t)len >= sizeof(detail) - 32) break;
            len += snprintf(detail + len, sizeof(detail) - (size_t)len,
                            " #%d=0x%lx", i, (unsigned long)(uintptr_t)frames[i]);
        }
    }
    __atomic_fetch_add(&gJBSDeathLogCount, 1, __ATOMIC_RELAXED);
    FLEXingTraceLaunch(@"jbshield.procdeath", [NSString stringWithUTF8String:detail] ?: @"");
    inDeathLog = 0;
}

static void FLEXingJBSExit(int status) {
    FLEXingJBSLogProcDeath("exit", [[NSString stringWithFormat:@"status=%d", status] UTF8String],
                           __builtin_return_address(0));
    if (gOrigExit) gOrigExit(status);
    if (gOrigUnderscoreExit) gOrigUnderscoreExit(status);
    syscall(SYS_exit, status);
}
static void FLEXingJBSExitFast(int status) {
    FLEXingJBSLogProcDeath("_exit", [[NSString stringWithFormat:@"status=%d", status] UTF8String],
                           __builtin_return_address(0));
    if (gOrigUnderscoreExit) gOrigUnderscoreExit(status);
    if (gOrigExit) gOrigExit(status);
    syscall(SYS_exit, status);
}
static void FLEXingJBSAbort(void) {
    FLEXingJBSLogProcDeath("abort", "", __builtin_return_address(0));
    if (gOrigAbort) gOrigAbort();
    if (gOrigUnderscoreExit) gOrigUnderscoreExit(134);
    syscall(SYS_exit, 134);
}
static int FLEXingJBSKill(pid_t pid, int sig) {
    FLEXingJBSLogProcDeath("kill", [[NSString stringWithFormat:@"pid=%d sig=%d", (int)pid, sig] UTF8String],
                           __builtin_return_address(0));
    return gOrigKill ? gOrigKill(pid, sig) : -1;
}
static int FLEXingJBSRaise(int sig) {
    FLEXingJBSLogProcDeath("raise", [[NSString stringWithFormat:@"sig=%d", sig] UTF8String],
                           __builtin_return_address(0));
    return gOrigRaise ? gOrigRaise(sig) : -1;
}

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

// kern.procargs2 返回「argc + exec_path + argv + env」的原始字符串块，绕过 getenv /
// environ 直接暴露 JBROOT / DYLD_* 等注入痕迹。把其中探针环境项整项覆写为不含 '=' 的
// 填充串（解析方按 '=' 识别环境项，缺 '=' 的条目会被忽略）。
static void FLEXingJBSScrubProcArgs(size_t length, void *buffer) {
    if (!buffer || length < sizeof(int) + 1) return;
    char *bytes = (char *)buffer;
    size_t pos = sizeof(int);
    while (pos < length) {
        size_t start = pos;
        while (pos < length && bytes[pos] != '\0') pos++;
        size_t entryLength = pos - start;
        if (entryLength > 1) {
            size_t probeLimit = entryLength < 127 ? entryLength : 127;
            const char *eq = (const char *)memchr(bytes + start, '=', probeLimit);
            if (eq) {
                size_t nameLength = (size_t)(eq - (bytes + start));
                if (nameLength > 0 && nameLength < 127) {
                    char name[128];
                    memcpy(name, bytes + start, nameLength);
                    name[nameLength] = '\0';
                    if (FLEXingJBProbeEnvShouldHide(name)) {
                        memset(bytes + start, 'x', entryLength);
                    }
                }
            }
        }
        pos++;
    }
}

static int FLEXingJBSSysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp,
                            void *newp, size_t newlen) {
    int result = gOrigSysctl ? gOrigSysctl(name, namelen, oldp, oldlenp, newp, newlen) : -1;
    if (result == 0 && oldp && oldlenp && name && namelen >= 3 && FLEXingJBSIsActive() &&
        name[0] == CTL_KERN) {
        // KERN_PROCARGS2 是 KERN_PROC 的子选择器（mib = {CTL_KERN, KERN_PROC, KERN_PROCARGS2, pid}），
        // 必须先判断 name[2]，否则会被下面通用的 kern.proc 分支吞掉：不仅原始环境块没清理，
        // 还会把 procargs 字符串缓冲区当成 kinfo_proc 数组去清 P_TRACED 位，破坏解析。
        if (name[1] == KERN_PROC && name[2] == KERN_PROCARGS2) {
            FLEXingJBSScrubProcArgs(*oldlenp, oldp);
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "sysctl:kern.procargs2");
        } else if (name[1] == KERN_PROC) {
            FLEXingJBSClearTracedFlag(oldp, oldlenp);
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "sysctl:kern.proc");
        }
    }
    return result;
}

static int FLEXingJBSSysctlbyname(const char *name, void *oldp, size_t *oldlenp,
                                  void *newp, size_t newlen) {
    int result = gOrigSysctlbyname ? gOrigSysctlbyname(name, oldp, oldlenp, newp, newlen) : -1;
    if (result == 0 && oldp && oldlenp && name && FLEXingJBSIsActive()) {
        if (strcasecmp(name, "kern.procargs2") == 0) {
            FLEXingJBSScrubProcArgs(*oldlenp, oldp);
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "sysctlbyname:kern.procargs2");
        } else if (strncmp(name, "kern.proc", 9) == 0) {
            FLEXingJBSClearTracedFlag(oldp, oldlenp);
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "sysctlbyname:kern.proc");
        }
    }
    return result;
}

// ── dyld 镜像名：隐藏的镜像按同名占位系统库返回，不改索引 / 计数 / header / slide，
//    避免与未 hook 的 dyld API 索引错位导致系统框架读到错误镜像而崩溃。 ──────────
static const char *FLEXingJBSDyldGetImageName(uint32_t index) {
    const char *name = gOrigDyldGetImageName ? gOrigDyldGetImageName(index) : NULL;
    if (name && FLEXingJBSIsActive() && FLEXingJBSCImageHidden(name)) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindImage, name);
        const char *cover = FLEXingJBSCoverNameForIndex(index);
        return cover ? cover : "/System/Library/Frameworks/Foundation.framework/Foundation";
    }
    return name;
}

// _dyld_get_image_header：隐藏镜像的 header 替换成无害系统镜像（Foundation / libobjc），
// 防止加固 SDK 直接解析内存 Mach-O 的 LC_ID_DYLIB 拿到注入库安装名，绕过
// _dyld_get_image_name 的名字伪装。
// 3.10.56：只对宿主 App 自身代码（/Bundle/Application/）调用方替换；系统库（libunwind /
// backtrace / dyld 内部）调用必须拿到真实 header + slide —— 3.10.55 对全局替换后，信号
// 处理器里的 backtrace() 用「Foundation 的 header + FLEXing 的 slide」校验 FDE 失败，
// 崩溃栈又退回 0 帧（crash.signal 后只剩 crash.probe）。
static int FLEXingJBSCallerIsAppCode(void *caller) {
    if (!caller || !gOrigDladdr) return 0;
    // 防重入：gOrigDladdr 内部若回调到被 hook 的 dyld API（_dyld_get_image_header /
    // _dyld_get_image_vmaddr_slide），递归调用必须立刻返回 NO，避免无限递归爆栈。
    static __thread int inCallerCheck = 0;
    if (inCallerCheck) return 0;
    inCallerCheck = 1;
    Dl_info callerInfo;
    int isApp = 0;
    if (gOrigDladdr(caller, &callerInfo) && callerInfo.dli_fname) {
        isApp = strstr(callerInfo.dli_fname, "/Bundle/Application/") != NULL;
    }
    inCallerCheck = 0;
    return isApp;
}

static const void *FLEXingJBSDyldGetImageHeader(uint32_t index) {
    if (!gOrigDyldGetImageHeader) return NULL;
    const void *header = gOrigDyldGetImageHeader(index);
    if (!header || !FLEXingJBSIsActive()) return header;
    if (!FLEXingJBSCallerIsAppCode(__builtin_return_address(0))) return header;
    const char *name = gOrigDyldGetImageName ? gOrigDyldGetImageName(index) : NULL;
    if (name && FLEXingJBSCImageHidden(name)) {
        const void *cover = FLEXingJBSCoverHeaderForIndex(index);
        if (cover) return cover;
        const void *benign = __atomic_load_n(&gJBSBenignImageHeader, __ATOMIC_ACQUIRE);
        return benign ? benign : header;
    }
    return header;
}

// _dyld_get_image_vmaddr_slide：与 header 伪装成对使用——header 已换成无害镜像时返回该镜像
// 自己的 slide，避免加固 SDK 用「Foundation header + jbroot 镜像 slide」算出越界地址。
// 同样只对 App 自身调用方生效，系统库拿真实的 header + slide 做展开 / 符号化。
static intptr_t FLEXingJBSDyldGetImageSlide(uint32_t index) {
    if (!gOrigDyldGetImageSlide) return 0;
    intptr_t slide = gOrigDyldGetImageSlide(index);
    if (!FLEXingJBSIsActive() || !gOrigDyldGetImageHeader) return slide;
    if (!FLEXingJBSCallerIsAppCode(__builtin_return_address(0))) return slide;
    const char *name = gOrigDyldGetImageName ? gOrigDyldGetImageName(index) : NULL;
    if (name && FLEXingJBSCImageHidden(name)) {
        if (FLEXingJBSCoverHeaderForIndex(index) != NULL) {
            return FLEXingJBSCoverSlideForIndex(index);
        }
        if (__atomic_load_n(&gJBSBenignImageHeader, __ATOMIC_ACQUIRE) != NULL) {
            return __atomic_load_n(&gJBSBenignImageSlide, __ATOMIC_ACQUIRE);
        }
    }
    return slide;
}

// _dyld_get_all_image_infos：只做探针不拦截。它返回的 dyld_all_image_infos 结构体里
// imageFilePath 完全绕过 _dyld_get_image_name / dl_iterate_phdr，是加固 SDK 枚举镜像的
// 最后一条原始入口；若下一轮 trace 出现 image:dyld_all_image_infos 命中，再考虑伪造过滤。
static const void *FLEXingJBSDyldGetAllImageInfos(void) {
    if (!gOrigDyldGetAllImageInfos) return NULL;
    if (FLEXingJBSIsActive()) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindImage, "dyld_all_image_infos");
    }
    return gOrigDyldGetAllImageInfos();
}

// dl_iterate_phdr：回调里跳过隐藏镜像（dlpi_name 会直接暴露 .jbroot / systemhook /
// FLEXing 路径，是加固 SDK 最常用的镜像枚举入口之一）。
// struct dl_phdr_info 前两个字段固定为 dlpi_addr（uintptr_t）与 dlpi_name（const char *）；
// 不直接 include <mach-o/dyld.h> 的 dl_phdr_info 定义，避免不同 SDK 版本字段差异。
typedef struct {
    uintptr_t addr;
    const char *name;
} FLEXingJBSPhdrPrefix;

static int FLEXingJBSPhdrTrampoline(void *info, size_t size, void *data) {
    if (info && FLEXingJBSIsActive()) {
        const FLEXingJBSPhdrPrefix *prefix = (const FLEXingJBSPhdrPrefix *)info;
        const char *name = prefix->name;
        if (name && FLEXingJBSCImageHidden(name)) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindImage, name);
            return 0;
        }
    }
    int depth = gJBSPhdrCbDepth;
    FLEXingJBSPhdrCallbackFn callback = (depth > 0) ? gJBSPhdrCbStack[depth - 1] : NULL;
    return callback ? callback(info, size, data) : 0;
}

static int FLEXingJBSIteratePhdr(FLEXingJBSPhdrCallbackFn callback, void *data) {
    if (!gOrigIteratePhdr) return 0;
    if (!callback || !FLEXingJBSIsActive()) return gOrigIteratePhdr(callback, data);
    if (gJBSPhdrCbDepth >= 4) return gOrigIteratePhdr(callback, data);
    gJBSPhdrCbStack[gJBSPhdrCbDepth++] = callback;
    int rc = gOrigIteratePhdr(FLEXingJBSPhdrTrampoline, data);
    gJBSPhdrCbDepth--;
    return rc;
}

// _NSGetEnviron：返回过滤后的环境变量快照（去掉 DYLD_* / JB_* / JBROOT / SHELL 等注入与
// 越狱痕迹），防止 App 绕过 getenv / NSProcessInfo.environment 直接扫描 environ。
static char ***FLEXingJBSNSGetEnviron(void) {
    if (!gOrigNSGetEnviron) return NULL;
    if (!FLEXingJBSIsActive()) return gOrigNSGetEnviron();
    if (__atomic_load_n(&gJBSFilteredEnviron, __ATOMIC_ACQUIRE)) return &gJBSFilteredEnviron;
    return gOrigNSGetEnviron();
}

// objc_copyImageNames：仅过滤返回的名字列表（纯 C，不碰运行时锁）。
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
        if (name && FLEXingJBSCImageHidden(name)) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindImage, name);
            continue;
        }
        list[kept++] = name;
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
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "statfs:/");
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
#ifdef SYS_sysctl
        // 直调 syscall(SYS_sysctl, ...) 绕过 sysctl()/sysctlbyname() 钩子：同样要清 P_TRACED、
        // 清 kern.procargs2 原始环境块（否则 JBROOT / DYLD_* 还能从这里漏出去）。
        if (number == SYS_sysctl) {
            int rc = gOrigSyscall ? gOrigSyscall(number, a0, a1, a2, a3, a4, a5) : -1;
            int *ctlName = (int *)a0;
            u_int ctlLen = (u_int)(uintptr_t)a1;
            void *ctlOld = a2;
            size_t *ctlOldLen = (size_t *)a3;
            if (rc == 0 && ctlName && ctlOld && ctlOldLen && ctlLen >= 3 && ctlName[0] == CTL_KERN) {
                if (ctlName[1] == KERN_PROC && ctlName[2] == KERN_PROCARGS2) {
                    FLEXingJBSScrubProcArgs(*ctlOldLen, ctlOld);
                    FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "syscall:sysctl:kern.procargs2");
                } else if (ctlName[1] == KERN_PROC) {
                    FLEXingJBSClearTracedFlag(ctlOld, ctlOldLen);
                    FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "syscall:sysctl:kern.proc");
                }
            }
            return rc;
        }
#endif
    }
    return gOrigSyscall ? gOrigSyscall(number, a0, a1, a2, a3, a4, a5) : -1;
}

// 正常 App 在沙盒里 fork 必然失败：越狱环境常被用来做行为检测。
static pid_t FLEXingJBSFork(void) {
    if (FLEXingJBSIsActive()) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "fork");
        errno = EPERM;
        return -1;
    }
    return gOrigFork ? gOrigFork() : -1;
}

// 正常 App 在沙盒里执行外部命令必定失败：system / popen 一律按失败返回。
static int FLEXingJBSSystem(const char *command) {
    if (FLEXingJBSIsActive()) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "system");
        errno = EPERM;
        return -1;
    }
    return gOrigSystem ? gOrigSystem(command) : -1;
}

static FILE *FLEXingJBSPopen(const char *command, const char *mode) {
    if (FLEXingJBSIsActive()) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindRuntime, "popen");
        errno = EPERM;
        return NULL;
    }
    return gOrigPopen ? gOrigPopen(command, mode) : NULL;
}

// ── 目录枚举过滤：枚举 /var/lib、/Applications 时跳过 cydia / dpkg / apt 等越狱条目 ──
static struct dirent *FLEXingJBSReaddir(DIR *dirp) {
    if (!gOrigReaddir) return NULL;
    struct dirent *entry = gOrigReaddir(dirp);
    while (entry && FLEXingJBSIsActive() && entry->d_name[0] &&
           FLEXingJBSDirEntryNameHidden(entry->d_name, strlen(entry->d_name))) {
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, entry->d_name);
        entry = gOrigReaddir(dirp);
    }
    return entry;
}

static int FLEXingJBSReaddirR(DIR *dirp, struct dirent *entry, struct dirent **result) {
    if (!gOrigReaddirR) {
        if (result) *result = NULL;
        return 0;
    }
    if (!FLEXingJBSIsActive()) return gOrigReaddirR(dirp, entry, result);
    struct dirent *current = NULL;
    int rc = 0;
    do {
        rc = gOrigReaddirR(dirp, entry, &current);
        if (rc != 0 || !current) break;
        if (current->d_name[0] &&
            FLEXingJBSDirEntryNameHidden(current->d_name, strlen(current->d_name))) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, current->d_name);
            current = NULL;
            continue;
        }
        break;
    } while (1);
    if (result) *result = current;
    return rc;
}

static int FLEXingJBSChdir(const char *path) {
    if (FLEXingJBSIsActive() && FLEXingJBSCPathHidden(path, __builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    return gOrigChdir ? gOrigChdir(path) : -1;
}

// scandir：libc 内部可能不走 readdir 公开符号，枚举 /Applications 等目录时绕过
// readdir 钩子直接看到 .jbroot-*；这里对结果数组做后置过滤并释放被隐藏条目。
static int FLEXingJBSScandir(const char *dirname, struct dirent ***namelist,
                             int (*filter)(const struct dirent *),
                             int (*compar)(const struct dirent **, const struct dirent **)) {
    if (!gOrigScandir) return -1;
    int count = gOrigScandir(dirname, namelist, filter, compar);
    if (count <= 0 || !namelist || !*namelist || !FLEXingJBSIsActive()) return count;
    int kept = 0;
    for (int i = 0; i < count; i++) {
        struct dirent *entry = (*namelist)[i];
        if (entry && entry->d_name[0] &&
            FLEXingJBSDirEntryNameHidden(entry->d_name, strlen(entry->d_name))) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, entry->d_name);
            free(entry);
            continue;
        }
        (*namelist)[kept++] = entry;
    }
    (*namelist)[kept] = NULL;
    return kept;
}

// __getdirentries64：libsystem_c 里 readdir / readdir$INODE64 / fts / glob 的底层公共入口。
// 3.10.57 途虎/农行/工行 trace 里 App 仍能拿到精确的 `.jbroot-<hash>`：现代 SDK 编译的
// App 调用带 `$INODE64` 后缀的 readdir 变体（hook 的裸 readdir 拦不到），或者直接用
// libc 私有入口 getdirentries。这里在原始返回缓冲区里就地压缩，把隐藏条目移出，
// 返回压缩后的字节数（调用方只按返回值遍历，无需改动任何结构）。
static ssize_t FLEXingJBSGetDirentries64(int fd, void *buf, size_t nbytes, int64_t *basep) {
    if (!gOrigGetDirentries64) return -1;
    ssize_t count = gOrigGetDirentries64(fd, buf, nbytes, basep);
    if (count <= 0 || !buf || !FLEXingJBSIsActive()) return count;
    char *bytes = (char *)buf;
    size_t offset = 0;
    size_t written = 0;
    size_t nameOffset = offsetof(struct dirent, d_name);
    while (offset + nameOffset + 1 <= (size_t)count) {
        struct dirent *entry = (struct dirent *)(bytes + offset);
        size_t reclen = entry->d_reclen;
        if (reclen <= nameOffset || offset + reclen > (size_t)count) break;
        size_t maxName = reclen - nameOffset;
        size_t nameLength = entry->d_namlen;
        if (nameLength == 0) nameLength = strnlen(entry->d_name, maxName);
        if (nameLength > maxName) nameLength = maxName;
        if (nameLength > 0 &&
            FLEXingJBSDirEntryNameHidden(entry->d_name, nameLength)) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, entry->d_name);
        } else {
            if (written != offset) memmove(bytes + written, bytes + offset, reclen);
            written += reclen;
        }
        offset += reclen;
    }
    return (ssize_t)written;
}

// ── dladdr：反调试 / 反篡改常用 dladdr(IMP) 看实现落在哪个 dylib；命中隐藏镜像词
// 一律返回 0（无符号信息），避免暴露 FLEXing / substrate 注入。 ──
static int FLEXingJBSDladdr(const void *addr, Dl_info *info) {
    if (!gOrigDladdr) return 0;
    int rc = gOrigDladdr(addr, info);
    if (!rc || !info || !info->dli_fname) return rc;
    if (!FLEXingJBSIsActive() || !FLEXingJBSCImageHidden(info->dli_fname)) return rc;
    // 只对 App 自身代码发起的 dladdr 隐藏；系统库内部调用（libsystem_c 的 backtrace 逐帧
    // dladdr、dyld / Foundation 内部）必须拿到真实结果，否则 3.10.54 里 FLEXing 帧被隐藏后
    // backtrace() 直接返回 0 帧（crash.signal 只剩一行空 backtrace）。
    void *caller = __builtin_return_address(0);
    Dl_info callerInfo;
    int appCaller = 1;
    if (caller && gOrigDladdr(caller, &callerInfo) && callerInfo.dli_fname) {
        appCaller = strstr(callerInfo.dli_fname, "/Bundle/Application/") != NULL;
    }
    if (!appCaller) return rc;
    FLEXingJBProbeRecordHit(FLEXingJBProbeKindImage, info->dli_fname);
    return 0;
}

// ── 代理 / VPN 环境伪装：CFNetworkCopySystemProxySettings 返回空设置（预建空字典，纯 CF） ──
static CFDictionaryRef FLEXingJBSCopySystemProxySettings(void) {
    if (FLEXingJBSIsActive()) {
        CFDictionaryRef empty = __atomic_load_n(&gJBSProxyEmptySettings, __ATOMIC_ACQUIRE);
        if (empty) {
            FLEXingJBProbeRecordHit(FLEXingJBProbeKindProxy, "CFNetworkCopySystemProxySettings");
            return (CFDictionaryRef)CFRetain(empty);
        }
    }
    return gOrigCopySystemProxySettings ? gOrigCopySystemProxySettings() : NULL;
}

static void FLEXingJBSInstallExtraCHooksIfNeeded(void) {
    if (gJBSCHooksInstalled) return;

    if (!gJBSProxyEmptySettings) {
        gJBSProxyEmptySettings = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                                                    &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    }

    // 零越狱库依赖：3.10.54 起经 FLEXingResolveMSHookFunction 兜底解析（dlsym →
    // 已加载镜像符号表 → dlopen jbroot / rootless 注入库）。途虎等加固进程里全局
    // dlsym 取不到 MSHookFunction，旧逻辑会直接退化为「ObjC hooks only」，C 层
    // stat/access/open/getenv 路径隐藏全部失效。
    void *msHook = FLEXingResolveMSHookFunction();
    if (!msHook) {
        FLEXingTraceLaunch(@"jbshield.c-hooks", @"MSHookFunction unavailable; ObjC hooks only");
        return; // 不置 gJBSCHooksInstalled：后续 reload / 重新武装还会重试
    }
    gJBSCHooksInstalled = YES;
    FLEXingJBSMSHookFunctionFn hookFn = (FLEXingJBSMSHookFunctionFn)msHook;
    void *sym = NULL;
    void *hookedTargets[48];
    int hooked = 0;
    // 3.10.56：把解析 / 安装失败的符号名写进 trace（3.10.55 途虎 installed=23/24，但看不出
    // 缺的是哪一个；_NSGetEnviron / scandir 这类补洞钩子缺一个都会让 App 直接读到原始环境）。
    NSMutableArray<NSString *> *missing = [NSMutableArray array];

#define FLEXING_JBS_HOOK_C(symbolName, replacementFn, origVar) \
    do { \
        sym = FLEXingResolveSymbol(symbolName); \
        if (sym) { \
            int duplicate = 0; \
            for (int ti = 0; ti < hooked; ti++) { \
                if (hookedTargets[ti] == sym) { duplicate = 1; break; } \
            } \
            if (!duplicate) { \
                hookFn(sym, (void *)(replacementFn), (void **)&(origVar)); \
                hookedTargets[hooked++] = sym; \
            } \
        } else { [missing addObject:@(symbolName)]; } \
    } while (0)

    // 先在原函数未被 patch 前挑一个无害系统镜像头（供 _dyld_get_image_header 替换用）。
    {
        typedef uint32_t (*FLEXingJBSCountFn)(void);
        typedef const char *(*FLEXingJBSNameFn)(uint32_t);
        typedef const void *(*FLEXingJBSHeaderFn)(uint32_t);
        FLEXingJBSCountFn countFn = (FLEXingJBSCountFn)FLEXingResolveSymbol("_dyld_image_count");
        FLEXingJBSNameFn nameFn = (FLEXingJBSNameFn)FLEXingResolveSymbol("_dyld_get_image_name");
        FLEXingJBSHeaderFn headerFn = (FLEXingJBSHeaderFn)FLEXingResolveSymbol("_dyld_get_image_header");
        FLEXingJBSDyldGetImageSlideFn slideFn =
            (FLEXingJBSDyldGetImageSlideFn)FLEXingResolveSymbol("_dyld_get_image_vmaddr_slide");
        if (countFn && nameFn && headerFn) {
            uint32_t total = countFn();
            // 3.10.59：先挑一组互不相同的真实系统库作为隐藏镜像的「封面」（name/header/slide
            // 来自同一个真实镜像），隐藏镜像按 index 取模分配，避免「8 个镜像同名 Foundation、
            // header 全指同一个地址」被加固 SDK 反推是伪装。
            int covers = 0;
            for (uint32_t i = 1; i < total && covers < FLEXING_JBS_COVER_MAX; i++) {
                const char *name = nameFn(i);
                if (!name || name[0] != '/') continue;
                if (FLEXingJBSCImageHidden(name)) continue;
                if (!strstr(name, "/usr/lib/") && !strstr(name, "/System/Library/")) continue;
                if (!headerFn(i)) continue;
                int duplicate = 0;
                for (int c = 0; c < covers; c++) {
                    if (gJBSCoverImages[c].name && strcmp(gJBSCoverImages[c].name, name) == 0) {
                        duplicate = 1;
                        break;
                    }
                }
                if (duplicate) continue;
                char *copy = strdup(name);
                if (!copy) continue;
                gJBSCoverImages[covers].name = copy;
                gJBSCoverImages[covers].header = headerFn(i);
                gJBSCoverImages[covers].slide = slideFn ? slideFn(i) : 0;
                covers++;
            }
            __atomic_store_n(&gJBSCoverImageCount, covers, __ATOMIC_RELEASE);

            for (uint32_t i = 1; i < total; i++) {
                const char *name = nameFn(i);
                if (!name) continue;
                if (strcasestr(name, "libsystem_kernel.dylib") ||
                    strcasestr(name, "libobjc.A.dylib") ||
                    strcasestr(name, "Foundation")) {
                    if (!FLEXingJBSCImageHidden(name)) {
                        __atomic_store_n(&gJBSBenignImageSlide,
                                         slideFn ? slideFn(i) : 0, __ATOMIC_RELEASE);
                        __atomic_store_n(&gJBSBenignImageHeader, headerFn(i), __ATOMIC_RELEASE);
                        break;
                    }
                }
            }
        }
    }

    FLEXING_JBS_HOOK_C("open", FLEXingJBSOpen, gOrigOpen);
    FLEXING_JBS_HOOK_C("openat", FLEXingJBSOpenat, gOrigOpenat);
    FLEXING_JBS_HOOK_C("sysctl", FLEXingJBSSysctl, gOrigSysctl);
    FLEXING_JBS_HOOK_C("sysctlbyname", FLEXingJBSSysctlbyname, gOrigSysctlbyname);
    FLEXING_JBS_HOOK_C("_dyld_get_image_name", FLEXingJBSDyldGetImageName, gOrigDyldGetImageName);
    FLEXING_JBS_HOOK_C("objc_copyImageNames", FLEXingJBSCopyImageNames, gOrigCopyImageNames);
    FLEXING_JBS_HOOK_C("faccessat", FLEXingJBSFaccessat, gOrigFaccessat);
    FLEXING_JBS_HOOK_C("fstatat", FLEXingJBSFstatat, gOrigFstatat);
    FLEXING_JBS_HOOK_C("readlink", FLEXingJBSReadlink, gOrigReadlink);
    FLEXING_JBS_HOOK_C("realpath", FLEXingJBSRealpath, gOrigRealpath);
    FLEXING_JBS_HOOK_C("statfs", FLEXingJBSStatfs, gOrigStatfs);
    FLEXING_JBS_HOOK_C("syscall", FLEXingJBSSyscall, gOrigSyscall);
    FLEXING_JBS_HOOK_C("fork", FLEXingJBSFork, gOrigFork);
    FLEXING_JBS_HOOK_C("CFNetworkCopySystemProxySettings", FLEXingJBSCopySystemProxySettings,
                       gOrigCopySystemProxySettings);
    FLEXING_JBS_HOOK_C("system", FLEXingJBSSystem, gOrigSystem);
    FLEXING_JBS_HOOK_C("popen", FLEXingJBSPopen, gOrigPopen);
    FLEXING_JBS_HOOK_C("readdir", FLEXingJBSReaddir, gOrigReaddir);
    FLEXING_JBS_HOOK_C("readdir$INODE64", FLEXingJBSReaddir, gOrigReaddir64);
    FLEXING_JBS_HOOK_C("readdir_r", FLEXingJBSReaddirR, gOrigReaddirR);
    FLEXING_JBS_HOOK_C("readdir_r$INODE64", FLEXingJBSReaddirR, gOrigReaddirR64);
    FLEXING_JBS_HOOK_C("__getdirentries64", FLEXingJBSGetDirentries64, gOrigGetDirentries64);
    FLEXING_JBS_HOOK_C("chdir", FLEXingJBSChdir, gOrigChdir);
    FLEXING_JBS_HOOK_C("dladdr", FLEXingJBSDladdr, gOrigDladdr);
    FLEXING_JBS_HOOK_C("_dyld_get_image_header", FLEXingJBSDyldGetImageHeader, gOrigDyldGetImageHeader);
    FLEXING_JBS_HOOK_C("_dyld_get_image_vmaddr_slide", FLEXingJBSDyldGetImageSlide, gOrigDyldGetImageSlide);
    FLEXING_JBS_HOOK_C("_dyld_get_all_image_infos", FLEXingJBSDyldGetAllImageInfos, gOrigDyldGetAllImageInfos);
    FLEXING_JBS_HOOK_C("dl_iterate_phdr", FLEXingJBSIteratePhdr, gOrigIteratePhdr);
    FLEXING_JBS_HOOK_C("_NSGetEnviron", FLEXingJBSNSGetEnviron, gOrigNSGetEnviron);
    FLEXING_JBS_HOOK_C("scandir", FLEXingJBSScandir, gOrigScandir);
    FLEXING_JBS_HOOK_C("scandir$INODE64", FLEXingJBSScandir, gOrigScandir64);
    // 3.10.59：进程静默退出取证（exit/_exit/abort/kill/raise 先记调用方与栈帧再转发）。
    FLEXING_JBS_HOOK_C("exit", FLEXingJBSExit, gOrigExit);
    FLEXING_JBS_HOOK_C("_exit", FLEXingJBSExitFast, gOrigUnderscoreExit);
    FLEXING_JBS_HOOK_C("abort", FLEXingJBSAbort, gOrigAbort);
    FLEXING_JBS_HOOK_C("kill", FLEXingJBSKill, gOrigKill);
    FLEXING_JBS_HOOK_C("raise", FLEXingJBSRaise, gOrigRaise);
#undef FLEXING_JBS_HOOK_C

    FLEXingTraceLaunch(@"jbshield.c-hooks",
        [NSString stringWithFormat:@"MSHookFunction resolved; installed=%d missing=%@",
            hooked, missing.count ? [missing componentsJoinedByString:@","] : @"none"]);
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
static IMP gJBSOrigEnumeratorAtURL = NULL;
static IMP gJBSOrigAttributesOfFileSystem = NULL;
static IMP gJBSOrigURLResourceValues = NULL;
static IMP gJBSOrigAlertViewShow = NULL;

static BOOL FLEXingJBSHasHookForMethod(Method method) {
    for (FLEXingJBSHookRecord *record in gJBSMethodHooks) {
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

/// 3.10.58：NSFileManager `enumeratorAtPath:` / `enumeratorAtURL:` 的返回值是逐项惰性
/// 枚举的 NSDirectoryEnumerator，之前只检查了根路径、没有过滤每一项，导致 Swift
/// `FileManager.enumerator(atPath: "/var/containers/Bundle/Application")` 仍能拿到
/// `.jbroot-<hash>` 目录名。这里用轻量代理包一层：nextObject 跳过越狱条目并跳过其子树，
/// 其余 NSDirectoryEnumerator 方法（fileAttributes / level / skipDescendents…）转发给原对象。
@interface FLEXingJBSFilteredEnumerator : NSObject
@property (nonatomic, strong) NSEnumerator *enumerator;
@property (nonatomic, assign) BOOL urlMode;
- (instancetype)initWithEnumerator:(NSEnumerator *)enumerator urlMode:(BOOL)urlMode;
@end

@implementation FLEXingJBSFilteredEnumerator

- (instancetype)initWithEnumerator:(NSEnumerator *)enumerator urlMode:(BOOL)urlMode {
    self = [super init];
    if (self) {
        _enumerator = enumerator;
        _urlMode = urlMode;
    }
    return self;
}

- (void)flexing_skipDescendentsOfEnumerator {
    if ([self.enumerator respondsToSelector:@selector(skipDescendents)]) {
        [(id)self.enumerator skipDescendents];
    }
}

- (id)nextObject {
    while (1) {
        id item = [self.enumerator nextObject];
        if (!item) return nil;
        NSString *name = nil;
        if (self.urlMode) {
            if ([item isKindOfClass:NSURL.class]) name = ((NSURL *)item).lastPathComponent;
        } else if ([item isKindOfClass:NSString.class]) {
            name = (NSString *)item;
        }
        if (name.length == 0 || !FLEXingJBSRelativePathHidden(name.UTF8String)) return item;
        FLEXingJBProbeRecordHit(FLEXingJBProbeKindPath, name.UTF8String);
        FLEXingJBSLogHotHit(@"dir", name);
        [self flexing_skipDescendentsOfEnumerator];
    }
}

- (NSArray *)allObjects {
    NSMutableArray *items = [NSMutableArray array];
    id item = nil;
    while ((item = [self nextObject]) != nil) [items addObject:item];
    return [items copy];
}

- (void)skipDescendents {
    [self flexing_skipDescendentsOfEnumerator];
}

- (NSDictionary *)fileAttributes {
    if ([self.enumerator respondsToSelector:@selector(fileAttributes)]) {
        return [(id)self.enumerator fileAttributes];
    }
    return nil;
}

- (NSDictionary *)directoryAttributes {
    if ([self.enumerator respondsToSelector:@selector(directoryAttributes)]) {
        return [(id)self.enumerator directoryAttributes];
    }
    return nil;
}

- (NSUInteger)level {
    if ([self.enumerator respondsToSelector:@selector(level)]) {
        return [(id)self.enumerator level];
    }
    return 0;
}

- (BOOL)isEnumeratingDirectoryPostOrder {
    if ([self.enumerator respondsToSelector:@selector(isEnumeratingDirectoryPostOrder)]) {
        return [(id)self.enumerator isEnumeratingDirectoryPostOrder];
    }
    return NO;
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    return [super respondsToSelector:aSelector] || [self.enumerator respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if ([self.enumerator respondsToSelector:aSelector]) return self.enumerator;
    return [super forwardingTargetForSelector:aSelector];
}

@end

/// 弹窗文本是否像越狱 / 设备风险提示。关键词来自声明式探针目录（FLEXingJailbreakProbes）。
static BOOL FLEXingJBSAlertTextShouldSwallow(NSString * _Nullable title, NSString * _Nullable message) {
    NSString *text = [[NSString stringWithFormat:@"%@ %@", title ?: @"", message ?: @""] lowercaseString];
    if (text.length == 0) return NO;
    for (NSString *keyword in FLEXingJBProbePresetAlertKeywords()) {
        if ([text containsString:keyword]) return YES;
    }
    return NO;
}

static BOOL FLEXingJBSAlertShouldSwallow(id presenter, id presented) {
    if (![presented isKindOfClass:UIAlertController.class]) return NO;
    // 插件自己的弹窗（FLEXing 规则编辑器 / 提示）不吞，避免把工具自己的说明当越狱提示。
    NSString *presenterClass = NSStringFromClass(object_getClass(presenter)) ?: @"";
    if ([presenterClass hasPrefix:@"FLEX"]) return NO;
    NSString *presentedClass = NSStringFromClass(object_getClass(presented)) ?: @"";
    if ([presentedClass hasPrefix:@"FLEX"]) return NO;

    UIAlertController *alert = (UIAlertController *)presented;
    return FLEXingJBSAlertTextShouldSwallow(alert.title, alert.message);
}

/// 读取旧式 UIAlertView 的 title / message（不触发 KVC，直接发消息）。
static NSString * _Nullable FLEXingJBSAlertViewText(id alertView, const char *selectorName) {
    SEL selector = sel_registerName(selectorName);
    if (!alertView || !selector || ![alertView respondsToSelector:selector]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(alertView, selector);
    return [value isKindOfClass:NSString.class] ? (NSString *)value : nil;
}

/// 3.10.59：没被吞掉的 UIAlertController 弹一次记一行 `jbshield.alert.seen`
/// （宿主类 + 标题 + 正文，最多 6 条）。工行 trace 里 `alert=0` 但进程 8.4s 静默退出，
/// 分不清「没弹窗直接 exit」还是「弹了带风险文案的弹窗但关键词没命中」，先记原文再谈吞不吞。
static int gJBSAlertSeenCount = 0;

static void FLEXingJBSLogAlertSeen(id presenter, id presented) {
    if (FLEXingJBSInCrashContext() || !presented) return;
    static __thread int inAlertSeen = 0;
    if (inAlertSeen) return;
    NSString *presenterClass = NSStringFromClass(object_getClass(presenter)) ?: @"";
    if ([presenterClass hasPrefix:@"FLEX"]) return;
    if (__atomic_load_n(&gJBSAlertSeenCount, __ATOMIC_RELAXED) >= 6) return;
    inAlertSeen = 1;
    UIAlertController *alert = (UIAlertController *)presented;
    NSString *line = [NSString stringWithFormat:@"%@ | %@ | %@", presenterClass,
                      alert.title ?: @"", alert.message ?: @""];
    if (line.length > 200) line = [line substringToIndex:200];
    __atomic_fetch_add(&gJBSAlertSeenCount, 1, __ATOMIC_RELAXED);
    FLEXingTraceLaunch(@"jbshield.alert.seen", line);
    inAlertSeen = 0;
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
                id result = ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigContentsOfDirectory)(selfObj, sel, path, error);
                return FLEXingJBSIsActive() ? FLEXingJBSFilterDirectoryResult(result, NO) : result;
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
                id result = ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigSubpathsOfDirectory)(selfObj, sel, path, error);
                return FLEXingJBSIsActive() ? FLEXingJBSFilterDirectoryResult(result, NO) : result;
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
                id result = ((id (*)(id, SEL, NSString *))gJBSOrigEnumeratorAtPath)(selfObj, sel, path);
                if (FLEXingJBSIsActive() && result) {
                    return [[FLEXingJBSFilteredEnumerator alloc] initWithEnumerator:result urlMode:NO];
                }
                return result;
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
                id result = ((id (*)(id, SEL, NSURL *, NSArray *, NSDirectoryEnumerationOptions, NSError **))gJBSOrigContentsOfDirectoryAtURL)(selfObj, sel, url, keys, options, error);
                return FLEXingJBSIsActive() ? FLEXingJBSFilterDirectoryResult(result, YES) : result;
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
                id result = ((id (*)(id, SEL, NSString *))gJBSOrigSubpathsAtPath)(selfObj, sel, path);
                return FLEXingJBSIsActive() ? FLEXingJBSFilterDirectoryResult(result, NO) : result;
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

        // NSURL 目录枚举（errorHandler 版）：隐藏目录返回 nil。
        sel = @selector(enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigEnumeratorAtURL = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSURL *url,
                                                         __unsafe_unretained NSArray *keys,
                                                         NSDirectoryEnumerationOptions options,
                                                         __unsafe_unretained id errorHandler) {
                if (FLEXingJBSIsActive() && [url isKindOfClass:NSURL.class] &&
                    FLEXingJBSPathShouldHide(url.path)) return nil;
                id result = ((id (*)(id, SEL, NSURL *, NSArray *, NSDirectoryEnumerationOptions, id))gJBSOrigEnumeratorAtURL)(selfObj, sel, url, keys, options, errorHandler);
                if (FLEXingJBSIsActive() && result) {
                    return [[FLEXingJBSFilteredEnumerator alloc] initWithEnumerator:result urlMode:YES];
                }
                return result;
            });
            FLEXingJBSInstallMethodHookLocked(fmClass, NSStringFromSelector(sel), replacement);
        }

        // 文件系统属性查询（检测「/ 是否可写」「设备容量是否异常」会用到）：隐藏路径返回不存在。
        sel = @selector(attributesOfFileSystemForPath:error:);
        method = class_getInstanceMethod(fmClass, sel);
        if (method && !FLEXingJBSHasHookForMethod(method)) {
            gJBSOrigAttributesOfFileSystem = method_getImplementation(method);
            replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                         __unsafe_unretained NSString *path,
                                                         NSError * __autoreleasing *error) {
                if (FLEXingJBSIsActive() && FLEXingJBSPathShouldHide(path)) {
                    FLEXingJBSSetNoSuchFileError(error, path);
                    return nil;
                }
                return ((id (*)(id, SEL, NSString *, NSError **))gJBSOrigAttributesOfFileSystem)(selfObj, sel, path, error);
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

    // ── NSURL -resourceValuesForKeys:error:：隐藏路径的资源值查询视为不存在 ──
    sel = @selector(resourceValuesForKeys:error:);
    method = urlClass ? class_getInstanceMethod(urlClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigURLResourceValues = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^id(__unsafe_unretained id selfObj,
                                                     __unsafe_unretained NSArray *keys,
                                                     NSError * __autoreleasing *error) {
            if (FLEXingJBSIsActive() && [selfObj isKindOfClass:NSURL.class] &&
                FLEXingJBSPathShouldHide(((NSURL *)selfObj).path)) {
                FLEXingJBSSetNoSuchFileError(error, ((NSURL *)selfObj).path);
                return nil;
            }
            return ((id (*)(id, SEL, NSArray *, NSError **))gJBSOrigURLResourceValues)(selfObj, sel, keys, error);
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
            if (FLEXingJBSIsActive()) {
                FLEXingJBProbeRecordHit(FLEXingJBProbeKindProxy, "NSURLSessionConfiguration.connectionProxyDictionary");
                FLEXingJBSLogHotHit(@"proxy", @"NSURLSessionConfiguration.connectionProxyDictionary");
                return nil;
            }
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
                if (FLEXingJBProbeEnvShouldHide(name.UTF8String)) {
                    FLEXingJBProbeRecordHit(FLEXingJBProbeKindEnv, name.UTF8String);
                    FLEXingJBSLogHotHit(@"env", name);
                    continue;
                }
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
                FLEXingJBProbeRecordHit(FLEXingJBProbeKindAlert, "UIAlertController");
                NSString *alertTitle = [(UIAlertController *)presented title];
                FLEXingJBSLogHotHit(@"alert", alertTitle ?: @"UIAlertController");
                FLEXingTraceLaunch(@"jbshield.alert.swallowed", @"jailbreak alert suppressed");
                return;
            }
            if (FLEXingJBSIsActive() && [presented isKindOfClass:UIAlertController.class]) {
                FLEXingJBSLogAlertSeen(selfObj, presented);
            }
            ((void (*)(id, SEL, id, BOOL, id))gJBSOrigPresentViewController)(selfObj, sel, presented, animated, completion);
        });
        FLEXingJBSInstallMethodHookLocked(vcClass, NSStringFromSelector(sel), replacement);
    }

    // ── UIAlertView -show：旧式风险提示弹窗同样吞掉（仍被大量 App 使用）──
    Class alertViewClass = NSClassFromString(@"UIAlertView");
    sel = @selector(show);
    method = alertViewClass ? class_getInstanceMethod(alertViewClass, sel) : NULL;
    if (method && !FLEXingJBSHasHookForMethod(method)) {
        gJBSOrigAlertViewShow = method_getImplementation(method);
        replacement = imp_implementationWithBlock(^(__unsafe_unretained id selfObj) {
            if (FLEXingJBSIsActive()) {
                NSString *title = FLEXingJBSAlertViewText(selfObj, "title");
                NSString *message = FLEXingJBSAlertViewText(selfObj, "message");
                if (FLEXingJBSAlertTextShouldSwallow(title, message)) {
                    FLEXingJBProbeRecordHit(FLEXingJBProbeKindAlert, "UIAlertView");
                    FLEXingTraceLaunch(@"jbshield.alert.swallowed", @"jailbreak alert suppressed (UIAlertView)");
                    return;
                }
            }
            ((void (*)(id, SEL))gJBSOrigAlertViewShow)(selfObj, sel);
        });
        FLEXingJBSInstallMethodHookLocked(alertViewClass, NSStringFromSelector(sel), replacement);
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

#pragma mark - 命中汇总（启动诊断）

static BOOL gJBSHitReportScheduled = NO;
static NSString *gJBSLastHitSummary = nil;

/// 命中变化时往启动 trace 追加一条 jbshield.hits（同一份摘要不重复写）。
/// 只在主队列的通知回调 / 延迟块里调用：不碰 C 钩子热路径。
static void FLEXingJBSWriteHitSnapshot(NSString *reason) {
    NSString *summary = FLEXingJBProbeHitSummary();
    if (summary.length == 0) return;
    NSString *detail = [NSString stringWithFormat:@"%@ (%@)", summary, reason ?: @"snapshot"];
    @synchronized (FLEXingJailbreakShield.class) {
        if ([gJBSLastHitSummary isEqualToString:detail]) return;
        gJBSLastHitSummary = [detail copy];
    }
    FLEXingTraceLaunch(@"jbshield.hits", detail);
}

/// 启动后异步挂上汇总时机：runtime 就绪（主队列 runloop 启动 + 0.35s）后 4s、
/// 进入后台、即将退出各快照一次。全部延迟执行，不在 %ctor 阶段碰 UIApplication。
static void FLEXingJBSScheduleHitReport(void) {
    @synchronized (FLEXingJailbreakShield.class) {
        if (gJBSHitReportScheduled) return;
        gJBSHitReportScheduled = YES;
    }
    FLEXingRunWhenRuntimeReady(^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            FLEXingJBSWriteHitSnapshot(@"background");
        }];
        [center addObserverForName:UIApplicationWillTerminateNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            FLEXingJBSWriteHitSnapshot(@"terminate");
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FLEXingJBSWriteHitSnapshot(@"4s");
        });
    });
}

// ─── 3.10.54 进程环境脱敏（C 钩子不可用时的兜底）─────────────────────────────
// roothide 注入后 App 的 environ 里会带 DYLD_INSERT_LIBRARIES=.../systemhook-*.dylib；
// 越狱检测最常见的一行就是 getenv("DYLD_INSERT_LIBRARIES")。MSHookFunction 取不到时
// getenv C 钩子装不上，这里在 %ctor 阶段（App main 之前）直接从 environ 抹掉注入变量，
// 让 getenv / NSProcessInfo.environment 都看不到；dyld 已按启动时环境完成加载，删除
// 不会卸载已注入的库。不碰 JBROOT 等 roothide 运行时自身依赖的变量。
extern char **environ;

// 3.10.56：连 JBROOT 一起物理抹掉。3.10.55 的途虎 crash.probe 显示 App 枚举完镜像后
// 竟然直接去探 `.jbroot-<hash>/usr/lib/TweakInject/OSAnalytics.plist` 与 `.thebootstrapped`
// —— 这个 jbroot 哈希只有从环境里读到 JBROOT 或其原始 environ（绕开 _NSGetEnviron 钩子，
// 直接读 environ 符号）才拿得到。JBROOT 留在物理环境里就是活的泄露源；getenv 钩子自
// 3.10.54 起本来就对 JBROOT 返回 NULL，roothide 的 jbroot() 在 dyld 加载期已缓存好根路径，
// 运行期物理删除不再影响它。
// 3.10.59：unsetenv 只摘掉用户态 environ 指针数组里的条目，exec 时内核保存在进程栈顶的
// 原始 "NAME=VALUE" 字符串还在内存里；`sysctl {CTL_KERN, KERN_PROC, KERN_PROCARGS2, pid}`
// 返回的正是这段用户栈内存 —— 加固 SDK 用内联 svc 直调（绕过 sysctl/syscall 钩子）仍能
// 读到 JBROOT / DYLD_INSERT_LIBRARIES 里的精确 jbroot 哈希。这里在 unsetenv 之前把命中
// 探针的条目原地覆写为不含 '=' 的 'x' 填充（长度不变、不动 argv、不动其它变量），
// 从源头抹掉内核仍可读到的副本。
static void FLEXingJBSSanitizeProcessEnvironment(void) {
    if (!environ) return;
    char names[32][128];
    char *rawEntries[32];
    int count = 0;
    for (char **cursor = environ; *cursor && count < 32; cursor++) {
        char *entry = *cursor;
        const char *eq = strchr(entry, '=');
        if (!eq) continue;
        size_t length = (size_t)(eq - entry);
        if (length == 0 || length >= 128) continue;
        char name[128];
        memcpy(name, entry, length);
        name[length] = '\0';
        if (!FLEXingJBProbeEnvShouldHide(name)) continue;
        snprintf(names[count], sizeof(names[count]), "%s", name);
        rawEntries[count] = entry;
        count++;
    }
    for (int i = 0; i < count; i++) {
        char *entry = rawEntries[i];
        size_t total = strlen(entry);
        if (total > 0) memset(entry, 'x', total);
    }
    for (int i = 0; i < count; i++) unsetenv(names[i]);
}

static void FLEXingJBSBuildFilteredEnviron(void) {
    if (!environ || __atomic_load_n(&gJBSFilteredEnviron, __ATOMIC_ACQUIRE)) return;
    size_t kept = 0;
    for (char **cursor = environ; *cursor; cursor++) {
        const char *entry = *cursor;
        const char *eq = strchr(entry, '=');
        if (!eq) continue;
        size_t length = (size_t)(eq - entry);
        if (length == 0 || length >= 128) continue;
        char name[128];
        memcpy(name, entry, length);
        name[length] = '\0';
        if (FLEXingJBProbeEnvShouldHide(name)) continue;  // 含 JBROOT
        kept++;
    }
    char **filtered = (char **)calloc(kept + 1, sizeof(char *));
    if (!filtered) return;
    size_t written = 0;
    for (char **cursor = environ; *cursor && written < kept; cursor++) {
        const char *entry = *cursor;
        const char *eq = strchr(entry, '=');
        if (!eq) continue;
        size_t length = (size_t)(eq - entry);
        if (length == 0 || length >= 128) continue;
        char name[128];
        memcpy(name, entry, length);
        name[length] = '\0';
        if (FLEXingJBProbeEnvShouldHide(name)) continue;
        filtered[written] = strdup(entry);
        if (!filtered[written]) break;
        written++;
    }
    filtered[written] = NULL;
    __atomic_store_n(&gJBSFilteredEnviron, filtered, __ATOMIC_RELEASE);
}

// 3.10.59 自检：用原始 sysctl（绕过自家钩子）读一次 kern.procargs2，统计其中仍以
// "NAME=VALUE" 形式出现的探针环境变量个数。返回 >0 说明内核可见的原始栈字符串仍带
// JBROOT / DYLD_*（原地覆写没生效或被别的路径重新写回），返回 -1 表示取不到。
static int FLEXingJBSAuditNativeProcArgsLeak(void) {
    if (!gOrigSysctl) return -1;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROCARGS2, 0};
    mib[3] = getpid();
    size_t size = 0;
    if (gOrigSysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return -1;
    if (size > 64 * 1024) size = 64 * 1024;
    char *buffer = (char *)malloc(size);
    if (!buffer) return -1;
    int leaks = 0;
    if (gOrigSysctl(mib, 4, buffer, &size, NULL, 0) == 0 && size > sizeof(int) + 1) {
        size_t pos = sizeof(int);
        while (pos < size) {
            size_t start = pos;
            while (pos < size && buffer[pos] != '\0') pos++;
            size_t length = pos - start;
            if (length > 1) {
                size_t probeLimit = length < 127 ? length : 127;
                const char *eq = (const char *)memchr(buffer + start, '=', probeLimit);
                if (eq) {
                    size_t nameLength = (size_t)(eq - (buffer + start));
                    if (nameLength > 0 && nameLength < 127) {
                        char name[128];
                        memcpy(name, buffer + start, nameLength);
                        name[nameLength] = '\0';
                        if (FLEXingJBProbeEnvShouldHide(name)) leaks++;
                    }
                }
            }
            pos++;
        }
    }
    free(buffer);
    return leaks;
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
    FLEXingJBSBuildImageTokenTable();

    // C 层路径过滤（stat/lstat/access/fopen/opendir/getenv）：并入内置隐藏路径。
    // 必须在额外 C 钩子之前调用：PackRuntime 要先通过真实 dlsym 拿到 MSHookFunction。
    // 同时 PackRuntime 会预计算「调用方豁免地址区间表」（roothide/ellekit/系统运行时），
    // 这里不再做任何 dladdr 运行时查询。
    [FLEXingPackRuntime startForBundle:bundleIdentifier];

    BOOL needInstall = NO;
    [gJBSLock lock];
    if (!FLEXingJBSIsActive() || ![gJBSBundleID isEqualToString:bundleIdentifier]) {
        gJBSBundleID = [bundleIdentifier copy];
        __atomic_store_n(&gJBSActive, 1, __ATOMIC_RELEASE);
        needInstall = YES;
        // 每次冷启动首次武装清零命中统计，诊断里的 jbshield.hits 只反映本次启动。
        FLEXingJBProbeResetHits();
        @synchronized (FLEXingJailbreakShield.class) {
            [gJBSHotHitSeen removeAllObjects];
            gJBSHotHitCount = 0;
        }
    }
    if (needInstall) {
        FLEXingJBSInstallObjCHooksLocked();
    }
    [gJBSLock unlock];

    if (needInstall) {
        FLEXingJBSSanitizeProcessEnvironment();
        FLEXingJBSBuildFilteredEnviron();
        FLEXingJBSInstallExtraCHooksIfNeeded();
        int rawLeaks = FLEXingJBSAuditNativeProcArgsLeak();
        FLEXingTraceLaunch(@"jbshield.audit",
            [NSString stringWithFormat:@"procargsLeak=%d imageCovers=%d",
                rawLeaks, __atomic_load_n(&gJBSCoverImageCount, __ATOMIC_ACQUIRE)]);
        FLEXingJBSScheduleHitReport();
    }

    [gJBSLock lock];
    NSUInteger objcHookCount = gJBSMethodHooks.count;
    [gJBSLock unlock];

    FLEXingTraceLaunch(@"jbshield.start",
        [NSString stringWithFormat:@"bundle=%@ objcHooks=%lu cPathFilter=%@",
            bundleIdentifier, (unsigned long)objcHookCount,
            [FLEXingPackRuntime isCPathFilterActive] ? @"YES" : @"NO"]);
}

- (void)stop {
    FLEXingJBSEnsureState();
    BOOL wasActive = FLEXingJBSIsActive();
    __atomic_store_n(&gJBSActive, 0, __ATOMIC_RELEASE);
    [gJBSLock lock];
    FLEXingJBSRestoreHooksLocked(gJBSMethodHooks);
    gJBSBundleID = nil;
    [gJBSLock unlock];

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
    BOOL enabled = FLEXingJBSIsActive();
    NSString *bundleID = gJBSBundleID ?: @"";
    [gJBSLock unlock];
    return @{
        @"enabled": @(enabled),
        @"bundle": bundleID,
        @"hooks": hooks,
        @"autoMethodHookCount": @0,
        @"autoMethodHooks": @[],
        @"cPathFilterActive": @([FLEXingPackRuntime isCPathFilterActive]),
        @"hits": FLEXingJBProbeHitSnapshot() ?: @{},
        @"hitSummary": FLEXingJBProbeHitSummary() ?: @""
    };
}

@end
