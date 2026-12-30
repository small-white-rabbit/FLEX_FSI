//
//  FLEXingConfig.m
//  Shared rootless configuration helpers for FLEXing.
//

#import "FLEXingConfig.h"
#import "FLEXingAppConfig.h"
#import "FLEXingJailbreakProbes.h"
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <errno.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <time.h>
#import <stdio.h>
#import <mach/mach_time.h>
#import <signal.h>
#import <dlfcn.h>
#import <stdint.h>
#import <strings.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <sys/ucontext.h>

// ─── 进程启动计时（冷启动窗口判定）──────────────────────────────────────────
// 2026-12-07 血泪：NSProcessInfo.systemUptime 是「设备开机时长」，不是进程启动
// 时长。此前备用跳过用它做 `> 10.0` / `<= 10.0` 判定，设备开机几分钟后这些条件
// 就恒为真/假，导致 33 次扫描全部在调用扫描函数前 return、事件钩子永不激活——
// 功能完全空转。这里用 mach_absolute_time 单调时钟，基准在 dylib 加载（constructor）
// 时取一次，得到真正的「本进程启动至今」秒数。
static uint64_t gFLEXingProcessStartMachTime = 0;
static mach_timebase_info_data_t gFLEXingMachTimebase;

__attribute__((constructor))
static void FLEXingProcessStartMarker(void) {
    gFLEXingProcessStartMachTime = mach_absolute_time();
    mach_timebase_info(&gFLEXingMachTimebase);
}

NSTimeInterval FLEXingProcessElapsedSinceLaunch(void) {
    if (gFLEXingProcessStartMachTime == 0) return 0.0;
    uint64_t elapsed = mach_absolute_time() - gFLEXingProcessStartMachTime;
    if (gFLEXingMachTimebase.denom == 0) return 0.0;
    // numer/denom 把 mach tick 转纳秒，再转秒。
    return (NSTimeInterval)elapsed * (NSTimeInterval)gFLEXingMachTimebase.numer
           / (NSTimeInterval)gFLEXingMachTimebase.denom / 1e9;
}

// The tweak and the Settings pane resolve the same preference file through this
// helper. ROOT_PATH_NS maps to jbroot() on roothide and to
// THEOS_PACKAGE_INSTALL_PREFIX on rootless, so both processes agree on the path.
#ifdef FLEXING_MANAGER_APP
// 独立 App 不硬链 libroothide；路径在运行时解析，见本文件末尾 FLEXingResolveRootPath。
#else
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingPreferencesChangedNotification = @"com.github.devnoname120.flexing.preferenceschanged";

static NSString * const FLEXingApplicationsKey = @"Applications";
static NSString * const FLEXingEnabledKey = @"Enabled";
static NSString * const FLEXingAutoShowKey = @"AutoShow";
static NSString * const FLEXingAdjustmentsKey = @"Adjustments";
static NSString * const FLEXingUpdatedKey = @"Updated";
static NSString * const FLEX4BetaGlobalAutoShowKey = @"GlobalAutoShow";

NSString *FLEXingPreferencesPath(void) {
    // Must stay ROOT_PATH_NS-based: a hardcoded /var/mobile path is only valid on
    // rootful installs and silently returns nil settings on roothide, where the
    // jailbreak root lives under a randomized jbroot directory.
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/com.github.devnoname120.flexing.plist");
}

BOOL FLEXingPathExists(NSString *path) {
    return FLEXingPathExistsAndIsDirectory(path, NULL);
}

BOOL FLEXingPathExistsAndIsDirectory(NSString *path, BOOL * _Nullable isDirectory) {
    if (isDirectory) *isDirectory = NO;
    if (path.length == 0) return NO;
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath) return NO;
    struct stat st;
    if (stat(fsPath, &st) != 0) return NO;
    if (isDirectory) *isDirectory = S_ISDIR(st.st_mode);
    return YES;
}

// 容器路径发现：给「启动诊断 trace / 规则审计 / 广告记忆」等共用。
// 注意：实现在这里而非 FLEXingAppConfig.m，因为 FLEXingShare 扩展只编译
// FLEXingConfig.m，引用 AppConfig 会链接失败（2.3.24 CI）。
/// 所有可能的记忆文件路径。管理 App 下用与 FLEXingRuleStore 容器镜像完全相同的
/// 发现逻辑（LSApplicationWorkspace 的真实容器 + 自身容器父目录 + 常见挂载点兜底），
/// 不再只硬编码两个 /var/mobile 前缀——roothide 下前缀与实际路径不一致会全漏。
/// 注入进程只返回「本进程容器」，不越权扫别的 App。
NSArray<NSString *> *FLEXingAppContainerPreferencePaths(NSString *fileName) {
    if (fileName.length == 0) return @[];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSString *relative = [@"Library/Preferences" stringByAppendingPathComponent:fileName];
    void (^add)(NSString *) = ^(NSString *container) {
        if (container.length == 0) return;
        NSString *p = [container stringByAppendingPathComponent:relative];
        if (![paths containsObject:p]) [paths addObject:p];
    };
    NSString *home = NSHomeDirectory();
    add(home);
#ifdef FLEXING_MANAGER_APP
    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        SEL defaultSelector = NSSelectorFromString(@"defaultWorkspace");
        SEL listSelector = NSSelectorFromString(@"allInstalledApplications");
        if (workspaceClass && [workspaceClass respondsToSelector:defaultSelector]) {
            id workspace = ((id (*)(id, SEL))[workspaceClass methodForSelector:defaultSelector])(workspaceClass, defaultSelector);
            if (workspace && [workspace respondsToSelector:listSelector]) {
                NSArray *proxies = ((id (*)(id, SEL))[workspace methodForSelector:listSelector])(workspace, listSelector);
                if (![proxies isKindOfClass:NSArray.class]) proxies = nil;
                for (id proxy in proxies) {
                    SEL containerSelector = NSSelectorFromString(@"dataContainerURL");
                    if (![proxy respondsToSelector:containerSelector]) continue;
                    id url = ((id (*)(id, SEL))[proxy methodForSelector:containerSelector])(proxy, containerSelector);
                    if ([url isKindOfClass:NSURL.class]) add([(NSURL *)url path]);
                }
            }
        }
    } @catch (__unused NSException *e) { }

    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *parent = [home stringByDeletingLastPathComponent];
    if ([parent.lastPathComponent isEqualToString:@"Application"]) [roots addObject:parent];
    [roots addObject:@"/var/mobile/Containers/Data/Application"];
    [roots addObject:@"/private/var/mobile/Containers/Data/Application"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *root in roots) {
        NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:root error:nil] ?: @[];
        for (NSString *child in children) add([root stringByAppendingPathComponent:child]);
    }
#endif
    return paths;
}

// ─── 启动链路追踪（注入诊断）──────────────────────────────────────────────
// 核心约束：日志必须在 tweak 生命周期的最早期、且完全不依赖 FLEX / plist 写入 /
// 主线程 UI 就能落盘。用 POSIX open(O_APPEND) + write 单行追加，多进程并发不会
// 互相覆盖（不像共享 plist 的 read-modify-write）。
//
// 2026-12-07 修复「注入诊断页整页空白」：原实现只写两个路径，两个在注入进程里
// 都必然失败，且失败被静默吞掉，导致诊断页永远空白、四轮排查全部失去依据：
//   ① jbroot 路径：trace 文件首次不存在时 jbroot() 原样返回真实 /var/mobile/...，
//      注入进程是沙盒，写共享 Preferences 目录被拒 → open() 返回 -1；
//   ② /tmp 路径：注入 App 里的 /tmp 是它自己沙盒内的 tmp，管理 App 根本读不到。
// 现改为「多候选全部尝试」：优先写本进程容器（沙盒内一定可写，与 FLEXingRuleStore
// 的容器镜像同一思路），再补沙盒 tmp / jbroot / 真实 /tmp；并新增路径自检报告，
// 让诊断页即使在写不进去时也能显示每条路径的 errno，而不是一片空白。
static NSString * const FLEXingLaunchTraceFileName = @"com.github.devnoname120.flexing.launchtrace.log";

