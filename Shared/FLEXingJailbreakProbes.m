//
//  FLEXingJailbreakProbes.m
//  FlexPatch — 越狱检测探针目录与命中遥测
//
//  全部数据为编译期静态表：ObjC 侧读取返回静态 NSArray；
//  C 热路径（getenv / dyld 镜像词）使用文件内静态 C 表，不创建任何 ObjC 对象。
//

#import "FLEXingJailbreakProbes.h"
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <stdio.h>
#import <time.h>
#import <unistd.h>

#pragma mark - 声明式探针目录

NSArray<NSString *> *FLEXingJBProbePresetPaths(void) {
    static NSArray<NSString *> *paths;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        paths = @[
            // ── 越狱根 / 包管理器目录 ──────────────────────────────────────
            @"/var/jb",                    // rootless / roothide 根（子串覆盖其下全部子路径）
            @".jbroot",
            @"/var/binpack",
            @"/var/stash",
            @"/private/var/stash",
            @"/User/Applications",         // 越狱应用安装目录
            @"/Applications/Cydia.app",
            @"/Applications/Sileo.app",
            @"/Applications/Zebra.app",
            @"/Applications/Filza.app",
            @"/Applications/Installer.app",
            @"/Applications/Icy.app",
            @"/Applications/blackra1n.app",
            @"/Applications/Dopamine.app",
            @"/Applications/Serotonin.app",
            @"/Applications/SBSettings.app",
            @"/Applications/IntelliScreen.app",
            @"/Applications/WinterBoard.app",
            @"/Applications/FakeCarrier.app",
            @"/Applications/MxTube.app",
            @"/Applications/RockApp.app",
            @"/Applications/Iny.app",
            @"/Applications/greenpois0n.app",
            @"/Applications/limera1n.app",
            @"/Applications/redsn0w.app",
            @"/Applications/Seas0nPass.app",
            @"/Applications/ultrasn0w.app",
            @"/Applications/Cycorder.app",
            @"/Applications/iFile.app",
            @"/Applications/Activator.app",
            @"/Applications/Installous.app",
            @"/Applications/Absinthe.app",
            // ── 越狱工具 / ssh / apt / dpkg 痕迹 ─────────────────────────
            @"/usr/sbin/sshd",
            @"/usr/bin/ssh",
            @"/usr/bin/scp",
            @"/usr/bin/gdb",
            @"/usr/bin/wget",
            @"/usr/bin/cynject",
            @"/sbin/dump",
            @"/usr/libexec/ssh-keysign",
            @"/usr/libexec/sftp-server",
            @"/bin/bash",
            @"/bin/sh",
            @"/etc/apt",
            @"/etc/ssh",
            @"/etc/dpkg",
            @"/etc/fstab",
            @"/etc/profile",
            @"/usr/bin/apt",
            @"/usr/bin/dpkg",
            @"/usr/lib/apt",
            @"/usr/lib/pam",
            @"/usr/lib/ssl",
            @"/usr/lib/python2.5",
            @"/usr/local",
            @"/usr/include",
            @"/var/lib/dpkg",
            @"/private/var/lib/dpkg",
            @"/var/log/dpkg.log",
            @"/var/lib/apt",
            @"/var/apt",
            @"/var/lib/cydia",
            @"/var/cache/apt",
            @"/var/log/apt",
            @"/var/log/syslog",
            @"/var/run/syslog",
            @"/var/tmp/cydia.log",
            @"/var/tmp/pgloader",
            @"/var/tmp/fastc",
            @"/etc/launchd.conf",
            @"/etc/rc.d",
            @"/etc/master.passwd",
            @"/etc/clutch.conf",
            @"/var/cache/clutch.plist",
            @"/Library/LaunchDaemons/com.openssh.sshd.plist",
            @"/var/mobile/Library/SBSettings",
            @"/var/mobile/Library/Preferences/com.saurik.Cydia.plist",
            @"/System/Library/LaunchDaemons/com.ikey.bbot.plist",
            // 旧越狱产物 / 引导痕迹（evasi0n / pangu / taig / xcon 等）
            @"/evasi0n7",
            @"/evasi0n7-installed",
            @"/panguaxe",
            @"/panguaxe.installed",
            @"/pguntether",
            @"/taig",
            @"/taurine",
            @"/xuanyuansword",
            @"/private/var/evasi0n",
            @"/var/mobile/Media/.evasi0n7_installed",
            @"/var/mobile/Media/pangu",
            @"/var/lib/xcon",
            @"/var/lib/mobile",
            @"/usr/lib/libactivator.dylib",
            @"/usr/lib/libpatcyh.dylib",
            @"/usr/lib/libpangu_xpcd.dylib",
            // 沙盒写入测试经典路径（在这些路径写文件成功即判越狱）
            @"/jailbreak.txt",
            @"/var/jailbreak.txt",
            @"/var/mobile/jailbreak.txt",
            @"/private/masbog.txt",
            @"/private/vstb_writable_check",
            @"/private/var/TestPB16.file",
            @"/etc/TestPB16.file",
            @"/private/var/mobile/home/duh",
            @"/private/var/mobile/home/syslog",
            @"/private/var/mobile/home/sshd",
            // ── 注入 / hook 框架痕迹 ──────────────────────────────────────
            @"TweakInject",
            @"MobileSubstrate",
            @"Substrate.framework",
            @"SubstrateLoader",
            @"CydiaSubstrate",
            @"libhooker",
            @"libsubstitute",
            @"libsubstrate",
            @"ellekit",
            @"rocketbootstrap",
            @"launchdhooks",
            @"libjailbreak",
            @"jailbreakd",
            @"libpreferenceloader",
            @"libapplist",
            @"bfdecrypt",
            @"pspawn",
            @"sbinject",
            @"appsdump",
            @"checkproxybypass",
            // ── rootless / 越狱工具痕迹（专有词，不区分大小写子串匹配）──
            @"jbroot",
            @"procursus",
            @"roothide",
            @"basebin",
            @"checkra1n",
            @"palera1n",
            @"unc0ver",
            @"taurine",
            @"odyssey",
            @"xinaa15",
            @"trollstore",
            @"trollhelper",
            // ── 包管理器 / 逆向工具 ───────────────────────────────────────
            // 注意：cydia / sileo / zebra / filza 这类同时也是普通英文词根的裸词不进
            // 路径子串表（否则宿主自己沙盒里叫 zebra.png 的资源也会被藏掉）；它们只在
            // 目录项过滤（FLEXingJBSDirEntryNameHidden）与镜像词表里按专有词使用，
            // 路径探测已由上面的 /Applications/*.app、/var/lib/cydia 等具体路径覆盖。
            @"substrate",
            @"substitute",
            @"frida",
            @"cycript",
        ];
    });
    return paths;
}

