//
//  FLEXingJailbreakProbes.m
//  FlexPatch — 命中遥测与环境变量判定（供 FLEXingPackRuntime 越狱路径画像与崩溃取证使用）
//
//  C 热路径（getenv 判定、命中记录）只用编译期静态 C 表，不创建任何 ObjC 对象。
//

#import "FLEXingJailbreakProbes.h"
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <stdio.h>
#import <time.h>
#import <unistd.h>

#pragma mark - 环境变量判定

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
//    直接闪退，4s 命中快照根本写不出来，只有这圈能说明「崩溃前它查了什么」。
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