NSString *FLEXingLaunchTracePath(void) {
    return [[FLEXingPreferencesPath() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

static NSString *FLEXingLaunchTraceTmpPath(void) {
    return [@"/tmp" stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 本进程沙盒容器内的 trace 路径：注入进程唯一保证可写的位置。
// 独立 App 有 no-sandbox 权限，可以反过来扫描各 App 容器把它读出来。
static NSString *FLEXingLaunchTraceContainerPath(void) {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    if (library.length == 0) return nil;
    NSString *preferences = [library stringByAppendingPathComponent:@"Preferences"];
    return [preferences stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 本进程沙盒 tmp：容器目录不可用时的第二道兜底。
static NSString *FLEXingLaunchTraceSandboxTmpPath(void) {
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length == 0) return nil;
    return [tmp stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
}

// 注入侧写入候选：全部尝试，只要有一条成功即可（沙盒决定了只有前两条现实可用）。
static NSArray<NSString *> *FLEXingLaunchTraceWritePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length && ![paths containsObject:path]) [paths addObject:path];
    };
    add(FLEXingLaunchTraceContainerPath());
    add(FLEXingLaunchTraceSandboxTmpPath());
    add(FLEXingLaunchTracePath());
    add(FLEXingLaunchTraceTmpPath());
    return paths;
}

static NSDateFormatter *FLEXingLaunchTraceFormatter(void) {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    return formatter;
}

// 2.3.63：trace 按「记录条数」封顶，防止文件随启动次数持续增长。
// 之前只在超过 512KB 时按字节裁到 200KB：小设备/长期使用前会在 0~512KB 之间无界增长，
// 且裁剪只按体积不按条数，单次启动（10~20 行）能保留多少历史不可控。
// 现在：默认保留最近 FLEXingLaunchTraceMaxLines 行（约 25 次冷启动），硬上限 256KB；
// 每次追加前只读文件尾部窗口做行数判定（通常 <100KB，一次 read），未超限零改动返回；
// 超限时按整行边界保留最后 N 行，文件开头写一条 `trace.trimmed` 标记行（含丢弃/保留
// 的行数与字节数），读侧跳过该标记不当作启动步骤。
// 2.3.91：再叠加按时间裁剪——只保留最近 7 天的启动记录，避免启动次数少时旧条目长期堆积。
static const NSUInteger FLEXingLaunchTraceMaxLines = 400;    // 触发阈值：超过即裁剪
static const NSUInteger FLEXingLaunchTraceKeepLines = 300;   // 触发后保留：留 100 行余量，避免每次追加都重写
static const off_t FLEXingLaunchTraceMaxBytes = 256 * 1024;
static const NSTimeInterval FLEXingLaunchTraceRetentionSeconds = 7 * 24 * 60 * 60;  // 保留最近 7 天

/// 解析行首 "MM-dd HH:mm:ss.SSS" 时间（无年份，按读侧同样规则补当前年，跨年回退一年）。
static time_t FLEXingLaunchTraceParseLineTime(const char *line, size_t length) {
    if (!line || length < 14) return 0;
    int month = 0, day = 0, hour = 0, minute = 0, second = 0;
    if (sscanf(line, "%2d-%2d %2d:%2d:%2d", &month, &day, &hour, &minute, &second) != 5) return 0;
    if (month < 1 || month > 12 || day < 1 || day > 31 ||
        hour < 0 || hour > 23 || minute < 0 || minute > 59 ||
        second < 0 || second > 60) return 0;
    time_t now = time(NULL);
    struct tm nowParts;
    localtime_r(&now, &nowParts);
    struct tm parts;
    memset(&parts, 0, sizeof(parts));
    parts.tm_year = nowParts.tm_year;
    parts.tm_mon = month - 1;
    parts.tm_mday = day;
    parts.tm_hour = hour;
    parts.tm_min = minute;
    parts.tm_sec = second;
    parts.tm_isdst = -1;
    time_t stamp = mktime(&parts);
    if (stamp == (time_t)-1) return 0;
    if (stamp > now + 24 * 60 * 60) {
        parts.tm_year -= 1;
        parts.tm_isdst = -1;
        stamp = mktime(&parts);
    }
    return stamp == (time_t)-1 ? 0 : stamp;
}

/// 裁剪标记行本身带时间戳但不是启动记录，按时间裁剪时跳过它。
static BOOL FLEXingLaunchTraceLineIsTrimMarker(const char *line, size_t length) {
    static const char needle[] = "| trace.trimmed |";
    const size_t needleLength = sizeof(needle) - 1;
    if (!line || length < needleLength) return NO;
    for (size_t i = 0; i + needleLength <= length; i++) {
        if (memcmp(line + i, needle, needleLength) == 0) return YES;
    }
    return NO;
}

static void FLEXingTrimLaunchTraceIfNeeded(const char *fsPath) {
    if (!fsPath) return;
    struct stat st;
    if (stat(fsPath, &st) != 0) return;
    if (st.st_size <= 0) return;

    // 只读尾部窗口（最多 256KB）：包含全部历史或至少覆盖保留行数。
    const size_t window = 256 * 1024;
    off_t start = st.st_size > (off_t)window ? st.st_size - (off_t)window : 0;
    int readFD = open(fsPath, O_RDONLY);
    if (readFD < 0) return;
    if (lseek(readFD, start, SEEK_SET) == (off_t)-1) {
        close(readFD);
        return;
    }
    size_t remaining = (size_t)(st.st_size - start);
    char *buffer = malloc(remaining > 0 ? remaining : 1);
    if (!buffer) {
        close(readFD);
        return;
    }
    size_t total = 0;
    while (total < remaining) {
        ssize_t n = read(readFD, buffer + total, remaining - total);
        if (n <= 0) break;
        total += (size_t)n;
    }
    close(readFD);
    if (total == 0) {
        free(buffer);
        return;
    }

    // 统计窗口内的换行数（末尾无换行的半行按最后一行计）。
    size_t lineCount = 0;
    for (size_t i = 0; i < total; i++) {
        if (buffer[i] == '\n') lineCount++;
    }
    if (total > 0 && buffer[total - 1] != '\n') lineCount++;

    BOOL overBytes = st.st_size > FLEXingLaunchTraceMaxBytes;
    BOOL overLines = (start > 0) || lineCount > FLEXingLaunchTraceMaxLines;

    // 按时间裁剪：只保留最近 7 天的记录。只在读到完整文件时判定（start > 0 时
    // 文件已超过尾部窗口，交给行数裁剪处理）。
    BOOL overAge = NO;
    size_t ageKeepStart = 0;
    if (start == 0) {
        time_t cutoff = time(NULL) - (time_t)FLEXingLaunchTraceRetentionSeconds;
        size_t lineStart = 0;
        BOOL foundRecent = NO;
        BOOL anyDataLine = NO;
        for (size_t i = 0; i <= total; i++) {
            if (i < total && buffer[i] != '\n') continue;
            size_t lineLength = i - lineStart;
            if (lineLength > 0 &&
                !FLEXingLaunchTraceLineIsTrimMarker(buffer + lineStart, lineLength)) {
                time_t stamp = FLEXingLaunchTraceParseLineTime(buffer + lineStart, lineLength);
                if (stamp != 0) {
                    anyDataLine = YES;
                    if (stamp >= cutoff) {
                        ageKeepStart = lineStart;
                        foundRecent = YES;
                        break;
                    }
                    overAge = YES;   // 早于保留窗口
                }
            }
            lineStart = i + 1;
        }
        // 有数据行但全部早于保留窗口：丢弃全部旧记录（新记录随后追加）。
        if (!foundRecent && anyDataLine) {
            overAge = YES;
            ageKeepStart = total;
        }
    }
    if (!overBytes && !overLines && !overAge) {
        free(buffer);
        return;
    }

    // 从末尾倒着数 KeepLines 个换行，确定保留区起点（保证从整行开始）；
    // 留出 MaxLines - KeepLines 的余量，裁剪后要再积累 100 行才会触发下一次重写。
    size_t keepStart = 0;
    if (overLines && lineCount > FLEXingLaunchTraceMaxLines) {
        size_t seen = 0;
        size_t i = total;
        while (i > 0) {
            i--;
            if (buffer[i] == '\n') {
                if (seen == FLEXingLaunchTraceKeepLines) {
                    keepStart = i + 1;
                    break;
                }
                seen++;
            }
        }
    }
    // 末尾无换行时上面的计数会把最后半行多算一行，这里不需要额外修正：宁可多留一行。
    if (overAge && ageKeepStart > keepStart) keepStart = ageKeepStart;
    if (keepStart >= total) keepStart = total;

    size_t droppedLines = 0;
    for (size_t i = 0; i < keepStart; i++) {
        if (buffer[i] == '\n') droppedLines++;
    }
    size_t keptLines = lineCount > droppedLines ? lineCount - droppedLines : 0;
    size_t keptBytes = total - keepStart;

    NSString *marker = [NSString stringWithFormat:
        @"%@ | pid=%d | bundle=%@ | proc=%@ | trace.trimmed | droppedLines=%zu keptLines=%zu droppedBytes=%lld keptBytes=%zu\n",
        [FLEXingLaunchTraceFormatter() stringFromDate:[NSDate date]],
        getpid(),
        NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
        NSProcessInfo.processInfo.processName ?: @"(none)",
        droppedLines, keptLines,
        (long long)(st.st_size - (off_t)keptBytes), keptBytes];
    const char *markerBytes = marker.UTF8String;

    int writeFD = open(fsPath, O_WRONLY | O_TRUNC, 0666);
    if (writeFD >= 0) {
        BOOL markerOK = NO;
        if (markerBytes) {
            size_t markerLength = strlen(markerBytes);
            size_t offset = 0;
            markerOK = YES;
            while (offset < markerLength) {
                ssize_t n = write(writeFD, markerBytes + offset, markerLength - offset);
                if (n <= 0) { markerOK = NO; break; }
                offset += (size_t)n;
            }
        }
        if (markerOK && keptBytes > 0) {
            size_t offset = keepStart;
            while (offset < total) {
                ssize_t n = write(writeFD, buffer + offset, total - offset);
                if (n <= 0) break;
                offset += (size_t)n;
            }
        }
        close(writeFD);
    }
    free(buffer);
}

// 返回是否真的写成功；失败原因（errno）由调用方按需记录，绝不再静默吞掉。
static BOOL FLEXingAppendLaunchTraceLine(NSString *path, NSString *line, int *outErrno) {
    if (outErrno) *outErrno = 0;
    if (path.length == 0) {
        if (outErrno) *outErrno = ENOENT;
        return NO;
    }
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath) {
        if (outErrno) *outErrno = EINVAL;
        return NO;
    }
    FLEXingTrimLaunchTraceIfNeeded(fsPath);
    int fd = open(fsPath, O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (fd < 0) {
        if (outErrno) *outErrno = errno;
        return NO;
    }
    const char *bytes = line.UTF8String;
    BOOL ok = YES;
    if (bytes) {
        size_t length = strlen(bytes);
        if (length) {
            ssize_t written = write(fd, bytes, length);
            if (written < 0) {
                ok = NO;
                if (outErrno) *outErrno = errno;
            }
        }
    }
    close(fd);
    return ok;
}

// 1.7.31（审查 F1-4）：记下第一个写成功的路径。%ctor 里十几次 trace 每次都对 4 个候选
// 逐一 open()（含共享 Preferences 与 /tmp），在**每个**被注入的 UIKit 进程里都这样；
// 现在只在首次探测时全试，之后只写容器里那一条。文件被外部清掉时自动回退到全试。
static NSString *gFLEXingLaunchTraceWorkingPath = nil;

static NSObject *FLEXingLaunchTraceStateLock(void) {
    static NSObject *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSObject new]; });
    return lock;
}

// 2.3.62：注入诊断 trace 恒开。
// 1.7.32（审查 F1-4）曾有总开关并写共享偏好 FLEXingDiagnosticsEnabled；2.3.0 重构
// 设置页时开关连 UI 一起删除，但注入侧仍在读这个键。曾把它关过的设备从此所有 App
// 都一条 trace 不写（真机实测：诊断开关=OFF、721 个候选容器 0 个 trace 文件），而
// 页面上已没有入口再打开。现在彻底忽略该历史键，永不因为偏好而停写。
BOOL FLEXingDiagnosticsEnabled(void) {
    return YES;
}

// ─── 3.10.52 / 3.10.53 启动期类枚举安全门 ───────────────────────────────────
// 只能做「原子标志 + 主队列 dispatch」：可能在 %ctor / dyld 初始化器里被调用，
// 不能阻塞、不能同步等待、不能做任何类枚举。
//
// 3.10.52 只在主队列 runloop 启动后再等 0.35s 就放行。实测大型 Swift App
// （途虎 7.85）在启动后 1s 左右仍有后台线程在实例化 Swift 类元数据
// （DownloadPackagePlugin 的 JSONDecoder.unbox 等），此时任何 objc_getClassList /
// objc_copyClassList 都会和 Swift 运行时抢类元数据锁，崩溃点漂移成随机地址
// （EXC_BAD_ACCESS at 0xeee1 / SIGBUS），因此 3.10.53 改为：
//   1. 等 App 启动完成（UIApplicationDidFinishLaunchingNotification）或首次激活
//      （UIApplicationDidBecomeActiveNotification）之后，再静默 1.5s；
//   2. 通知在注册前已经发过 / 非 UIKit 进程时，主队列 runloop 启动 4.0s 后兜底放行；
//   3. 放行只发生一次（原子 CAS），随后在放行线程（主队列）里同步 drain 排队的块，
//      并写一条 runtime.ready trace 方便诊断页确认「扫描到底什么时候才真正开始」。
//   4. 3.10.53 真机结论（农行 MbapMPaaS 3.10.52 崩溃栈）：崩溃在内核返回后是
//      「dispatch 队列 → FLEXingDFScanAllClasses → libobjc(+0x5df8) → SIGSEGV」，
//      同刻主线程正在 swift_conformsToProtocol。0.35s 放行并回后台队列扫仍会与主线程
//      Swift 类元数据实例化并发。因此：消费者拿到的块都在主队列执行，且任何
//      objc_getClassList / objc_copyClassList 都必须在主线程同步做，禁止再 dispatch
//      到后台队列（数据过滤 / 兜底隐藏已改）。
static int gFLEXingRuntimeClassScanReady = 0;

// 不用轻量泛型：dispatch_block_t 是块类型，不能作为泛型参数。
static NSMutableArray *FLEXingRuntimeReadyBlocks(void) {
    static NSMutableArray *blocks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ blocks = [NSMutableArray array]; });
    return blocks;
}

