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
static CFDictionaryRef gJBSProxyEmptySettings = NULL;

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

// ── dyld 镜像名：隐藏的镜像按同名占位系统库返回，不改索引 / 计数 / header / slide，
//    避免与未 hook 的 dyld API 索引错位导致系统框架读到错误镜像而崩溃。 ──────────
static const char *FLEXingJBSDyldGetImageName(uint32_t index) {
    const char *name = gOrigDyldGetImageName ? gOrigDyldGetImageName(index) : NULL;
    if (name && FLEXingJBSIsActive() && FLEXingJBSCImageHidden(name)) {
        return "/System/Library/Frameworks/Foundation.framework/Foundation";
    }
    return name;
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
        if (name && FLEXingJBSCImageHidden(name)) continue;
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

// 正常 App 在沙盒里 fork 必然失败：越狱环境常被用来做行为检测。
static pid_t FLEXingJBSFork(void) {
    if (FLEXingJBSIsActive()) { errno = EPERM; return -1; }
    return gOrigFork ? gOrigFork() : -1;
}

// ── 代理 / VPN 环境伪装：CFNetworkCopySystemProxySettings 返回空设置（预建空字典，纯 CF） ──
static CFDictionaryRef FLEXingJBSCopySystemProxySettings(void) {
    if (FLEXingJBSIsActive()) {
        CFDictionaryRef empty = __atomic_load_n(&gJBSProxyEmptySettings, __ATOMIC_ACQUIRE);
        if (empty) return (CFDictionaryRef)CFRetain(empty);
    }
    return gOrigCopySystemProxySettings ? gOrigCopySystemProxySettings() : NULL;
}

static void FLEXingJBSInstallExtraCHooksIfNeeded(void) {
    if (gJBSCHooksInstalled) return;
    gJBSCHooksInstalled = YES;

    if (!gJBSProxyEmptySettings) {
        gJBSProxyEmptySettings = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                                                    &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    }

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
    sym = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
    if (sym) hookFn(sym, (void *)FLEXingJBSDyldGetImageName, (void **)&gOrigDyldGetImageName);
    sym = dlsym(RTLD_DEFAULT, "objc_copyImageNames");
    if (sym) hookFn(sym, (void *)FLEXingJBSCopyImageNames, (void **)&gOrigCopyImageNames);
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
    sym = dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");
    if (sym) hookFn(sym, (void *)FLEXingJBSCopySystemProxySettings, (void **)&gOrigCopySystemProxySettings);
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
    // 同时 PackRuntime 会预计算「调用方豁免地址区间表」（roothide/ellekit/系统运行时），
    // 这里不再做任何 dladdr 运行时查询。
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
        @"cPathFilterActive": @([FLEXingPackRuntime isCPathFilterActive])
    };
}

@end