NSArray<NSString *> *FLEXingJBProbePresetSchemes(void) {
    static NSArray<NSString *> *schemes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        schemes = @[
            @"cydia://", @"sileo://", @"zbra://", @"zebra://", @"filza://", @"installer://",
            @"undecimus://", @"unc0ver://", @"checkra1n://", @"taurine://", @"dopamine://",
            @"odyssey://", @"jailbreak://", @"activator://", @"newterm://", @"mobileterminal://",
            @"procursus://", @"palera1n://", @"frida://", @"cycript://", @"trollstore://",
            @"ifile://", @"icy://", @"installous://",
        ];
    });
    return schemes;
}

NSArray<NSString *> *FLEXingJBProbePresetImageTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[
            @"/var/jb", @".jbroot", @"jbroot", @"tweakinject", @"mobilesubstrate", @"substrate",
            @"substitute", @"libhooker", @"ellekit", @"cydia", @"sileo", @"zebra", @"filza",
            @"dopamine", @"serotonin", @"unc0ver", @"checkra1n", @"palera1n", @"taurine",
            @"odyssey", @"procursus", @"trollstore", @"rocketbootstrap", @"bfdecrypt",
            @"sbinject", @"pspawn", @"cycript", @"frida", @"libjailbreak", @"jailbreakd",
            @"launchdhooks", @"flexing", @"libflex", @"libreflex", @"dynamiclibraries",
            @"roothide", @"basebin", @"xinaa15", @"preferenceloader", @"applist",
            @"libkrw", @"libkernrw",
        ];
    });
    return tokens;
}