static void FLEXingRuntimeReadyFlush(const char *reason) {
    int expected = 0;
    if (!__atomic_compare_exchange_n(&gFLEXingRuntimeClassScanReady, &expected, 1, NO,
                                     __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
        return; // 另一个触发源已经放行并 drain 过
    }
    // 放行时写一条 trace：诊断页里 runtime.ready 之前不应出现任何类扫描副作用。
    FLEXingTraceLaunch(@"runtime.ready",
        [NSString stringWithFormat:@"reason=%s elapsed=%.2fs",
            reason ? reason : "unknown", FLEXingProcessElapsedSinceLaunch()]);
    NSArray *pending = nil;
    NSMutableArray *blocks = FLEXingRuntimeReadyBlocks();
    @synchronized (blocks) {
        pending = [blocks copy];
        [blocks removeAllObjects];
    }
    for (dispatch_block_t b in pending) b();
}

BOOL FLEXingRuntimeIsReadyForClassScan(void) {
    if (__atomic_load_n(&gFLEXingRuntimeClassScanReady, __ATOMIC_ACQUIRE)) return YES;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // %ctor 阶段主线程正跑 dyld 初始化器：投递到主队列的块只会在
        // UIApplicationMain 进入 runloop 后才执行，从而天然晚于所有初始化器。
        dispatch_async(dispatch_get_main_queue(), ^{
            __block BOOL scheduled = NO;
            __block id launchObserver = nil;
            __block id activeObserver = nil;
            // 延迟放行：同名通知可能先后到达，CAS 保证只放行一次。
            void (^armDelay)(const char *, NSTimeInterval) =
                ^(const char *reason, NSTimeInterval delay) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (scheduled) return;
                    scheduled = YES;
                    FLEXingRuntimeReadyFlush(reason);
                });
            };
            // 用字符串字面量而不是 UIKit 常量：本文件不 import UIKit（也会编进不带
            // UIKit 的宿主），直接引用符号会编译不过；这两个通知名就是符号名字符串。
            if (NSClassFromString(@"UIApplication") != nil) {
                NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
                launchObserver = [center addObserverForName:@"UIApplicationDidFinishLaunchingNotification"
                                                     object:nil
                                                      queue:NSOperationQueue.mainQueue
                                                 usingBlock:^(__unused NSNotification *note) {
                    armDelay("didFinishLaunching+1.5s", 1.5);
                }];
                activeObserver = [center addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                                                     object:nil
                                                      queue:NSOperationQueue.mainQueue
                                                 usingBlock:^(__unused NSNotification *note) {
                    armDelay("didBecomeActive+1.5s", 1.5);
                }];
            }
            // 兜底：通知在注册前已经发过（或非 UIKit 进程）时，runloop 启动 4.0s 后放行。
            armDelay("fallback+4.0s", 4.0);
            (void)launchObserver;
            (void)activeObserver;
        });
    });
    return NO;
}

void FLEXingRunWhenRuntimeReady(dispatch_block_t block) {
    if (!block) return;
    dispatch_block_t copied = [block copy];
    NSMutableArray *blocks = FLEXingRuntimeReadyBlocks();
    @synchronized (blocks) {
        if (__atomic_load_n(&gFLEXingRuntimeClassScanReady, __ATOMIC_ACQUIRE)) {
            dispatch_async(dispatch_get_main_queue(), copied);
            return;
        }
        [blocks addObject:copied];
    }
    (void)FLEXingRuntimeIsReadyForClassScan();
}

#pragma mark - 3.10.54 符号解析兜底（不依赖 dlsym 的 MSHookFunction 定位）

// 在单个镜像的 nlist_64 符号表里找导出符号。只处理非共享缓存镜像：
// 共享缓存镜像（MH_DYLIB_IN_CACHE）的符号表在缓存的独立 subcache 里，进程地址空间
// 内没有映射，按 load command 里的 symoff/stroff 去读会直接段错误。
static void *FLEXingSymbolInMachOImage(const struct mach_header_64 *header,
                                       intptr_t slide,
                                       const char *symbol) {
    if (!header || !symbol || header->magic != MH_MAGIC_64) return NULL;
    if (header->flags & MH_DYLIB_IN_CACHE) return NULL;
    const struct load_command *cmd = (const struct load_command *)((const uint8_t *)header + sizeof(struct mach_header_64));
    const struct symtab_command *symtab = NULL;
    const struct segment_command_64 *linkedit = NULL;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cmd->cmdsize < sizeof(struct load_command)) break;
        if (cmd->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)cmd;
        } else if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
        }
        cmd = (const struct load_command *)((const uint8_t *)cmd + cmd->cmdsize);
    }
    if (!symtab || !linkedit || symtab->nsyms == 0 || symtab->strsize == 0) return NULL;
    // 文件偏移 → 运行时地址：linkedit 运行时起点 = vmaddr + slide，减去 fileoff 即映射基址。
    uintptr_t linkeditBase = (uintptr_t)(linkedit->vmaddr + (uint64_t)slide) - (uintptr_t)linkedit->fileoff;
    if (linkeditBase == 0) return NULL;
    const struct nlist_64 *symbols = (const struct nlist_64 *)(linkeditBase + symtab->symoff);
    const char *strtab = (const char *)(linkeditBase + symtab->stroff);
    for (uint32_t i = 0; i < symtab->nsyms; i++) {
        const struct nlist_64 *entry = &symbols[i];
        uint32_t strx = entry->n_un.n_strx;
        if (strx == 0 || strx >= symtab->strsize) continue;
        if ((entry->n_type & N_TYPE) == N_UNDF) continue;
        if (entry->n_value == 0) continue;
        const char *name = strtab + strx;
        // Mach-O 符号表带前导下划线（_MSHookFunction），调用方给的是 dlsym 形态。
        if (strcmp(name, symbol) == 0) {
            return (void *)(entry->n_value + (uint64_t)slide);
        }
        if (name[0] == '_' && strcmp(name + 1, symbol) == 0) {
            return (void *)(entry->n_value + (uint64_t)slide);
        }
    }
    return NULL;
}

void *FLEXingFindSymbolInLoadedImages(const char *symbolName) {
    if (!symbolName || !symbolName[0]) return NULL;
    uint32_t count = _dyld_image_count();
    if (count == 0) return NULL;
    // 两轮：先扫描注入 / hook 相关镜像（体积小、命中率高），再扫描其余镜像。
    for (int pass = 0; pass < 2; pass++) {
        for (uint32_t i = 0; i < count; i++) {
            const char *imageName = _dyld_get_image_name(i);
            if (!imageName) continue;
            BOOL preferred = strcasestr(imageName, "substrate") || strcasestr(imageName, "substitute") ||
                             strcasestr(imageName, "ellekit") || strcasestr(imageName, "hooker") ||
                             strcasestr(imageName, "tweakinject") || strcasestr(imageName, "roothide") ||
                             strcasestr(imageName, "systemhook");
            if (pass == 0 && !preferred) continue;
            if (pass == 1 && preferred) continue; // 第一轮已经查过
            const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
            intptr_t slide = _dyld_get_image_vmaddr_slide(i);
            void *found = FLEXingSymbolInMachOImage(header, slide, symbolName);
            if (found) return found;
        }
    }
    return NULL;
}

void *FLEXingResolveMSHookFunction(void) {
    static void *cached = NULL;
    void *existing = __atomic_load_n(&cached, __ATOMIC_ACQUIRE);
    if (existing) return existing;

    void *symbol = dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!symbol) symbol = FLEXingFindSymbolInLoadedImages("MSHookFunction");
    if (!symbol) {
        // 注入库存在磁盘上但还没进本进程全局作用域（Tuhu 这类加固进程常见）：
        // 显式 dlopen 各主流越狱运行时的 libsubstrate 等价库。
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
#ifndef FLEXING_MANAGER_APP
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/libsubstrate.dylib")];
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/libsubstitute.dylib")];
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/libellekit.dylib")];
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/libhooker.dylib")];
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/libellekit/libsubstrate.dylib")];
        [paths addObject:FLEXING_ROOT_PATH_NS(@"/usr/lib/ellekit/libsubstrate.dylib")];
#endif
        [paths addObjectsFromArray:@[
            @"/var/jb/usr/lib/libsubstrate.dylib",
            @"/var/jb/usr/lib/libsubstitute.dylib",
            @"/var/jb/usr/lib/libellekit.dylib",
            @"/usr/lib/libsubstrate.dylib",
            @"/usr/lib/libsubstitute.dylib",
            @"/usr/lib/libellekit.dylib",
            @"/usr/lib/libhooker.dylib",
        ]];
        for (NSString *path in paths) {
            const char *fsPath = path.fileSystemRepresentation;
            if (!fsPath || !fsPath[0]) continue;
            void *handle = dlopen(fsPath, RTLD_NOW | RTLD_LOCAL);
            if (!handle) continue;
            void *resolved = dlsym(handle, "MSHookFunction");
            if (resolved) { symbol = resolved; break; }
        }
    }
    if (symbol) __atomic_store_n(&cached, symbol, __ATOMIC_RELEASE);
    return symbol;
}

void *FLEXingResolveSymbol(const char *symbolName) {
    if (!symbolName || !symbolName[0]) return NULL;
    void *symbol = dlsym(RTLD_DEFAULT, symbolName);
    if (symbol) return symbol;
    symbol = FLEXingFindSymbolInLoadedImages(symbolName);
    if (symbol) return symbol;
    // 共享缓存库的符号表不在进程内（MH_DYLIB_IN_CACHE），只能通过 dlopen 句柄 dlsym。
    // 3.10.56 途虎 / 农行 trace 暴露 `missing=dl_iterate_phdr`：它导出在 libdyld.dylib，
    // 只查 libSystem 句柄永远查不到，dl_iterate_phdr 过滤因此一直没装上（App 直调
    // dl_iterate_phdr 仍能看到 .jbroot 原始镜像路径）。逐个共享缓存库句柄兜底。
    static const char * const kSharedCacheLibs[] = {
        "/usr/lib/libSystem.B.dylib",
        "/usr/lib/libdyld.dylib",
        // 3.10.59：iOS 共享缓存里 libdyld 的安装名是 /usr/lib/system/libdyld.dylib；
        // 3.10.57 只试了 /usr/lib/libdyld.dylib，途虎 / 农行 / 工行 3.10.58 trace 里
        // dl_iterate_phdr 与 _dyld_get_all_image_infos 仍落在 missing= 里。
        "/usr/lib/system/libdyld.dylib",
        "/usr/lib/libobjc.A.dylib",
        "/usr/lib/system/libsystem_c.dylib",
        "/usr/lib/system/libsystem_kernel.dylib",
        "/usr/lib/system/libsystem_platform.dylib",
    };
    static void *handles[sizeof(kSharedCacheLibs) / sizeof(kSharedCacheLibs[0])];
    for (size_t i = 0; i < sizeof(kSharedCacheLibs) / sizeof(kSharedCacheLibs[0]); i++) {
        void *handle = __atomic_load_n(&handles[i], __ATOMIC_ACQUIRE);
        if (!handle) {
            handle = dlopen(kSharedCacheLibs[i], RTLD_LAZY | RTLD_LOCAL);
            if (handle) __atomic_store_n(&handles[i], handle, __ATOMIC_RELEASE);
        }
        if (!handle) continue;
        symbol = dlsym(handle, symbolName);
        if (symbol) return symbol;
    }
    return NULL;
}

void FLEXingTraceLaunch(NSString *event, NSString *detail) {
    // 诊断 trace 恒开（2.3.62）：不再检查历史开关，保证每次冷启动都有记录。
    NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
    NSString *cleanEvent = [[event ?: @"event" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *cleanDetail = [[detail ?: @"" componentsSeparatedByCharactersInSet:newlines] componentsJoinedByString:@" "];
    NSString *line = [NSString stringWithFormat:@"%@ | pid=%d | bundle=%@ | proc=%@ | %@ | %@\n",
                      [FLEXingLaunchTraceFormatter() stringFromDate:[NSDate date]],
                      getpid(),
                      NSBundle.mainBundle.bundleIdentifier ?: @"(none)",
                      NSProcessInfo.processInfo.processName ?: @"(none)",
                      cleanEvent, cleanDetail];

    // 已探明可写路径：只写这一条。
    NSString *cached = nil;
    @synchronized (FLEXingLaunchTraceStateLock()) {
        cached = gFLEXingLaunchTraceWorkingPath;
    }
    if (cached.length > 0) {
        int failure = 0;
        if (FLEXingAppendLaunchTraceLine(cached, line, &failure)) {
            return;
        }
        @synchronized (FLEXingLaunchTraceStateLock()) {
            if ([gFLEXingLaunchTraceWorkingPath isEqualToString:cached]) {
                gFLEXingLaunchTraceWorkingPath = nil;
            }
        }
    }

    // 首次（或路径失效后）：按候选顺序试，第一条写成功就停。
    // 1.9.17：以前这里会把同一条日志写进**每一个**可写路径，而管理 App 读取时
    // 又把所有路径的内容拼起来 —— 同一条事件在诊断页重复出现多遍，满屏噪音，
    // 真正有用的结论被埋掉。一行只落一个文件。
    BOOL anySucceeded = NO;
    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        int failure = 0;
        if (FLEXingAppendLaunchTraceLine(path, line, &failure)) {
            @synchronized (FLEXingLaunchTraceStateLock()) {
                if (gFLEXingLaunchTraceWorkingPath.length == 0) {
                    gFLEXingLaunchTraceWorkingPath = path;
                }
            }
            anySucceeded = YES;
            break;
        }
        NSLog(@"[FLEXing] launch trace write failed: %@ errno=%d (%s) event=%@",
              path, failure, strerror(failure), cleanEvent);
    }
    if (!anySucceeded) {
        NSLog(@"[FLEXing] launch trace could not be persisted anywhere. event=%@ detail=%@",
              cleanEvent, cleanDetail);
    }
}

NSString *FLEXingCurrentLaunchID(void) {
    static NSString *launchID = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        launchID = [NSString stringWithFormat:@"%d-%08x", getpid(), arc4random()];
    });
    return launchID;
}

void FLEXingTraceLaunchResult(NSString *status, NSInteger rules, NSInteger l1Ok,
                              NSInteger l1Fail, NSInteger l2l3, NSInteger adskip) {
    NSString *detail = [NSString stringWithFormat:
        @"launch=%@ status=%@ rules=%ld l1_ok=%ld l1_fail=%ld l2l3=%ld adskip=%ld",
        FLEXingCurrentLaunchID(),
        status.length ? status : @"unknown",
        (long)rules, (long)l1Ok, (long)l1Fail, (long)l2l3, (long)adskip];
    FLEXingTraceLaunch(@"launch.result", detail);
}

// ─── 注入进程崩溃堆栈记录（拿不到系统 .ips 时的诊断兜底）────────────────────
// 目标 App 闪退后系统崩溃日志在真机沙盒里很难取出；这里在进程内挂未捕获异常与
// 致命信号处理器，把异常名/原因/调用栈或信号名 + backtrace 追加到同一份 trace。
// 信号处理器内只做 write() 与弱链接 backtrace 等最小动作，写完恢复原处理器并重发。
extern int backtrace(void **buffer, int size) __attribute__((weak_import));

static volatile int gFLEXingCrashTraceFD = -1;
static volatile sig_atomic_t gFLEXingCrashHandling = 0;
static struct sigaction gFLEXingCrashPrevActions[NSIG];
static NSUncaughtExceptionHandler *gFLEXingCrashPrevExceptionHandler = NULL;
static BOOL gFLEXingCrashRecorderInstalled = NO;
static unsigned char gFLEXingCrashAltStack[64 * 1024];
// 诊断页按「时间 | pid | bundle | proc | event | detail」解析 trace 行，
// 崩溃行必须补齐 bundle/proc 字段，否则写进了文件也会被读侧过滤掉。
static char gFLEXingCrashBundle[256] = "(none)";
static char gFLEXingCrashProc[128] = "(none)";

static void FLEXingCrashWriteCString(const char *text) {
    int fd = gFLEXingCrashTraceFD;
    if (fd < 0 || !text) return;
    size_t length = strlen(text);
    while (length > 0) {
        ssize_t written = write(fd, text, length);
        if (written <= 0) break;
        text += written;
        length -= (size_t)written;
    }
}

static const char *FLEXingCrashSignalName(int sig) {
    switch (sig) {
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS: return "SIGBUS";
        case SIGABRT: return "SIGABRT";
        case SIGILL: return "SIGILL";
        case SIGFPE: return "SIGFPE";
        case SIGTRAP: return "SIGTRAP";
        case SIGSYS: return "SIGSYS";
        default: return "SIG?";
    }
}