NSArray<NSString *> *FLEXingJBProbePresetAlertKeywords(void) {
    static NSArray<NSString *> *keywords;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keywords = @[
            @"越狱", @"jailbreak", @"jailbroken", @"设备风险", @"风险设备",
            @"非正版", @"破解版", @"修改版", @"盗版", @"已被修改", @"不安全环境", @"环境异常",
            @"运行环境异常", @"环境风险", @"风险环境", @"安全检测", @"设备异常", @"设备已被",
            @"非官方", @"篡改", @"代理检测", @"vpn", @"抓包", @"模拟器", @"frida", @"cydia",
            @"注入", @"trollstore", @"root", @"hook", @"调试模式", @"调试器", @"多开", @"分身",
            // 3.10.61：工行风控弹窗原文「您的设备环境存在隐私信息泄露和非法信息攻击等风险，
            // 为了保护您的账户及资金安全，请您在其他安全设备上使用。」不含上面任何关键词，
            // 3.10.60 真机验收时只写了 jbshield.alert.seen 没吞掉，随后静默退出。
            // 只补这条文案里的特征短语，不用「安全提示」「账户及资金安全」这类银行日常
            // 也会用的宽泛词，避免把正常业务弹窗一起吞掉。
            @"设备环境存在", @"隐私信息泄露", @"非法信息攻击", @"其他安全设备上使用",
        ];
    });
    return keywords;
}

NSArray<NSString *> *FLEXingJBProbePresetEnvPrefixes(void) {
    return @[@"DYLD_", @"JB_"];
}

NSArray<NSString *> *FLEXingJBProbePresetEnvNames(void) {
    return @[@"JBROOT", @"_MSSafeMode", @"_SafeMode", @"ROOTHIDE", @"ROOTLESS", @"SHELL"];
}

// getenv / NSProcessInfo.environment 共用的纯 C 判定：表与上面的 ObjC 数组保持一致。
static const char * const kFLEXingJBProbeEnvPrefixes[] = {"DYLD_", "JB_"};
static const char * const kFLEXingJBProbeEnvNames[] = {
    "JBROOT", "_MSSafeMode", "_SafeMode", "ROOTHIDE", "ROOTLESS", "SHELL",
};

BOOL FLEXingJBProbeEnvShouldHide(const char *name) {
    if (!name || !name[0]) return NO;
    for (size_t i = 0; i < sizeof(kFLEXingJBProbeEnvPrefixes) / sizeof(kFLEXingJBProbeEnvPrefixes[0]); i++) {
        const char *prefix = kFLEXingJBProbeEnvPrefixes[i];
        if (strncasecmp(name, prefix, strlen(prefix)) == 0) return YES;
    }
    for (size_t i = 0; i < sizeof(kFLEXingJBProbeEnvNames) / sizeof(kFLEXingJBProbeEnvNames[0]); i++) {
        if (strcasecmp(name, kFLEXingJBProbeEnvNames[i]) == 0) return YES;
    }
    return NO;
}

#pragma mark - 命中遥测

#define FLEXING_JB_PROBE_SAMPLE_MAX 160

typedef struct {
    volatile int32_t count;        // 命中次数（原子累加）
    volatile int32_t sampleState;  // 0 = 空，1 = 正在写入样本，2 = 样本已写好
    char sample[FLEXING_JB_PROBE_SAMPLE_MAX];
} FLEXingJBProbeSlot;

static FLEXingJBProbeSlot gJBProbeSlots[FLEXingJBProbeKindCount];

// ── 最近命中环形缓冲（3.10.55）：按发生顺序保留最后 48 条样本（C 钩子 + ObjC 钩子），
//    崩溃信号处理器把整圈 dump 成 crash.probe trace 行。加固 App 常在启动 0.5s 内
//    直接闪退，4s 的 jbshield.hits 快照根本写不出来，只有这圈能说明「崩溃前它查了什么」。
#define FLEXING_JB_RECENT_CAP 48
#define FLEXING_JB_RECENT_SAMPLE 120

typedef struct {
    volatile int32_t state;  // 0 = 空，1 = 正在写，2 = 可读
    volatile int32_t kind;
    char sample[FLEXING_JB_RECENT_SAMPLE];
} FLEXingJBRecentSlot;

static FLEXingJBRecentSlot gJBRecentSlots[FLEXING_JB_RECENT_CAP];
static volatile uint32_t gJBRecentSeq = 0;