// 用与普通 trace 相同的时间戳前缀，保证裁剪时按最近记录保留。
static void FLEXingCrashWriteTimestampedLine(const char *event, const char *detail) {
    char header[160];
    time_t now = time(NULL);
    struct tm parts;
    memset(&parts, 0, sizeof(parts));
    localtime_r(&now, &parts);
    snprintf(header, sizeof(header),
        "%02d-%02d %02d:%02d:%02d.000 | pid=%d | bundle=%s | proc=%s | %s | ",
        parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec,
        getpid(), gFLEXingCrashBundle, gFLEXingCrashProc, event ?: "crash");
    FLEXingCrashWriteCString(header);
    FLEXingCrashWriteCString(detail ?: "");
    FLEXingCrashWriteCString("\n");
}

// 单帧格式化：`#i dylib + 0xoffset (0xaddr)`，无符号信息时退回裸地址。崩溃处理器与
// ucontext 帧指针回溯共用（3.10.57）。
static void FLEXingCrashWriteStackFrame(const char *event, int index, uintptr_t address) {
    char frame[384];
    Dl_info info;
    if (address && dladdr((void *)address, &info) && info.dli_fname) {
        const char *base = strrchr(info.dli_fname, '/');
        base = base ? base + 1 : info.dli_fname;
        unsigned long offset = (unsigned long)(address - (uintptr_t)info.dli_fbase);
        snprintf(frame, sizeof(frame), "#%d %s + 0x%lx (0x%lx)",
            index, base, offset, (unsigned long)address);
    } else {
        snprintf(frame, sizeof(frame), "#%d 0x%lx", index, (unsigned long)address);
    }
    FLEXingCrashWriteTimestampedLine(event, frame);
}

static void FLEXingCrashSignalHandler(int sig, siginfo_t *info, void *context) {
    if (gFLEXingCrashHandling) {
        // 处理器内部再次崩溃：恢复默认并直接重发，避免死循环。
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    gFLEXingCrashHandling = 1;

    char detail[96];
    snprintf(detail, sizeof(detail), "%s | backtrace:", FLEXingCrashSignalName(sig));
    FLEXingCrashWriteTimestampedLine("crash.signal", detail);

    // 3.10.55：先把最近 48 条越狱屏蔽命中（含 C 钩子）落到崩溃 trace，再取 backtrace。
    // 加固 App 常在启动 0.5s 内被判定越狱直接闪退，4s 命中快照写不出来；这些
    // crash.probe 行是「崩溃前它到底查了什么路径/镜像/环境变量」的唯一现场。
    FLEXingJBProbeWriteRecentCrashLines(gFLEXingCrashTraceFD, gFLEXingCrashBundle, gFLEXingCrashProc);

#if defined(__arm64__)
    // 3.10.57：途虎的 SIGBUS 是跳到未映射的奇数地址（0xeee1），libunwind 在该帧找不到
    // 展开信息时 backtrace() 直接返回 0 帧。这里先把崩溃线程的寄存器现场写出来
    // （pc 是坏地址，lr 就是「谁跳到坏地址」的返回地址，fault 是 siginfo.si_addr）。
    int hasContext = 0;
    uint64_t faultPC = 0, faultLR = 0, faultFP = 0, faultSP = 0;
    if (context) {
        ucontext_t *uc = (ucontext_t *)context;
        if (uc->uc_mcontext) {
            faultPC = uc->uc_mcontext->__ss.__pc;
            faultLR = uc->uc_mcontext->__ss.__lr;
            faultFP = uc->uc_mcontext->__ss.__fp;
            faultSP = uc->uc_mcontext->__ss.__sp;
            hasContext = 1;
            char ctxLine[256];
            snprintf(ctxLine, sizeof(ctxLine), "pc=0x%llx lr=0x%llx fp=0x%llx sp=0x%llx fault=0x%lx code=%d",
                (unsigned long long)faultPC, (unsigned long long)faultLR,
                (unsigned long long)faultFP, (unsigned long long)faultSP,
                (unsigned long)(info ? (uintptr_t)info->si_addr : 0),
                (int)(info ? info->si_code : 0));
            FLEXingCrashWriteTimestampedLine("crash.signal.ctx", ctxLine);
        }
    }
#endif

    void *frames[128];
    int count = 0;
    if (backtrace) count = backtrace(frames, 128);
    // 每帧单独写成带 trace 前缀的行：backtrace_symbols_fd 的裸输出会被诊断页
    // 当作非 trace 行过滤掉，等于白记。
    for (int i = 0; i < count; i++) {
        FLEXingCrashWriteStackFrame("crash.signal.frame", i, (uintptr_t)frames[i]);
    }
#if defined(__arm64__)
    // backtrace() 在坏 PC 帧上拿不到帧（count < 2）时，退回基于 ucontext 寄存器的
    // 「pc + lr + 帧指针链」朴素回溯：只读栈内存 + write()，不依赖 libunwind；
    // fp 必须 8 字节对齐、落在当前栈范围内、逐帧递增，越界 / 不递增立即停。
    if (count < 2 && hasContext) {
        FLEXingCrashWriteStackFrame("crash.walk.frame", 0, (uintptr_t)faultPC);
        FLEXingCrashWriteStackFrame("crash.walk.frame", 1, (uintptr_t)faultLR);
        uintptr_t fp = (uintptr_t)faultFP;
        uintptr_t stackLow = (uintptr_t)faultSP & ~(uintptr_t)0xF;
        uintptr_t stackHigh = stackLow + 4 * 1024 * 1024;
        int index = 2;
        for (int depth = 0; depth < 32 && fp; depth++) {
            if ((fp & 0x7) != 0 || fp < stackLow || fp >= stackHigh) break;
            uintptr_t prev = *(volatile uintptr_t *)fp;
            uintptr_t savedLR = *(volatile uintptr_t *)(fp + 8);
            if (prev != 0 && prev <= fp) break;
            FLEXingCrashWriteStackFrame("crash.walk.frame", index++, savedLR);
            if (prev == 0) break;
            fp = prev;
        }
    }
#endif
    FLEXingCrashWriteTimestampedLine("crash.signal.end", "backtrace complete");

    struct sigaction previous = gFLEXingCrashPrevActions[sig];
    sigaction(sig, &previous, NULL);
    if (previous.sa_handler == SIG_IGN) {
        _exit(128 + sig);
    }
    raise(sig);
    gFLEXingCrashHandling = 0;
}

int FLEXingCrashHandlerIsActive(void) {
    return gFLEXingCrashHandling ? 1 : 0;
}

static void FLEXingCrashExceptionHandler(NSException *exception) {
    if (!gFLEXingCrashHandling) {
        gFLEXingCrashHandling = 1;
        @try {
            NSArray<NSString *> *symbols = exception.callStackSymbols;
            if (symbols.count == 0) symbols = NSThread.callStackSymbols;
            NSUInteger limit = MIN(symbols.count, (NSUInteger)24);
            NSString *stack = [[symbols subarrayWithRange:NSMakeRange(0, limit)] componentsJoinedByString:@" | "];
            NSString *detail = [NSString stringWithFormat:@"name=%@ reason=%@ stack=%@",
                exception.name ?: @"", exception.reason ?: @"", stack ?: @""];
            NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
            detail = [[detail componentsSeparatedByCharactersInSet:newlines]
                componentsJoinedByString:@" "];
            FLEXingCrashWriteTimestampedLine("crash.exception", detail.UTF8String);
        } @catch (__unused NSException *e) {}
    }
    NSUncaughtExceptionHandler *previous = gFLEXingCrashPrevExceptionHandler;
    if (previous && previous != FLEXingCrashExceptionHandler) {
        previous(exception);
    }
    gFLEXingCrashHandling = 0;
}

// 重新安装处理器，但保留更早的处理器用于链式转发。
// 宿主/第三方崩溃 SDK（贴吧的 BBACrashCatch、KSCrash 等）会在启动后覆盖
// SIGSEGV 与未捕获异常处理器；构造函数里装一次不够，FLEX 面板打开时和
// 进入类详情前必须再刷新一次，否则真崩时根本进不到我们的处理器。
static void FLEXingRefreshCrashHandlers(void) {
    NSUncaughtExceptionHandler *previousException = NSGetUncaughtExceptionHandler();
    if (previousException && previousException != FLEXingCrashExceptionHandler) {
        gFLEXingCrashPrevExceptionHandler = previousException;
    }
    NSSetUncaughtExceptionHandler(&FLEXingCrashExceptionHandler);

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = FLEXingCrashSignalHandler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    const int signals[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP, SIGSYS };
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        int sig = signals[i];
        struct sigaction previous;
        memset(&previous, 0, sizeof(previous));
        previous.sa_handler = SIG_DFL;
        sigaction(sig, NULL, &previous);
        BOOL alreadyOurs = (previous.sa_flags & SA_SIGINFO)
            ? (previous.sa_sigaction == FLEXingCrashSignalHandler)
            : ((void *)previous.sa_handler == (void *)FLEXingCrashSignalHandler);
        if (!alreadyOurs) {
            gFLEXingCrashPrevActions[sig] = previous;
        }
        sigaction(sig, &action, NULL);
    }
}

void FLEXingInstallCrashStackRecorder(void) {
    BOOL firstInstall = !gFLEXingCrashRecorderInstalled;
    if (firstInstall) {
        gFLEXingCrashRecorderInstalled = YES;

        // 选一条此刻可写的 trace 路径并长期持有 fd，信号处理器里不再做任何文件解析。
        // 优先复用普通 trace 已探明的工作路径，保证崩溃行和启动行落在同一个文件里。
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        @synchronized (FLEXingLaunchTraceStateLock()) {
            if (gFLEXingLaunchTraceWorkingPath.length > 0) {
                [candidates addObject:gFLEXingLaunchTraceWorkingPath];
            }
        }
        [candidates addObjectsFromArray:FLEXingLaunchTraceWritePaths()];
        for (NSString *path in candidates) {
            const char *fsPath = path.fileSystemRepresentation;
            if (!fsPath) continue;
            int fd = open(fsPath, O_WRONLY | O_CREAT | O_APPEND, 0666);
            if (fd >= 0) {
                gFLEXingCrashTraceFD = fd;
                break;
            }
        }

        // 崩溃时不能安全访问 ObjC 运行时，bundle/proc 在安装时一次性拷贝成 C 字符串。
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier ?: @"(none)";
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"(none)";
        snprintf(gFLEXingCrashBundle, sizeof(gFLEXingCrashBundle), "%s", bundle.UTF8String ?: "(none)");
        snprintf(gFLEXingCrashProc, sizeof(gFLEXingCrashProc), "%s", proc.UTF8String ?: "(none)");

        // 独立备用栈：即使崩溃是栈溢出也能执行信号处理器。
        stack_t altStack;
        memset(&altStack, 0, sizeof(altStack));
        altStack.ss_sp = gFLEXingCrashAltStack;
        altStack.ss_size = sizeof(gFLEXingCrashAltStack);
        altStack.ss_flags = 0;
        sigaltstack(&altStack, NULL);
    }

    FLEXingRefreshCrashHandlers();

    FLEXingTraceLaunch(@"crash.recorder",
        [NSString stringWithFormat:@"%@ trace_fd=%d backtrace=%@",
            firstInstall ? @"installed" : @"refreshed",
            gFLEXingCrashTraceFD, backtrace ? @"YES" : @"NO"]);
}

static NSArray<NSString *> *FLEXingLaunchTraceCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^add)(NSString *) = ^(NSString *path) {
        if (path.length && ![seen containsObject:path]) {
            [seen addObject:path];
            [paths addObject:path];
        }
    };
    add(FLEXingLaunchTracePath());
    add(FLEXingLaunchTraceContainerPath());
    add(FLEXingLaunchTraceSandboxTmpPath());
#ifdef FLEXING_MANAGER_APP
    NSString *relative = [@"/var/mobile/Library/Preferences"
                          stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        add([prefix stringByAppendingString:relative]);
    }
    // 注入进程写不了共享目录，trace 基本都落在各 App 自己的数据容器里
    // （Library/Preferences，极少数兜底到容器 tmp）。
    // 这里不再调用 LSApplicationWorkspace allInstalledApplications 逐个 proxy 取
    // dataContainerURL（每个 App 一次跨进程调用，诊断页打开会卡好几秒），
    // 改为一次枚举容器根目录，同时检查 Preferences 与 tmp。
    NSMutableArray<NSString *> *containerRoots = [NSMutableArray array];
    NSString *home = NSHomeDirectory();
    NSString *parent = [home stringByDeletingLastPathComponent];
    if (parent.length && [parent.lastPathComponent isEqualToString:@"Application"]) {
        [containerRoots addObject:parent];
    }
    [containerRoots addObject:@"/var/mobile/Containers/Data/Application"];
    [containerRoots addObject:@"/private/var/mobile/Containers/Data/Application"];
    // roothide 的 jbroot 下也可能存在容器根（不同版本前缀不一致），补一层前缀扫描。
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        NSString *root = [prefix stringByAppendingString:@"/var/mobile/Containers/Data/Application"];
        if (root.length && ![containerRoots containsObject:root]) [containerRoots addObject:root];
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableSet<NSString *> *seenRoots = [NSMutableSet set];
    for (NSString *root in containerRoots) {
        // /var 与 /private/var 是同一目录的符号链接，按 dev:ino 去重避免扫两遍。
        struct stat rootStat;
        if (stat(root.fileSystemRepresentation, &rootStat) != 0 || !S_ISDIR(rootStat.st_mode)) continue;
        NSString *rootKey = [NSString stringWithFormat:@"%llu:%llu",
                             (unsigned long long)rootStat.st_dev, (unsigned long long)rootStat.st_ino];
        if ([seenRoots containsObject:rootKey]) continue;
        [seenRoots addObject:rootKey];
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            NSString *container = [root stringByAppendingPathComponent:child];
            NSString *pref = [[container stringByAppendingPathComponent:@"Library/Preferences"]
                              stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
            if (FLEXingPathExists(pref)) add(pref);
            NSString *tmp = [[container stringByAppendingPathComponent:@"tmp"]
                             stringByAppendingPathComponent:FLEXingLaunchTraceFileName];
            if (FLEXingPathExists(tmp)) add(tmp);
        }
    }
#endif
    add(FLEXingLaunchTraceTmpPath());
    return paths;
}

NSString *FLEXingLaunchTraceContents(void) {
    NSMutableString *combined = [NSMutableString string];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text.length) continue;
        [combined appendFormat:@"--- %@ ---\n%@\n", path, text];
    }
    const NSUInteger limit = 240 * 1024;
    if (combined.length > limit) return [combined substringFromIndex:combined.length - limit];
    return combined;
}

NSArray<NSString *> *FLEXingLaunchTraceFileSnippets(void) {
    NSMutableArray<NSString *> *snippets = [NSMutableArray array];
    NSMutableSet<NSString *> *seenInodes = [NSMutableSet set];
    const NSUInteger maxBytesPerFile = 64 * 1024;
    // 页面只展示最近 7 天；修改时间早于 8 天的文件不可能含近期会话，直接跳过读取。
    long long staleCutoff = (long long)[[NSDate dateWithTimeIntervalSinceNow:-8 * 24 * 60 * 60]
                                        timeIntervalSince1970];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        const char *fsPath = path.fileSystemRepresentation;
        if (!fsPath) continue;
        struct stat st;
        if (stat(fsPath, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if ((long long)st.st_mtime < staleCutoff) continue;
        // 同一容器的 Preferences / tmp 可能经不同挂载前缀重复命中同一个 inode，读一次即可。
        NSString *inodeKey = [NSString stringWithFormat:@"%llu:%llu",
                              (unsigned long long)st.st_dev, (unsigned long long)st.st_ino];
        if ([seenInodes containsObject:inodeKey]) continue;
        [seenInodes addObject:inodeKey];

        unsigned long long fileSize = (unsigned long long)st.st_size;
        if (fileSize == 0) continue;
        NSData *data = nil;
        if (fileSize > maxBytesPerFile) {
            // 只读文件尾部：先按字节定位到尾部 64KB，再丢弃第一行半行，保证从整行开始。
            NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
            if (!handle) continue;
            @try {
                [handle seekToFileOffset:fileSize - maxBytesPerFile];
                data = [handle readDataToEndOfFile];
            } @catch (NSException *exception) {
                data = nil;
            }
            [handle closeFile];
            if (!data.length) continue;
            const char *bytes = data.bytes;
            NSUInteger i = 0;
            while (i < data.length && bytes[i] != '\n') i++;
            if (i < data.length) i++;   // 跳过换行本身
            if (i >= data.length) continue;
            data = [data subdataWithRange:NSMakeRange(i, data.length - i)];
        } else {
            data = [NSData dataWithContentsOfFile:path];
        }
        if (!data.length) continue;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (text.length == 0) continue;
        [snippets addObject:[NSString stringWithFormat:@"--- %@ ---\n%@", path, text]];
    }
    return snippets;
}

BOOL FLEXingClearLaunchTrace(void) {
    BOOL removed = NO;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        if (FLEXingPathExists(path) && [fileManager removeItemAtPath:path error:nil]) {
            removed = YES;
        }
    }
    return removed;
}

// 只探测可写性，不往真实 trace 文件里写垃圾行：
// 文件已存在 → 以 O_WRONLY|O_APPEND 试开（不写）；不存在 → 在同一个目录建临时
// probe 文件写一行再删除。旧实现直接往 trace 里追加 "launch trace write probe"，
// 诊断页「原始日志」里只剩探针、看不到真实启动事件，容易被误判成「写成功但没事件」。
static BOOL FLEXingTestLaunchTraceWritable(NSString *path, int *outErrno) {
    if (outErrno) *outErrno = 0;
    if (path.length == 0) {
        if (outErrno) *outErrno = ENOENT;
        return NO;
    }
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath) {
        if (outErrno) *outErrno = EINVAL;
        return NO;
    }
    if (access(fsPath, F_OK) == 0) {
        int fd = open(fsPath, O_WRONLY | O_APPEND);
        if (fd < 0) {
            if (outErrno) *outErrno = errno;
            return NO;
        }
        close(fd);
        return YES;
    }
    NSString *probePath = [path stringByAppendingString:@".writeprobe"];
    int failure = 0;
    BOOL ok = FLEXingAppendLaunchTraceLine(probePath, @"probe\n", &failure);
    if (ok) unlink(probePath.fileSystemRepresentation);
    if (!ok && outErrno) *outErrno = failure;
    return ok;
}