static const char *FLEXingJBProbeKindLabelC(int kind) {
    switch (kind) {
        case FLEXingJBProbeKindPath:    return "path";
        case FLEXingJBProbeKindScheme:  return "scheme";
        case FLEXingJBProbeKindEnv:     return "env";
        case FLEXingJBProbeKindImage:   return "image";
        case FLEXingJBProbeKindProxy:   return "proxy";
        case FLEXingJBProbeKindAlert:   return "alert";
        case FLEXingJBProbeKindRuntime: return "runtime";
        default: return "?";
    }
}

static void FLEXingJBRecordRecent(int32_t kind, const char *sample) {
    uint32_t index = __atomic_fetch_add(&gJBRecentSeq, 1, __ATOMIC_RELAXED) % FLEXING_JB_RECENT_CAP;
    FLEXingJBRecentSlot *recent = &gJBRecentSlots[index];
    __atomic_store_n(&recent->state, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&recent->kind, kind, __ATOMIC_RELAXED);
    size_t length = strnlen(sample, FLEXING_JB_RECENT_SAMPLE - 1);
    memcpy(recent->sample, sample, length);
    recent->sample[length] = '\0';
    __atomic_store_n(&recent->state, 2, __ATOMIC_RELEASE);
}

void FLEXingJBProbeRecordHit(FLEXingJBProbeKind kind, const char *sample) {
    if ((NSInteger)kind < 0 || kind >= FLEXingJBProbeKindCount) return;
    FLEXingJBProbeSlot *slot = &gJBProbeSlots[kind];
    __atomic_fetch_add(&slot->count, 1, __ATOMIC_RELAXED);
    if (!sample || !sample[0]) return;
    FLEXingJBRecordRecent((int32_t)kind, sample);
    if (__atomic_load_n(&slot->sampleState, __ATOMIC_ACQUIRE) != 0) return;
    int32_t expected = 0;
    if (!__atomic_compare_exchange_n(&slot->sampleState, &expected, 1, NO,
                                     __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return;
    size_t length = strnlen(sample, FLEXING_JB_PROBE_SAMPLE_MAX - 1);
    memcpy(slot->sample, sample, length);
    slot->sample[length] = '\0';
    __atomic_store_n(&slot->sampleState, 2, __ATOMIC_RELEASE);
}

void FLEXingJBProbeResetHits(void) {
    for (NSInteger i = 0; i < (NSInteger)FLEXingJBProbeKindCount; i++) {
        __atomic_store_n(&gJBProbeSlots[i].count, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&gJBProbeSlots[i].sampleState, 0, __ATOMIC_RELEASE);
        gJBProbeSlots[i].sample[0] = '\0';
    }
    __atomic_store_n(&gJBRecentSeq, 0, __ATOMIC_RELEASE);
    for (int i = 0; i < FLEXING_JB_RECENT_CAP; i++) {
        __atomic_store_n(&gJBRecentSlots[i].state, 0, __ATOMIC_RELEASE);
    }
}

static void FLEXingJBWriteAll(int fd, const char *text, size_t length) {
    while (length > 0) {
        ssize_t written = write(fd, text, length);
        if (written <= 0) break;
        text += written;
        length -= (size_t)written;
    }
}

void FLEXingJBProbeWriteRecentCrashLines(int fd, const char *bundle, const char *proc) {
    if (fd < 0) return;
    const char *bundleText = bundle && bundle[0] ? bundle : "(none)";
    const char *procText = proc && proc[0] ? proc : "(none)";
    uint32_t seq = __atomic_load_n(&gJBRecentSeq, __ATOMIC_ACQUIRE);
    uint32_t start = seq > FLEXING_JB_RECENT_CAP ? seq - FLEXING_JB_RECENT_CAP : 0;

    time_t now = time(NULL);
    struct tm parts;
    memset(&parts, 0, sizeof(parts));
    localtime_r(&now, &parts);

    char line[320];
    int length = snprintf(line, sizeof(line),
        "%02d-%02d %02d:%02d:%02d.000 | pid=%d | bundle=%s | proc=%s | crash.probe.total | recent=%u total=%u\n",
        parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec,
        getpid(), bundleText, procText, (unsigned)(seq < FLEXING_JB_RECENT_CAP ? seq : FLEXING_JB_RECENT_CAP),
        (unsigned)seq);
    if (length > 0) FLEXingJBWriteAll(fd, line, (size_t)length);

    char last[FLEXING_JB_RECENT_SAMPLE] = "";
    for (uint32_t i = start; i < seq; i++) {
        FLEXingJBRecentSlot *recent = &gJBRecentSlots[i % FLEXING_JB_RECENT_CAP];
        if (__atomic_load_n(&recent->state, __ATOMIC_ACQUIRE) != 2) continue;
        char sample[FLEXING_JB_RECENT_SAMPLE];
        memcpy(sample, recent->sample, sizeof(sample));
        sample[sizeof(sample) - 1] = '\0';
        if (sample[0] == '\0' || strcmp(sample, last) == 0) continue;
        memcpy(last, sample, sizeof(last));
        int kind = __atomic_load_n(&recent->kind, __ATOMIC_RELAXED);
        length = snprintf(line, sizeof(line),
            "%02d-%02d %02d:%02d:%02d.000 | pid=%d | bundle=%s | proc=%s | crash.probe | %s:%s\n",
            parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec,
            getpid(), bundleText, procText, FLEXingJBProbeKindLabelC(kind), sample);
        if (length > 0) FLEXingJBWriteAll(fd, line, (size_t)length);
    }
}

static NSString *FLEXingJBProbeNameForKind(FLEXingJBProbeKind kind) {
    switch (kind) {
        case FLEXingJBProbeKindPath:    return @"path";
        case FLEXingJBProbeKindScheme:  return @"scheme";
        case FLEXingJBProbeKindEnv:     return @"env";
        case FLEXingJBProbeKindImage:   return @"image";
        case FLEXingJBProbeKindProxy:   return @"proxy";
        case FLEXingJBProbeKindAlert:   return @"alert";
        case FLEXingJBProbeKindRuntime: return @"runtime";
        default: return @"";
    }
}

NSDictionary<NSString *, NSDictionary *> *FLEXingJBProbeHitSnapshot(void) {
    NSMutableDictionary<NSString *, NSDictionary *> *snapshot = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < (NSInteger)FLEXingJBProbeKindCount; i++) {
        FLEXingJBProbeSlot *slot = &gJBProbeSlots[i];
        int32_t count = __atomic_load_n(&slot->count, __ATOMIC_RELAXED);
        if (count <= 0) continue;
        NSString *sample = @"";
        if (__atomic_load_n(&slot->sampleState, __ATOMIC_ACQUIRE) == 2) {
            char buffer[FLEXING_JB_PROBE_SAMPLE_MAX];
            memcpy(buffer, slot->sample, sizeof(buffer));
            buffer[sizeof(buffer) - 1] = '\0';
            sample = [NSString stringWithUTF8String:buffer] ?: @"";
        }
        snapshot[FLEXingJBProbeNameForKind((FLEXingJBProbeKind)i)] =
            @{@"count": @(count), @"sample": sample};
    }
    return snapshot.copy;
}

NSString * _Nullable FLEXingJBProbeHitSummary(void) {
    int64_t total = 0;
    for (NSInteger i = 0; i < (NSInteger)FLEXingJBProbeKindCount; i++) {
        int32_t count = __atomic_load_n(&gJBProbeSlots[i].count, __ATOMIC_RELAXED);
        if (count > 0) total += count;
    }
    if (total <= 0) return nil;
    NSMutableString *summary = [NSMutableString stringWithFormat:@"total=%lld", (long long)total];
    for (NSInteger i = 0; i < (NSInteger)FLEXingJBProbeKindCount; i++) {
        FLEXingJBProbeSlot *slot = &gJBProbeSlots[i];
        int32_t count = __atomic_load_n(&slot->count, __ATOMIC_RELAXED);
        if (count <= 0) continue;
        [summary appendFormat:@" %@=%d", FLEXingJBProbeNameForKind((FLEXingJBProbeKind)i), (int)count];
        if (__atomic_load_n(&slot->sampleState, __ATOMIC_ACQUIRE) == 2) {
            char buffer[FLEXING_JB_PROBE_SAMPLE_MAX];
            memcpy(buffer, slot->sample, sizeof(buffer));
            buffer[sizeof(buffer) - 1] = '\0';
            if (buffer[0]) [summary appendFormat:@"(%@)", [NSString stringWithUTF8String:buffer] ?: @""];
        }
    }
    return summary.copy;
}