// 诊断页专用：逐条列出候选路径的「是否存在 / 能否写 / errno」。
// 有了它，即使注入侧一条 trace 都没写成功，诊断页也能直接显示失败原因
// （例如共享目录 EPERM、沙盒 tmp 不可达），而不是只显示一片空白让人误判成
// 「tweak 没被注入」。注意：这里测的是管理 App 自身进程的路径，仅用于判断
// 落盘能力；目标 App 的 trace 从各 App 容器里枚举读取。
NSString *FLEXingLaunchTraceWriteTestReport(void) {
    NSMutableString *report = [NSMutableString string];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    [report appendFormat:@"管理 App：%@ (pid=%d) · trace 记录=恒开\n",
     NSBundle.mainBundle.bundleIdentifier ?: @"(none)", getpid()];
    [report appendFormat:@"单文件上限：%lu 行 / %lldKB；超出后按行裁剪保留最近 %lu 行，并按时间只保留最近 %lu 天，裁剪时写 trace.trimmed 标记\n",
     (unsigned long)FLEXingLaunchTraceMaxLines, (long long)(FLEXingLaunchTraceMaxBytes / 1024),
     (unsigned long)FLEXingLaunchTraceKeepLines,
     (unsigned long)(FLEXingLaunchTraceRetentionSeconds / (24 * 60 * 60))];

    // 写入自检：这里只测管理 App 自己的落盘路径，不读文件内容（不存在的路径不再打印
    // 噪音式的「读错误=no such file」），用 stat 拿大小。
    [report appendString:@"\n【写入路径自检（仅管理 App 自身进程，不代表目标 App）】\n"];
    for (NSString *path in FLEXingLaunchTraceWritePaths()) {
        if (path.length == 0) {
            [report appendString:@"  · (路径解析为空)\n"];
            continue;
        }
        BOOL exists = FLEXingPathExists(path);
        NSDictionary *attributes = exists ? [fileManager attributesOfItemAtPath:path error:nil] : nil;
        unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
        int failure = 0;
        BOOL writable = FLEXingTestLaunchTraceWritable(path, &failure);
        NSString *state = nil;
        if (exists) {
            state = writable ? @"可写" : [NSString stringWithFormat:@"不可写 errno=%d (%s)", failure, strerror(failure)];
        } else {
            state = writable ? @"不存在（可新建）" : [NSString stringWithFormat:@"不存在且不可新建 errno=%d (%s)", failure, strerror(failure)];
        }
        [report appendFormat:@"  %@", path];
        if (exists) [report appendFormat:@" · %lluB", size];
        [report appendFormat:@"\n    → %@\n", state];
    }

#ifdef FLEXING_MANAGER_APP
    // 容器发现诊断：把「枚举不到容器」和「容器里没有 trace」区分开。
    NSArray<NSString *> *containerPrefPaths = FLEXingAppContainerPreferencePaths(FLEXingLaunchTraceFileName);
    NSUInteger existingContainerTraces = 0;
    for (NSString *prefPath in containerPrefPaths) {
        if (FLEXingPathExists(prefPath)) existingContainerTraces++;
    }
    [report appendFormat:@"\n【容器发现】候选容器 %lu 个 · 其中已有 trace 文件 %lu 个\n  NSHomeDirectory=%@\n",
     (unsigned long)containerPrefPaths.count, (unsigned long)existingContainerTraces, NSHomeDirectory()];

#endif

    // 读侧实际可读到的文件（只 stat，不读内容，页面上另有清单）。
    NSUInteger readableFiles = 0;
    unsigned long long readableBytes = 0;
    for (NSString *path in FLEXingLaunchTraceCandidatePaths()) {
        if (!FLEXingPathExists(path)) continue;
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
        readableFiles++;
        readableBytes += [attributes[NSFileSize] unsignedLongLongValue];
    }
    [report appendFormat:@"\n【读侧】可读到的 trace 文件 %lu 个 · 合计 %lluB\n",
     (unsigned long)readableFiles, readableBytes];
    return report;
}

/// 3.10.46：全面移除系统应用支持 —— 旧版本可能已把 com.apple.* 写进 Applications
/// （启用 / 规则 / 补丁开关），读取时统一剔除，所有消费者（首页、测试台、tweak）都看不到
/// 系统应用条目；管理端下次落盘时它们也会被永久清掉。
static NSDictionary *FLEXingSanitizedPreferences(NSDictionary *preferences) {
    if (![preferences isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *applications = preferences[FLEXingApplicationsKey];
    if (![applications isKindOfClass:NSDictionary.class] || applications.count == 0) return preferences;
    BOOL hasSystemApplication = NO;
    for (NSString *bundleIdentifier in applications) {
        if ([bundleIdentifier isKindOfClass:NSString.class] && [bundleIdentifier hasPrefix:@"com.apple."]) {
            hasSystemApplication = YES;
            break;
        }
    }
    if (!hasSystemApplication) return preferences;
    NSMutableDictionary *filtered = [applications mutableCopy];
    for (NSString *bundleIdentifier in applications.allKeys) {
        if ([bundleIdentifier isKindOfClass:NSString.class] && [bundleIdentifier hasPrefix:@"com.apple."]) {
            [filtered removeObjectForKey:bundleIdentifier];
        }
    }
    NSMutableDictionary *result = [preferences mutableCopy];
    result[FLEXingApplicationsKey] = [filtered copy];
    return [result copy];
}

NSDictionary *FLEXingLoadPreferences(void) {
    // 热路径缓存：JSON Hook（每次宿主解析 JSON）与准入判断都会走到这里。旧实现每次
    // dictionaryWithContentsOfFile 都同步做 roothide 路径解析 + 全量 XML/plist 解析，
    // 实测在网盘启动期让 PhotoQueue / hybridpackage 等多个后台线程同时卡在 plist 解析上。
    // 现在每次只做一次轻量 stat（纳秒级 mtime + size + inode 比对），文件没变直接复用
    // 不可变缓存；原子替换文件后 inode/mtime 立即变化，下一次读取即刷新，开关语义不变。
    static NSString *resolvedPath;
    static NSLock *cacheLock;
    static NSDictionary *cachedPrefs;
    static struct stat cachedStat;
    static BOOL hasCachedStat = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        resolvedPath = [FLEXingPreferencesPath() copy];
        cacheLock = [NSLock new];
    });
    NSString *path = resolvedPath ?: FLEXingPreferencesPath();

    [cacheLock lock];
    struct stat st;
    BOOL haveStat = NO;
    if (path.length > 0) {
        haveStat = (stat(path.fileSystemRepresentation, &st) == 0);
    }
    if (cachedPrefs && haveStat && hasCachedStat &&
        st.st_dev == cachedStat.st_dev && st.st_ino == cachedStat.st_ino &&
        st.st_size == cachedStat.st_size &&
        st.st_mtimespec.tv_sec == cachedStat.st_mtimespec.tv_sec &&
        st.st_mtimespec.tv_nsec == cachedStat.st_mtimespec.tv_nsec) {
        NSDictionary *cached = cachedPrefs;
        [cacheLock unlock];
        return cached;
    }
    // 文件不存在（被删除）时清掉缓存；权限 / 路径暂时不可达时保留上次有效缓存，避免瞬时误判成未授权。
    if (!haveStat) {
        int statErrno = errno;
        if (statErrno == ENOENT) {
            cachedPrefs = nil;
            hasCachedStat = NO;
        } else if (cachedPrefs) {
            NSDictionary *cached = cachedPrefs;
            [cacheLock unlock];
            return cached;
        }
    }

    NSDictionary *parsed = nil;
    if (haveStat) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length > 0) {
            id plist = [NSPropertyListSerialization propertyListWithData:data
                                                                 options:NSPropertyListImmutable
                                                                  format:NULL
                                                                   error:nil];
            if ([plist isKindOfClass:NSDictionary.class]) parsed = plist;
        }
    }
    if (parsed) {
        cachedPrefs = [FLEXingSanitizedPreferences(parsed) copy];
        cachedStat = st;
        hasCachedStat = YES;
    }
    NSDictionary *result = cachedPrefs ?: @{};
    [cacheLock unlock];
    return result;
}

NSRecursiveLock *FLEXingPreferencesTransactionLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

NSMutableDictionary *FLEXingLoadMutablePreferences(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSMutableDictionary *mutablePreferences = [preferences mutableCopy];
    if (!mutablePreferences) {
        mutablePreferences = [NSMutableDictionary dictionary];
    }

    NSDictionary *applications = mutablePreferences[FLEXingApplicationsKey];
    if (![applications isKindOfClass:NSDictionary.class]) {
        mutablePreferences[FLEXingApplicationsKey] = [NSMutableDictionary dictionary];
    } else if (![applications isKindOfClass:NSMutableDictionary.class]) {
        mutablePreferences[FLEXingApplicationsKey] = [applications mutableCopy];
    }

    if (!mutablePreferences[FLEX4BetaGlobalAutoShowKey]) {
        mutablePreferences[FLEX4BetaGlobalAutoShowKey] = @YES;
    }

    return mutablePreferences;
}

static NSDictionary *FLEXingApplicationsDictionary(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSDictionary *applications = preferences[FLEXingApplicationsKey];
    return [applications isKindOfClass:NSDictionary.class] ? applications : @{};
}

NSDictionary *FLEXingSettingsForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return @{};
    }

    NSDictionary *settings = FLEXingApplicationsDictionary()[bundleIdentifier];
    return [settings isKindOfClass:NSDictionary.class] ? settings : @{};
}

BOOL FLEXingIsBundleEnabled(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSNumber *enabled = settings[FLEXingEnabledKey];
    // Opt-in by default: an app runs FLEX only after it is explicitly selected in
    // the standalone app (Settings -> 应用管理). Treating "no entry" as enabled is
    // what made the tweak run inside every UIKit process.
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : NO;
}

NSArray<NSString *> *FLEXingEnabledBundleIdentifiers(void) {
    NSDictionary *applications = FLEXingApplicationsDictionary();
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (id key in applications) {
        if (![key isKindOfClass:NSString.class] || [(NSString *)key length] == 0) continue;
        id settings = applications[key];
        if (![settings isKindOfClass:NSDictionary.class]) continue;
        id enabled = settings[FLEXingEnabledKey];
        if ([enabled respondsToSelector:@selector(boolValue)] && [enabled boolValue]) {
            [result addObject:key];
        }
    }
    [result sortUsingSelector:@selector(compare:)];
    return [result copy];
}

BOOL FLEXingShouldAutoShowBundle(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSNumber *autoShow = settings[FLEXingAutoShowKey];
    if ([autoShow respondsToSelector:@selector(boolValue)]) {
        return autoShow.boolValue;
    }
    return FLEX4BetaGlobalAutoShowEnabled();
}

BOOL FLEX4BetaGlobalAutoShowEnabled(void) {
    NSDictionary *preferences = FLEXingLoadPreferences();
    NSNumber *enabled = preferences[FLEX4BetaGlobalAutoShowKey];
    return [enabled respondsToSelector:@selector(boolValue)] ? enabled.boolValue : YES;
}

NSString *FLEXingAdjustmentsForBundle(NSString *bundleIdentifier) {
    NSDictionary *settings = FLEXingSettingsForBundle(bundleIdentifier);
    NSString *adjustments = settings[FLEXingAdjustmentsKey];
    return [adjustments isKindOfClass:NSString.class] ? adjustments : @"";
}

BOOL FLEXingSaveSettingsForBundle(NSString *bundleIdentifier, BOOL enabled, BOOL autoShow, NSString *adjustments) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    BOOL saved = NO;
    @synchronized (FLEXingPreferencesTransactionLock()) {
        NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
        NSMutableDictionary *applications = [preferences[FLEXingApplicationsKey] mutableCopy];
        if (!applications) {
            applications = [NSMutableDictionary dictionary];
        }

        // 合并写入而不是整块替换：PatchesEnabled / ExplorerEnabled / HookEngine /
        // ExplorerLoadTrigger / AdSkipFallbackEnabled 等 FlexPatch 字段也存放在同一个
        // App 字典里，直接替换会把这些配置抹掉。
        id existingSettings = applications[bundleIdentifier];
        NSMutableDictionary *settings = [existingSettings isKindOfClass:NSDictionary.class]
            ? [existingSettings mutableCopy] : [NSMutableDictionary dictionary];
        settings[FLEXingEnabledKey] = @(enabled);
        settings[FLEXingAutoShowKey] = @(autoShow);
        settings[FLEXingAdjustmentsKey] = adjustments ?: @"";
        settings[FLEXingUpdatedKey] = @([[NSDate date] timeIntervalSince1970]);
        applications[bundleIdentifier] = settings;

        preferences[FLEXingApplicationsKey] = applications;

        NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

        saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    }
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }

    return saved;
}

// ─── “在目标 App 中选取元素”请求 ─────────────────────────────────────────────
// 独立 App 与目标 App 是两个进程，App 看不到对方的视图层级，只能把“去选取”的
// 意图写进共享偏好：目标 App 启动时 tweak 读到就自动打开 FLEX 选取器。

static NSString * const FLEXingElementPickRequestKey = @"ElementPickRequest";

BOOL FLEXingRequestElementPick(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSMutableDictionary *preferences = FLEXingLoadMutablePreferences();
    preferences[FLEXingElementPickRequestKey] = @{
        @"bundleID": bundleIdentifier,
        @"createdAt": @([[NSDate date] timeIntervalSince1970]),
    };

    NSString *directory = [FLEXingPreferencesPath() stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL saved = [preferences writeToFile:FLEXingPreferencesPath() atomically:YES];
    if (saved) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)FLEXingPreferencesChangedNotification, NULL, NULL, true);
    }
    return saved;
}

BOOL FLEXingConsumeElementPickRequestForBundle(NSString *bundleIdentifier) {
    if (bundleIdentifier.length == 0) {
        return NO;
    }

    NSDictionary *preferences = FLEXingLoadPreferences();
    NSDictionary *request = preferences[FLEXingElementPickRequestKey];
    if (![request isKindOfClass:NSDictionary.class]) {
        return NO;
    }

    NSString *target = request[@"bundleID"];
    NSNumber *createdAt = request[@"createdAt"];
    if (![target isKindOfClass:NSString.class] || ![target isEqualToString:bundleIdentifier]) {
        return NO;
    }

    double age = [[NSDate date] timeIntervalSince1970] - createdAt.doubleValue;
    if (age < 0 || age > 300.0) {
        return NO;
    }

#ifdef FLEXING_MANAGER_APP
    // 一次性请求；注入进程可能没有写权限，失败也不影响本次选取。
    NSMutableDictionary *mutable = FLEXingLoadMutablePreferences();
    [mutable removeObjectForKey:FLEXingElementPickRequestKey];
    [mutable writeToFile:FLEXingPreferencesPath() atomically:YES];
    return YES;
#else
    // 1.7.31：注入侧绝不回写共享 plist（沙盒里必失败；SpringBoard 这类非沙盒进程里
    // 会与 Manager 并发写同一文件丢更新，还会把刚保存的其它键整块覆盖回去）。
    // 「一次性」改由本进程容器里的已消费标记保证：同一请求（bundleID + createdAt）
    // 只会被消费一次；Manager 下发新请求时 createdAt 变化，自然重新命中。
    // 过期请求留在共享文件里无害（300 秒窗口 + 标记双重过滤，Manager 下次写入即覆盖）。
    static NSString * const consumedFileName = @"com.github.devnoname120.flexing.elementpick.consumed.plist";
    NSString *home = NSHomeDirectory();
    if (home.length == 0) return YES;
    NSString *path = [[[home stringByAppendingPathComponent:@"Library"]
                       stringByAppendingPathComponent:@"Preferences"]
                      stringByAppendingPathComponent:consumedFileName];
    NSDictionary *consumed = [NSDictionary dictionaryWithContentsOfFile:path];
    if ([consumed isKindOfClass:NSDictionary.class] &&
        [consumed[@"bundleID"] isEqual:target] &&
        [consumed[@"createdAt"] isEqual:createdAt]) {
        return NO;
    }
    [@{@"bundleID": target, @"createdAt": createdAt} writeToFile:path atomically:YES];
    return YES;
#endif
}

#ifdef FLEXING_MANAGER_APP
#import <dlfcn.h>

// FLEXingManager 专用：运行时解析 jbroot，使本 App 与注入侧读写同一份规则文件，
// 同时避免在编译期硬链 libroothide.dylib 导致 dyld 启动阶段找不到库而闪退。
static void *g_libroothideHandle = NULL;
static const char *(*g_jbroot)(const char *) = NULL;
static NSString *g_fallbackJBRoot = nil;
static dispatch_once_t g_resolverOnce;

static void FLEXingInitRootPathResolver(void) {
    // App 装在 <jbroot>/Applications/FLEXingManager.app，mainBundle 路径上溯两级即 jbroot。
    // 分享扩展（PlugIns/FLEXingShare.appex）位于 App 内一层，先剥掉 PlugIns 再上溯，
    // 否则算出来的 jbroot 会落在 PlugIns 里，收件箱/共享偏好就会写到错误位置。
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    NSRange pluginsRange = [bundlePath rangeOfString:@"/PlugIns/"];
    if (pluginsRange.location != NSNotFound) {
        bundlePath = [bundlePath substringToIndex:pluginsRange.location];
    }
    NSString *jbRoot = [[bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    g_fallbackJBRoot = [jbRoot copy];

    // 优先加载系统 libroothide 并调用其 jbroot()，与注入侧走完全相同的解析逻辑。
    NSString *dylibPath = [jbRoot stringByAppendingPathComponent:@"usr/lib/libroothide.dylib"];
    void *handle = dlopen(dylibPath.fileSystemRepresentation, RTLD_NOW);
    if (handle) {
        g_jbroot = (const char *(*)(const char *))dlsym(handle, "jbroot");
        if (g_jbroot) {
            g_libroothideHandle = handle; // 保持打开，进程退出时回收
        } else {
            dlclose(handle);
        }
    }
}

NSString *FLEXingResolveRootPath(NSString *path) {
    if (path.length == 0) return path;
    dispatch_once(&g_resolverOnce, ^{ FLEXingInitRootPathResolver(); });

    if (g_jbroot) {
        const char *resolved = g_jbroot(path.UTF8String);
        if (resolved) {
            NSString *result = [NSString stringWithUTF8String:resolved];
            if (result.length) return result;
            // jbroot() 返回内部缓存指针，不可 free
        }
    }

    // 回退：dlopen 失败（如沙盒或依赖缺失）时用 bundle 推算的 jbroot 直接拼接。
    // 标准 .deb 安装布局（<jbroot>/Applications/FLEXingManager.app）下与 jbroot() 结果一致。
    if (g_fallbackJBRoot.length == 0) return path;
    if ([path hasPrefix:@"/"]) return [g_fallbackJBRoot stringByAppendingString:path];
    return [g_fallbackJBRoot stringByAppendingPathComponent:path];
}

NSString *FLEXingBundleJBRootPath(void) {
    dispatch_once(&g_resolverOnce, ^{ FLEXingInitRootPathResolver(); });
    return g_fallbackJBRoot ?: @"";
}

NSArray<NSString *> *FLEXingRootPrefixCandidates(void) {
    // jbroot 候选路径在进程生命周期内不会变化；每次调用都枚举
    // /var/containers/Bundle/Application 会反复扫目录，启动阶段会被调用几十次，
    // 这里按进程缓存一次，后续只做 O(1) 返回。
    static NSArray<NSString *> *cachedPrefixes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *prefixes = [NSMutableArray array];
    void (^addPrefix)(NSString *) = ^(NSString *path) {
        if (path.length == 0) return;
        NSString *normalized = [path hasSuffix:@"/"] ? [path substringToIndex:path.length - 1] : path;
        if (normalized.length == 0) return;
        if (![prefixes containsObject:normalized]) [prefixes addObject:normalized];
    };

    // 安装位置推算的 jbroot 只在真正位于某个 jbroot 内时才有效（/ 会被下面的
    // 真实路径候选覆盖，这里直接忽略）。
    NSString *bundleRoot = FLEXingBundleJBRootPath();
    if (![bundleRoot isEqualToString:@"/"]) addPrefix(bundleRoot);

    // roothide 的 jbroot 是 /var/containers/Bundle/Application 下的隐藏目录。
    // App 可能以 deb 或 TrollStore 方式安装，安装位置上溯不一定等于 jbroot，
    // 直接按目录名发现最可靠；只认包含 usr/lib 的条目，避免误判普通容器。
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *containerRoots = @[@"/var/containers/Bundle/Application",
                                           @"/private/var/containers/Bundle/Application"];
    for (NSString *root in containerRoots) {
        NSArray<NSString *> *children = [fileManager contentsOfDirectoryAtPath:root error:nil];
        for (NSString *child in children) {
            if (![child hasPrefix:@".jbroot"]) continue;
            NSString *candidate = [root stringByAppendingPathComponent:child];
            if (FLEXingPathExists([candidate stringByAppendingPathComponent:@"usr/lib"])) {
                addPrefix(candidate);
            }
        }
    }

        // rootless 布局。
        if (FLEXingPathExists(@"/var/jb/usr/lib")) addPrefix(@"/var/jb");
        cachedPrefixes = [prefixes copy];
    });
    return cachedPrefixes;
}
#endif
