//
//  FLEXingPackManager.m
//  FlexPatch — 智能扩展包核心（管理端读写 + 注入侧只读画像 / 越狱 C 层过滤）
//

#import "FLEXingPackManager.h"
#import "FLEXingBuiltInPackData.h"
#import "FLEXingConfig.h"
#import "FLEXingAppConfig.h"
#import "FLEXingNetworkRuleStore.h"
#import "FLEXingNetworkRuleModel.h"
#import "../Patches/FLEXingRuleModel.h"
#import "../Patches/FLEXingRuleStore.h"

#import <CoreFoundation/CoreFoundation.h>
#import <zlib.h>
#import <sys/stat.h>
#import <sys/types.h>
#import <dirent.h>
#import <errno.h>
#import <limits.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <unistd.h>
#import <dlfcn.h>

#ifndef FLEXING_MANAGER_APP
#define DISABLE_ROOTLESS_COMPAT_WARNING 1
#import <rootless.h>
#endif

NSString * const FLEXingPackFormatIdentifier = @"FLEXing.Pack/v1";
NSString * const FLEXingPacksChangedNotification = @"com.github.devnoname120.flexing.packschanged";
NSString * const FLEXingPackManagerDidChangeNotification = @"com.github.devnoname120.flexing.packs.localchanged";

static NSString * const kPackIndexFileName = @"com.github.devnoname120.flexing.packs.json";
static const NSUInteger kPackMaxUncompressedBytes = 64UL * 1024UL * 1024UL;
static const NSUInteger kPackMaxRulesPerKind = 12000;

static NSError *FLEXingPackError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"FLEXingPack" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"扩展包处理失败"}];
}

NSString *FLEXingPackMethodSubscriptionID(NSString *packID) {
    return [@"pack:" stringByAppendingString:packID.length > 0 ? packID : @""];
}

// ─── gzip（自包含 zlib，不依赖仅链接在 Manager 的 FLEXingRuleExporter）────────

NSData *FLEXingPackGzipCompress(NSData *data) {
    if (data.length == 0) return nil;
    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (deflateInit2(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) return nil;

    NSUInteger inputOffset = 0;
    NSMutableData *output = [NSMutableData dataWithLength:64 * 1024];
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.avail_in == 0 && inputOffset < data.length) {
            uInt chunk = (uInt)MIN(data.length - inputOffset, (NSUInteger)UINT_MAX);
            stream.next_in = (Bytef *)data.bytes + inputOffset;
            stream.avail_in = chunk;
            inputOffset += chunk;
        }
        if (stream.total_out >= output.length) [output increaseLengthBy:64 * 1024];
        stream.next_out = (Bytef *)output.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)MIN(output.length - stream.total_out, (NSUInteger)UINT_MAX);
        status = deflate(&stream, (stream.avail_in == 0 && inputOffset >= data.length) ? Z_FINISH : Z_NO_FLUSH);
    }
    NSUInteger totalOut = (NSUInteger)stream.total_out;
    deflateEnd(&stream);
    if (status != Z_STREAM_END) return nil;
    output.length = totalOut;
    return output;
}

NSData *FLEXingPackGunzipIfNeeded(NSData *data, NSError **outError) {
    if (data.length == 0) {
        if (outError) *outError = FLEXingPackError(1, @"扩展包数据为空。");
        return nil;
    }
    if (data.length < 2) return data;
    const uint8_t *magic = (const uint8_t *)data.bytes;
    if (magic[0] != 0x1f || magic[1] != 0x8b) return data;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, 15 + 32) != Z_OK) {
        if (outError) *outError = FLEXingPackError(2, @"gzip 解压初始化失败。");
        return nil;
    }

    NSUInteger inputOffset = 0;
    NSMutableData *output = [NSMutableData dataWithLength:256 * 1024];
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.avail_in == 0 && inputOffset < data.length) {
            uInt chunk = (uInt)MIN(data.length - inputOffset, (NSUInteger)UINT_MAX);
            stream.next_in = (Bytef *)data.bytes + inputOffset;
            stream.avail_in = chunk;
            inputOffset += chunk;
        }
        if (stream.total_out >= kPackMaxUncompressedBytes) {
            inflateEnd(&stream);
            if (outError) *outError = FLEXingPackError(3, @"扩展包解压后超过 64MB 上限，已拒绝（防压缩炸弹）。");
            return nil;
        }
        if (stream.total_out >= output.length) {
            NSUInteger nextLen = MIN(output.length * 2, kPackMaxUncompressedBytes + 1);
            [output increaseLengthBy:nextLen - output.length];
        }
        NSUInteger avail = output.length - stream.total_out;
        if (avail > UINT_MAX) avail = UINT_MAX;
        stream.next_out = (Bytef *)output.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)avail;
        status = inflate(&stream, Z_NO_FLUSH);
    }
    NSUInteger totalOut = (NSUInteger)stream.total_out;
    inflateEnd(&stream);

    if (status != Z_STREAM_END || totalOut == 0) {
        if (outError) *outError = FLEXingPackError(4, @"gzip 数据损坏或被截断。");
        return nil;
    }
    output.length = totalOut;
    return output;
}

// ─── 路径与文件原子读写（与 RuleStore / NetworkRuleStore 多候选路径口径一致）───

static NSString *FLEXingPackPayloadFileName(NSString *packID) {
    return [NSString stringWithFormat:@"com.github.devnoname120.flexing.pack.%@.fxpack", packID];
}

static NSArray<NSString *> *FLEXingPackPathCandidatesForFileName(NSString *fileName) {
    NSString *realPath = [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@", fileName];
    NSString *resolved = FLEXING_ROOT_PATH_NS(realPath);
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *p) {
        if (p.length > 0 && ![candidates containsObject:p]) [candidates addObject:p];
    };
#ifdef FLEXING_MANAGER_APP
    for (NSString *prefix in FLEXingRootPrefixCandidates()) {
        if (prefix.length > 0) add([prefix stringByAppendingString:realPath]);
    }
#endif
    add(resolved);
    add(realPath);
    return candidates;
}

static NSTimeInterval FLEXingPackFileStamp(NSString *path, off_t *sizeOut) {
    if (sizeOut) *sizeOut = 0;
    struct stat st;
    if (!path || stat(path.fileSystemRepresentation, &st) != 0) return 0;
    if (sizeOut) *sizeOut = st.st_size;
    return (NSTimeInterval)st.st_mtimespec.tv_sec + (NSTimeInterval)st.st_mtimespec.tv_nsec / 1e9;
}

static NSString *FLEXingPackNewestCandidatePath(NSArray<NSString *> *candidates,
                                                NSTimeInterval *mtimeOut, off_t *sizeOut) {
    NSString *best = nil;
    NSTimeInterval bestTime = -1;
    off_t bestSize = 0;
    for (NSString *path in candidates) {
        off_t sz = 0;
        NSTimeInterval t = FLEXingPackFileStamp(path, &sz);
        if (t > 0 && (best == nil || t >= bestTime)) {
            best = path;
            bestTime = t;
            bestSize = sz;
        }
    }
    if (mtimeOut) *mtimeOut = best ? bestTime : 0;
    if (sizeOut) *sizeOut = best ? bestSize : 0;
    return best;
}

static NSData *FLEXingPackReadNewestData(NSArray<NSString *> *candidates) {
    NSTimeInterval bestTime = 0;
    NSString *path = FLEXingPackNewestCandidatePath(candidates, &bestTime, NULL);
    if (!path) return nil;
    return [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
}

/// 与 NetworkRuleStore._persistLocked 同策略：所有可写候选路径都写一遍，避免 jbroot 前缀不一致导致读写错位。
static BOOL FLEXingPackWriteToCandidates(NSData *data, NSArray<NSString *> *candidates, NSError **outError) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *lastError = nil;
    BOOL wrote = NO;
    for (NSString *path in candidates) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSError *writeError = nil;
        if ([data writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
            chmod(path.fileSystemRepresentation, 0666);
            wrote = YES;
        } else {
            lastError = writeError;
        }
    }
    if (!wrote && outError) {
        *outError = lastError ?: FLEXingPackError(5, @"无法写入共享 Preferences 目录（请检查管理 App 的 no-sandbox / platform-application 签名权限）。");
    }
    return wrote;
}

// ─── 字段归一化工具 ─────────────────────────────────────────────────────────

static NSString *FLEXingPackTrimmedString(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length > 0 ? s : nil;
}

static BOOL FLEXingPackValidBundleID(NSString *bundle) {
    if (bundle.length == 0 || bundle.length > 200) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    return [bundle rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static BOOL FLEXingPackValidPackID(NSString *packID) {
    if (packID.length == 0 || packID.length > 80) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    if ([packID rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) return NO;
    unichar c = [packID characterAtIndex:0];
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
}

static NSArray<NSString *> *FLEXingPackStringArray(id raw, NSUInteger maxCount,
                                                   NSUInteger minLen, NSUInteger maxLen,
                                                   BOOL lowercase) {
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)raw) {
        NSString *s = FLEXingPackTrimmedString(item);
        if (!s) continue;
        if (lowercase) s = s.lowercaseString;
        if (s.length < minLen || s.length > maxLen || [seen containsObject:s]) continue;
        [seen addObject:s];
        [out addObject:s];
        if (out.count >= maxCount) break;
    }
    return out;
}

static NSArray<NSString *> *FLEXingPackNormalizeSchemes(id raw, NSUInteger maxCount) {
    NSArray<NSString *> *base = FLEXingPackStringArray(raw, maxCount, 2, 120, YES);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *s in base) {
        NSString *scheme = [s containsString:@":"] ? s : [s stringByAppendingString:@"://"];
        if (![scheme containsString:@"://"]) continue;
        NSString *name = [[scheme componentsSeparatedByString:@":"] firstObject] ?: @"";
        if (name.length == 0 || name.length > 64) continue;
        if (![out containsObject:scheme]) [out addObject:scheme];
        if (out.count >= maxCount) break;
    }
    return out;
}

static NSDictionary<NSString *, NSArray<NSString *> *> *FLEXingPackNormalizeStringMap(id raw,
                                                                                     NSUInteger minItemLen) {
    if (![raw isKindOfClass:NSDictionary.class]) return @{};
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *out = [NSMutableDictionary dictionary];
    for (id key in (NSDictionary *)raw) {
        NSString *bundle = FLEXingPackTrimmedString(key);
        if (bundle.length == 0 || bundle.length > 200) continue;
        if (![bundle isEqualToString:@"*"] && !FLEXingPackValidBundleID(bundle)) continue;
        NSArray<NSString *> *items = FLEXingPackStringArray(((NSDictionary *)raw)[key], 1500, minItemLen, 300, NO);
        if (items.count > 0) out[bundle] = items;
        if (out.count >= 2000) break;
    }
    return out;
}

// ── intelligence 推理模型白名单归一化 ──
// 只产出「推理候选建议」，绝不直接安装任何规则。动作白名单限定为 L1 安全动作：
// ReturnValue(0) / Skip(1) / SetArgument(2) / FilterAdItems(13) / SkipAdInsertion(17)。
static BOOL FLEXingPackIntelligenceActionAllowed(NSInteger action) {
    return action == FLEXingRuleActionReturnValue || action == FLEXingRuleActionSkip ||
           action == FLEXingRuleActionSetArgument || action == FLEXingRuleActionFilterAdItems ||
           action == FLEXingRuleActionSkipAdInsertion;
}

static NSSet<NSString *> *FLEXingPackIntelligenceStrategySet(void) {
    static NSSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[
            @"skipOrBoolNo", @"returnBoolNo", @"returnZero", @"returnNilObject",
            @"emptyArrayOrFilter", @"returnEmptyDict", @"setBoolArgSafe", @"setNumericArgSafe", @"skipVoid",
            @"filterAdItems", @"skipAdInsertion", @"safeByReturn"
        ]];
    });
    return s;
}

static NSString *FLEXingPackNormalizeActionValue(NSInteger action, NSInteger valueType, id rawValue) {
    NSString *v = [rawValue isKindOfClass:NSString.class] ? rawValue : nil;
    if (action == FLEXingRuleActionSkip || action == FLEXingRuleActionFilterAdItems ||
        action == FLEXingRuleActionSkipAdInsertion) {
        return nil; // 这些动作不需要 value
    }
    if (action == FLEXingRuleActionSetArgument) {
        if (valueType == FLEXingRuleValueTypeBoolean) return (v.boolValue) ? @"YES" : @"NO";
        if (valueType == FLEXingRuleValueTypeInteger || valueType == FLEXingRuleValueTypeFloating) {
            return (v.length > 0) ? v : @"0";
        }
        return nil; // 其它参数类型不改写
    }
    // ReturnValue
    if (valueType == FLEXingRuleValueTypeVoid) return nil;
    if (valueType == FLEXingRuleValueTypeBoolean) return (v.boolValue) ? @"YES" : @"NO";
    if (valueType == FLEXingRuleValueTypeObject || valueType == FLEXingRuleValueTypeNull ||
        valueType == FLEXingRuleValueTypeClass) {
        return @"nil";
    }
    if (valueType == FLEXingRuleValueTypeJSON) {
        return (v.length > 0) ? v : @"[]";
    }
    return (v.length > 0 && v.length <= 200) ? v : @"0";
}

static NSSet<NSString *> *FLEXingPackLaunchFlowRoleSet(void) {
    static NSSet *roles = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        roles = [NSSet setWithArray:@[@"adGate", @"stageEntry", @"homeTransition", @"completion"]];
    });
    return roles;
}

static BOOL FLEXingPackLaunchFlowValidName(NSString *s, BOOL selector) {
    if (![s isKindOfClass:NSString.class] || s.length < 2 || s.length > (selector ? 160 : 200)) return NO;
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    if ([s rangeOfCharacterFromSet:ws].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                  c == '_' || c == '.' || (selector && c == ':');
        if (!ok) return NO;
    }
    return YES;
}

static NSArray<NSArray *> *FLEXingPackNormalizeLaunchFlowRows(id raw) {
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSArray *> *rows = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in (NSArray *)raw) {
        if (rows.count >= 80) break;
        if (![item isKindOfClass:NSArray.class]) continue;
        NSArray *r = (NSArray *)item;
        if (r.count < 3) continue;
        NSString *cls = FLEXingPackTrimmedString(r[0]);
        NSString *sel = FLEXingPackTrimmedString(r[1]);
        if (!FLEXingPackLaunchFlowValidName(cls, NO) || !FLEXingPackLaunchFlowValidName(sel, YES)) continue;
        NSInteger isCM = [r[2] respondsToSelector:@selector(integerValue)] ? [r[2] integerValue] : 0;
        NSInteger weight = (r.count > 3 && [r[3] respondsToSelector:@selector(integerValue)]) ? [r[3] integerValue] : 85;
        if (weight < 30 || weight > 100) weight = 85;
        NSString *key = [NSString stringWithFormat:@"%ld|%@|%@", (long)(isCM != 0), cls, sel];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [rows addObject:@[cls, sel, @(isCM != 0), @(weight)]];
    }
    return rows;
}

static NSDictionary *FLEXingPackNormalizeLaunchFlowBlock(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *rl = (NSDictionary *)raw;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"version"] = @1;
    NSInteger windowSec = [rl[@"windowSeconds"] respondsToSelector:@selector(integerValue)]
        ? [rl[@"windowSeconds"] integerValue] : 12;
    if (windowSec < 4 || windowSec > 30) windowSec = 12;
    NSInteger maxSkips = [rl[@"maxStageSkips"] respondsToSelector:@selector(integerValue)]
        ? [rl[@"maxStageSkips"] integerValue] : 8;
    if (maxSkips < 1 || maxSkips > 20) maxSkips = 8;
    out[@"windowSeconds"] = @(windowSec);
    out[@"maxStageSkips"] = @(maxSkips);

    NSMutableArray *patterns = [NSMutableArray array];
    NSMutableSet *seenPatIDs = [NSMutableSet set];
    NSSet *roleSet = FLEXingPackLaunchFlowRoleSet();
    NSSet *allowedRet = [NSSet setWithArray:@[@"v", @"B", @"c", @"i", @"s", @"l", @"q", @"@", @"C", @"I", @"S", @"L", @"Q"]];
    id rawPats = rl[@"patterns"];
    if ([rawPats isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)rawPats) {
            if (patterns.count >= 120) break;
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *pid = FLEXingPackTrimmedString(item[@"id"]);
            NSString *label = FLEXingPackTrimmedString(item[@"label"]);
            NSString *role = FLEXingPackTrimmedString(item[@"role"]);
            if (pid.length == 0 || pid.length > 60 || label.length == 0 || label.length > 80) continue;
            if (![roleSet containsObject:role] || [seenPatIDs containsObject:pid]) continue;
            NSArray *tokensAny = FLEXingPackStringArray(item[@"tokensAny"], 30, 1, 30, YES);
            NSArray *tokensAll = FLEXingPackStringArray(item[@"tokensAll"], 10, 1, 30, YES);
            NSArray *tokensNot = FLEXingPackStringArray(item[@"tokensNot"], 20, 1, 30, YES);
            NSArray *subAny = FLEXingPackStringArray(item[@"substringsAny"], 30, 2, 40, YES);
            if (tokensAny.count == 0 && tokensAll.count == 0 && subAny.count == 0) continue;
            NSArray *rawRet = FLEXingPackStringArray(item[@"returnChars"], 12, 1, 2, NO);
            NSMutableArray *retChars = [NSMutableArray array];
            for (NSString *rc in rawRet) {
                if ([allowedRet containsObject:rc] && ![retChars containsObject:rc]) [retChars addObject:rc];
            }
            NSInteger score = [item[@"score"] respondsToSelector:@selector(integerValue)] ? [item[@"score"] integerValue] : 70;
            if (score < 10 || score > 100) score = 70;
            NSInteger maxParams = [item[@"maxParams"] respondsToSelector:@selector(integerValue)] ? [item[@"maxParams"] integerValue] : 2;
            if (maxParams < 0 || maxParams > 6) maxParams = 2;
            [seenPatIDs addObject:pid];
            [patterns addObject:@{
                @"id": pid, @"label": label, @"role": role, @"score": @(score),
                @"tokensAny": tokensAny, @"tokensAll": tokensAll, @"tokensNot": tokensNot,
                @"substringsAny": subAny, @"returnChars": retChars, @"maxParams": @(maxParams),
            }];
        }
    }
    if (patterns.count > 0) out[@"patterns"] = patterns;

    NSMutableDictionary *profiles = [NSMutableDictionary dictionary];
    id rawProfiles = rl[@"bundleProfiles"];
    if ([rawProfiles isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)rawProfiles) {
            NSString *bundle = FLEXingPackTrimmedString(key);
            if (!FLEXingPackValidBundleID(bundle) || [bundle isEqualToString:@"*"]) continue;
            id prof = ((NSDictionary *)rawProfiles)[key];
            if (![prof isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *np = [NSMutableDictionary dictionary];
            for (NSString *srcKey in @[@"stages", @"gates", @"homes", @"completions"]) {
                NSArray *rows = FLEXingPackNormalizeLaunchFlowRows(((NSDictionary *)prof)[srcKey]);
                if (rows.count > 0) np[srcKey] = rows;
            }
            NSArray *classes = FLEXingPackStringArray(((NSDictionary *)prof)[@"classes"], 120, 2, 200, NO);
            NSMutableArray *cleanClasses = [NSMutableArray array];
            for (NSString *cn in classes) {
                if (FLEXingPackLaunchFlowValidName(cn, NO)) [cleanClasses addObject:cn];
            }
            if (cleanClasses.count > 0) np[@"classes"] = cleanClasses;
            if (np.count > 0) profiles[bundle] = np;
            if (profiles.count >= 300) break;
        }
    }
    if (profiles.count > 0) out[@"bundleProfiles"] = profiles;
    return (patterns.count > 0 || profiles.count > 0) ? out : @{};
}

static NSDictionary *FLEXingPackNormalizeIntelligenceBlock(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *ri = (NSDictionary *)raw;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"version"] = @1;

    // 1) selectorPriors: { selector: [score, action, valueType, value, support] }
    NSMutableDictionary *priors = [NSMutableDictionary dictionary];
    id rawPriors = ri[@"selectorPriors"];
    if ([rawPriors isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)rawPriors) {
            NSString *sel = FLEXingPackTrimmedString(key);
            if (sel.length < 2 || sel.length > 160 || [sel hasPrefix:@"_"]) continue;
            id row = ((NSDictionary *)rawPriors)[key];
            if (![row isKindOfClass:NSArray.class] || [(NSArray *)row count] < 4) continue;
            NSArray *a = (NSArray *)row;
            NSInteger score = [a[0] respondsToSelector:@selector(integerValue)] ? [a[0] integerValue] : 0;
            NSInteger action = [a[1] respondsToSelector:@selector(integerValue)] ? [a[1] integerValue] : -1;
            NSInteger vt = [a[2] respondsToSelector:@selector(integerValue)] ? [a[2] integerValue] : 0;
            NSInteger support = (a.count > 4 && [a[4] respondsToSelector:@selector(integerValue)]) ? [a[4] integerValue] : 1;
            if (score < 10 || score > 100 || !FLEXingPackIntelligenceActionAllowed(action)) continue;
            if (vt < 0 || vt > 10) continue;
            NSString *val = FLEXingPackNormalizeActionValue(action, vt, (a.count > 3 ? a[3] : nil));
            if (action == FLEXingRuleActionSetArgument || action == FLEXingRuleActionReturnValue) {
                if (val == nil) continue;
            }
            NSMutableDictionary *item = [NSMutableDictionary dictionaryWithDictionary:@{
                @"score": @(score), @"action": @(action), @"valueType": @(vt), @"support": @(MAX(1, MIN(9999, support)))
            }];
            if (val) item[@"value"] = val;
            priors[sel] = item;
            if (priors.count >= 5000) break;
        }
    }
    if (priors.count > 0) out[@"selectorPriors"] = priors;

    // 2) methodPatterns: 数组（有序，按 score 由高到低匹配）
    NSMutableArray *patterns = [NSMutableArray array];
    id rawPats = ri[@"methodPatterns"];
    NSSet *strategies = FLEXingPackIntelligenceStrategySet();
    if ([rawPats isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)rawPats) {
            if (patterns.count >= 100) break;
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *pid = FLEXingPackTrimmedString(item[@"id"]);
            NSString *label = FLEXingPackTrimmedString(item[@"label"]);
            NSString *strategy = FLEXingPackTrimmedString(item[@"strategy"]);
            if (pid.length == 0 || pid.length > 60 || label.length == 0 || label.length > 80) continue;
            if (![strategies containsObject:strategy]) continue;
            NSArray *tokensAny = FLEXingPackStringArray(item[@"tokensAny"], 30, 1, 30, YES);
            NSArray *tokensAll = FLEXingPackStringArray(item[@"tokensAll"], 10, 1, 30, YES);
            NSArray *tokensNot = FLEXingPackStringArray(item[@"tokensNot"], 20, 1, 30, YES);
            NSArray *subAny = FLEXingPackStringArray(item[@"substringsAny"], 30, 2, 40, YES);
            NSArray *paramToks = FLEXingPackStringArray(item[@"paramTypeTokens"], 30, 2, 40, YES);
            NSArray *retChars = FLEXingPackStringArray(item[@"returnChars"], 12, 1, 2, NO);
            if (tokensAny.count == 0 && tokensAll.count == 0 && subAny.count == 0 && paramToks.count == 0) continue;
            NSInteger score = [item[@"score"] respondsToSelector:@selector(integerValue)] ? [item[@"score"] integerValue] : 60;
            if (score < 10 || score > 100) score = 60;
            NSInteger paramIndex = [item[@"paramIndex"] respondsToSelector:@selector(integerValue)] ? [item[@"paramIndex"] integerValue] : 1;
            if (paramIndex < 1 || paramIndex > 2) paramIndex = 1;
            NSInteger maxParams = [item[@"maxParams"] respondsToSelector:@selector(integerValue)] ? [item[@"maxParams"] integerValue] : 2;
            if (maxParams < 0 || maxParams > 3) maxParams = 2;
            [patterns addObject:@{
                @"id": pid, @"label": label, @"strategy": strategy,
                @"tokensAny": tokensAny, @"tokensAll": tokensAll, @"tokensNot": tokensNot,
                @"substringsAny": subAny,
                @"paramTypeTokens": paramToks, @"paramIndex": @(paramIndex),
                @"returnChars": retChars, @"maxParams": @(maxParams),
                @"needAdContext": @([item[@"needAdContext"] respondsToSelector:@selector(boolValue)] && [item[@"needAdContext"] boolValue]),
                @"excludeUIView": @([item[@"excludeUIView"] respondsToSelector:@selector(boolValue)] && [item[@"excludeUIView"] boolValue]),
                @"score": @(score),
            }];
        }
    }
    if (patterns.count > 0) out[@"methodPatterns"] = patterns;

    // 3) bundleHints: { bundleID: { m: [[cls, sel, isCM, action, vt, value, weight, source]...], c: {cls: adType} } }
    NSMutableDictionary *hints = [NSMutableDictionary dictionary];
    id rawHints = ri[@"bundleHints"];
    if ([rawHints isKindOfClass:NSDictionary.class]) {
        for (id bkey in (NSDictionary *)rawHints) {
            NSString *bundle = FLEXingPackTrimmedString(bkey);
            if (bundle.length == 0 || bundle.length > 200) continue;
            if (![bundle isEqualToString:@"*"] && !FLEXingPackValidBundleID(bundle)) continue;
            id hb = ((NSDictionary *)rawHints)[bkey];
            if (![hb isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *hOut = [NSMutableDictionary dictionary];
            id rawM = ((NSDictionary *)hb)[@"m"];
            if ([rawM isKindOfClass:NSArray.class]) {
                NSMutableArray *methods = [NSMutableArray array];
                for (id rowObj in (NSArray *)rawM) {
                    if (methods.count >= 4000) break;
                    if (![rowObj isKindOfClass:NSArray.class]) continue;
                    NSArray *r = (NSArray *)rowObj;
                    if (r.count < 6) continue;
                    NSString *cls = FLEXingPackTrimmedString(r[0]);
                    NSString *sel = FLEXingPackTrimmedString(r[1]);
                    if (cls.length < 2 || cls.length > 200 || sel.length < 2 || sel.length > 160) continue;
                    NSInteger isCM = [r[2] respondsToSelector:@selector(integerValue)] ? [r[2] integerValue] : 0;
                    NSInteger action = [r[3] respondsToSelector:@selector(integerValue)] ? [r[3] integerValue] : -1;
                    NSInteger vt = [r[4] respondsToSelector:@selector(integerValue)] ? [r[4] integerValue] : 0;
                    if (!FLEXingPackIntelligenceActionAllowed(action)) continue;
                    if (vt < 0 || vt > 10) continue;
                    NSInteger weight = (r.count > 6 && [r[6] respondsToSelector:@selector(integerValue)]) ? [r[6] integerValue] : 85;
                    if (weight < 30 || weight > 100) weight = 85;
                    NSString *src = (r.count > 7 && [r[7] isKindOfClass:NSString.class]) ? r[7] : @"情报";
                    if (src.length > 40) src = [src substringToIndex:40];
                    NSString *val = FLEXingPackNormalizeActionValue(action, vt, r[5]);
                    if ((action == FLEXingRuleActionReturnValue || action == FLEXingRuleActionSetArgument) && !val) continue;
                    NSMutableArray *norm = [NSMutableArray arrayWithArray:@[cls, sel, @(isCM != 0), @(action), @(vt)]];
                    [norm addObject:val ?: [NSNull null]];
                    [norm addObject:@(weight)];
                    [norm addObject:src];
                    [methods addObject:norm];
                }
                if (methods.count > 0) hOut[@"m"] = methods;
            }
            id rawC = ((NSDictionary *)hb)[@"c"];
            if ([rawC isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *clsMap = [NSMutableDictionary dictionary];
                for (id ck in (NSDictionary *)rawC) {
                    NSString *cls = FLEXingPackTrimmedString(ck);
                    NSInteger t = [((NSDictionary *)rawC)[ck] respondsToSelector:@selector(integerValue)]
                        ? [((NSDictionary *)rawC)[ck] integerValue] : 0;
                    if (cls.length < 2 || cls.length > 200 || t < 1 || t > 6) continue;
                    clsMap[cls] = @(t);
                    if (clsMap.count >= 2000) break;
                }
                if (clsMap.count > 0) hOut[@"c"] = clsMap;
            }
            if (hOut.count > 0) hints[bundle] = hOut;
            if (hints.count >= 600) break;
        }
    }
    if (hints.count > 0) out[@"bundleHints"] = hints;

    // 4) launchFlow: 启动广告流程级跳过模型（adGate / stageEntry / homeTransition / completion 模式与精确 App 画像）
    NSDictionary *launchFlow = FLEXingPackNormalizeLaunchFlowBlock(ri[@"launchFlow"]);
    if (launchFlow.count > 0) out[@"launchFlow"] = launchFlow;

    // 返回 out（其中 bundleHints 为紧凑数组，读取合并时还原成字典，节省内存与磁盘体积）。
    return out.count > 1 ? out : @{};
}

static NSArray<NSDictionary *> *FLEXingPackNormalizeMethodRules(id raw, BOOL templates,
                                                                 NSUInteger *skippedOut) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSUInteger skipped = 0;
    if ([raw isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)raw) {
            if (out.count >= kPackMaxRulesPerKind) { skipped++; continue; }
            if (![item isKindOfClass:NSDictionary.class]) { skipped++; continue; }
            FLEXingRule *r = [FLEXingRule fromDictionary:item];
            if (!r) { skipped++; continue; }
            if (templates) {
                r.bundleIdentifier = @"$target";
            } else if (r.bundleIdentifier.length == 0 || [r.bundleIdentifier isEqualToString:@"$target"] ||
                       [r.bundleIdentifier isEqualToString:@"*"]) {
                skipped++;
                continue;
            }
            r.schemaVersion = 1;
            r.source = FLEXingRuleSourceLocal;
            r.subscriptionID = nil;
            r.subscriptionName = nil;
            r.enabled = NO;
            r.pinned = NO;
            if (FLEXingRuleActionIsSuperseded(r.action) || r.layer == FLEXingRuleLayerL3) {
                skipped++;
                continue;
            }
            if ([r validationError] != nil) { skipped++; continue; }
            [out addObject:[r compactDictionary]];
        }
    }
    if (skippedOut) *skippedOut = skipped;
    return out;
}

static NSArray<NSDictionary *> *FLEXingPackNormalizeNetworkRules(id raw, NSUInteger *skippedOut) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSUInteger skipped = 0;
    if ([raw isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)raw) {
            if (out.count >= kPackMaxRulesPerKind) { skipped++; continue; }
            if (![item isKindOfClass:NSDictionary.class]) { skipped++; continue; }
            FLEXingNetworkRule *r = [FLEXingNetworkRule fromDictionary:item];
            if (!r || [r validationError] != nil) { skipped++; continue; }
            r.source = @"local";
            r.subscriptionID = nil;
            r.subscriptionName = nil;
            r.enabled = NO;
            [out addObject:[r toDictionary]];
        }
    }
    if (skippedOut) *skippedOut = skipped;
    return out;
}

static NSString *FLEXingPackSlug(NSString *name) {
    NSString *lower = name.lowercaseString ?: @"sdk";
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < lower.length && out.length < 40; i++) {
        unichar c = [lower characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [out appendFormat:@"%C", c];
        } else if (out.length > 0 && [out characterAtIndex:out.length - 1] != '-') {
            [out appendString:@"-"];
        }
    }
    return out.length > 0 ? out : @"sdk";
}

static NSDictionary *FLEXingPackNormalizeJailbreakBlock(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return @{};
    NSDictionary *dict = raw;
    NSArray<NSString *> *paths = FLEXingPackStringArray(dict[@"paths"], 400, 5, 300, NO);
    NSArray<NSString *> *schemes = FLEXingPackNormalizeSchemes(dict[@"schemes"], 100);
    NSArray<NSString *> *dylibs = FLEXingPackStringArray(dict[@"dylibs"], 200, 3, 200, NO);
    NSArray<NSString *> *notes = FLEXingPackStringArray(dict[@"notes"], 50, 1, 500, NO);
    NSArray<NSString *> *autoBundles = FLEXingPackStringArray(dict[@"autoBundles"], 200, 5, 200, NO);
    NSMutableArray<NSString *> *validAuto = [NSMutableArray array];
    for (NSString *b in autoBundles) if (FLEXingPackValidBundleID(b)) [validAuto addObject:b];

    NSMutableDictionary *profiles = [NSMutableDictionary dictionary];
    id rawProfiles = dict[@"profiles"];
    if ([rawProfiles isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)rawProfiles) {
            NSString *bundle = FLEXingPackTrimmedString(key);
            if (!bundle || !FLEXingPackValidBundleID(bundle)) continue;
            id p = ((NSDictionary *)rawProfiles)[key];
            if (![p isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *np = [NSMutableDictionary dictionary];
            np[@"paths"] = FLEXingPackStringArray(p[@"paths"], 400, 5, 300, NO);
            np[@"schemes"] = FLEXingPackNormalizeSchemes(p[@"schemes"], 100);
            if (p[@"cPathFilter"] != nil) np[@"cPathFilter"] = @([p[@"cPathFilter"] boolValue]);
            if ([np[@"paths"] count] > 0 || [np[@"schemes"] count] > 0) profiles[bundle] = np;
        }
    }

    NSUInteger skippedTemplates = 0;
    NSArray *templates = FLEXingPackNormalizeMethodRules(dict[@"methodTemplates"], YES, &skippedTemplates);
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (paths.count) result[@"paths"] = paths;
    if (schemes.count) result[@"schemes"] = schemes;
    if (dylibs.count) result[@"dylibs"] = dylibs;
    if (notes.count) result[@"notes"] = notes;
    if (validAuto.count) result[@"autoBundles"] = validAuto;
    if (profiles.count) result[@"profiles"] = profiles;
    if (templates.count) result[@"methodTemplates"] = templates;
    return result;
}

// ─── FLEXingPackManager ──────────────────────────────────────────────────────

@interface FLEXingPackManager ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong, nullable) NSDictionary *cachedIndex;
@property (nonatomic, assign) NSTimeInterval cachedIndexMTime;
@property (nonatomic, assign) off_t cachedIndexSize;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *packCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *knowledgeCache;
@property (nonatomic, strong, nullable) NSDictionary *cachedBuiltInBaselinePack;
@property (nonatomic, assign) BOOL builtInBaselineLoaded;
- (void)_handleExternalPackChange;
- (void)_broadcastChange;
- (nullable NSDictionary *)_builtInBaselinePack;
- (NSDictionary *)_knowledgeForBundle:(NSString *)bundleID;
- (NSDictionary *)_jailbreakPathProfileForBundle:(NSString *)bundleID;
@end

static void FLEXingPackDarwinCallback(CFNotificationCenterRef center, void *observer,
                                      CFStringRef name, const void *object,
                                      CFDictionaryRef userInfo) {
    if (!observer) return;
    FLEXingPackManager *mgr = (__bridge FLEXingPackManager *)observer;
    [mgr _handleExternalPackChange];
}

@implementation FLEXingPackManager

+ (instancetype)sharedManager {
    static FLEXingPackManager *mgr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mgr = [FLEXingPackManager new];
    });
    return mgr;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSRecursiveLock alloc] init];
        _packCache = [NSMutableDictionary dictionary];
        _knowledgeCache = [NSMutableDictionary dictionary];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)(self),
                                        FLEXingPackDarwinCallback,
                                        (__bridge CFStringRef)FLEXingPacksChangedNotification,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)(self), NULL, NULL);
}

// ── 解析与校验（纯函数） ──

+ (NSDictionary *)parsePackData:(NSData *)data error:(NSError **)outError {
    NSData *payload = FLEXingPackGunzipIfNeeded(data, outError);
    if (!payload) return nil;
    if (payload.length > kPackMaxUncompressedBytes) {
        if (outError) *outError = FLEXingPackError(3, @"扩展包 JSON 超过 64MB 上限。");
        return nil;
    }
    NSError *jsonErr = nil;
    id root = [NSJSONSerialization JSONObjectWithData:payload options:0 error:&jsonErr];
    if (![root isKindOfClass:NSDictionary.class]) {
        if (outError) *outError = FLEXingPackError(6, [NSString stringWithFormat:@"扩展包不是有效 JSON 对象：%@", jsonErr.localizedDescription ?: @""]);
        return nil;
    }
    NSDictionary *dict = root;
    NSString *format = FLEXingPackTrimmedString(dict[@"format"] ?: dict[@"schema"]);
    if (![format isEqualToString:FLEXingPackFormatIdentifier]) {
        if (outError) *outError = FLEXingPackError(7, [NSString stringWithFormat:@"扩展包格式标识不支持（需要 %@，实际为 %@）。", FLEXingPackFormatIdentifier, format ?: @"空"]);
        return nil;
    }
    NSString *packID = FLEXingPackTrimmedString(dict[@"id"]);
    if (!FLEXingPackValidPackID(packID)) {
        if (outError) *outError = FLEXingPackError(8, @"扩展包 id 不合法（只允许字母、数字、点、下划线、短横线，1~80 字符且以字母数字开头）。");
        return nil;
    }

    id rawVersion = dict[@"version"];
    NSString *version = [rawVersion isKindOfClass:NSString.class] ? FLEXingPackTrimmedString(rawVersion)
                      : ([rawVersion respondsToSelector:@selector(stringValue)] ? [rawVersion stringValue] : nil);
    if (version.length == 0 || version.length > 40) version = @"1.0.0";
    NSString *title = FLEXingPackTrimmedString(dict[@"title"]);
    if (title.length == 0 || title.length > 80) title = packID;
    NSString *summary = FLEXingPackTrimmedString(dict[@"summary"]) ?: @"";
    if (summary.length > 500) summary = [summary substringToIndex:500];
    NSString *author = FLEXingPackTrimmedString(dict[@"author"]) ?: @"FLEXing";
    if (author.length > 80) author = [author substringToIndex:80];
    NSString *category = FLEXingPackTrimmedString(dict[@"category"]) ?: @"ad";
    NSSet *cats = [NSSet setWithArray:@[@"ad", @"jailbreak", @"mixed", @"knowledge"]];
    if (![cats containsObject:category]) category = @"mixed";

    NSUInteger skippedMethod = 0, skippedNetwork = 0;
    NSArray *methodRules = FLEXingPackNormalizeMethodRules(dict[@"methodRules"], NO, &skippedMethod);
    NSArray *networkRules = FLEXingPackNormalizeNetworkRules(dict[@"networkRules"], &skippedNetwork);

    NSMutableDictionary *knowledge = [NSMutableDictionary dictionary];
    id rawK = dict[@"knowledge"];
    if ([rawK isKindOfClass:NSDictionary.class]) {
        NSDictionary *rk = rawK;
        NSDictionary *adClasses = FLEXingPackNormalizeStringMap(rk[@"adClasses"], 2);
        NSDictionary *adPrefixes = FLEXingPackNormalizeStringMap(rk[@"adPrefixes"], 4);
        NSDictionary *launchClasses = FLEXingPackNormalizeStringMap(rk[@"launchClasses"], 2);
        if (adClasses.count) knowledge[@"adClasses"] = adClasses;
        if (adPrefixes.count) knowledge[@"adPrefixes"] = adPrefixes;
        if (launchClasses.count) knowledge[@"launchClasses"] = launchClasses;

        NSMutableArray *sdkGroups = [NSMutableArray array];
        id rawSDKs = rk[@"adSDKs"];
        if ([rawSDKs isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)rawSDKs) {
                if (sdkGroups.count >= 150) break;
                if (![item isKindOfClass:NSDictionary.class]) continue;
                NSString *name = FLEXingPackTrimmedString(item[@"name"]);
                if (!name || name.length > 80) continue;
                NSArray *prefixes = FLEXingPackStringArray(item[@"prefixes"], 200, 2, 60, NO);
                NSArray *classes = FLEXingPackStringArray(item[@"classes"], 1500, 2, 200, NO);
                NSArray *hints = FLEXingPackStringArray(item[@"frameworkHints"], 50, 3, 100, NO);
                if (prefixes.count == 0 && classes.count == 0 && hints.count == 0) continue;
                NSString *sdkKey = FLEXingPackTrimmedString(item[@"sdkKey"]) ?: FLEXingPackSlug(name);
                if (sdkKey.length > 60) sdkKey = [sdkKey substringToIndex:60];
                [sdkGroups addObject:@{
                    @"sdkKey": sdkKey, @"name": name,
                    @"prefixes": prefixes, @"classes": classes, @"frameworkHints": hints,
                }];
            }
        }
        if (sdkGroups.count) knowledge[@"adSDKs"] = sdkGroups;
    }

    NSDictionary *jailbreak = FLEXingPackNormalizeJailbreakBlock(dict[@"jailbreak"]);
    NSDictionary *intelligence = FLEXingPackNormalizeIntelligenceBlock(dict[@"intelligence"]);
    NSUInteger totalClasses = 0;
    for (NSArray *arr in [knowledge[@"adClasses"] allValues]) totalClasses += arr.count;
    BOOL hasKnowledge = totalClasses > 0 || [knowledge[@"adSDKs"] count] > 0 ||
                        [knowledge[@"adPrefixes"] count] > 0 || [knowledge[@"launchClasses"] count] > 0;

    if (methodRules.count == 0 && networkRules.count == 0 && !hasKnowledge &&
        jailbreak.count == 0 && intelligence.count == 0) {
        if (outError) {
            *outError = FLEXingPackError(9, [NSString stringWithFormat:
                @"扩展包没有可用内容（原始条目可能在安全过滤中被剔除：跳过方法规则 %lu 条、网络规则 %lu 条）。",
                (unsigned long)skippedMethod, (unsigned long)skippedNetwork]);
        }
        return nil;
    }

    NSMutableDictionary *pack = [NSMutableDictionary dictionary];
    pack[@"format"] = FLEXingPackFormatIdentifier;
    pack[@"id"] = packID;
    pack[@"version"] = version;
    pack[@"title"] = title;
    pack[@"summary"] = summary;
    pack[@"category"] = category;
    pack[@"author"] = author;
    if ([dict[@"builtAt"] isKindOfClass:NSString.class]) pack[@"builtAt"] = dict[@"builtAt"];
    pack[@"methodRules"] = methodRules;
    pack[@"networkRules"] = networkRules;
    pack[@"knowledge"] = knowledge;
    if (intelligence.count > 0) pack[@"intelligence"] = intelligence;
    if (jailbreak.count > 0) pack[@"jailbreak"] = jailbreak;
    pack[@"filterStats"] = @{@"skippedMethod": @(skippedMethod), @"skippedNetwork": @(skippedNetwork)};
    return pack;
}

// ── 索引 / 负载读写（调用方需持有 _lock 或按只读缓存约定调用） ──

- (NSArray<NSString *> *)_indexCandidates {
    return FLEXingPackPathCandidatesForFileName(kPackIndexFileName);
}

- (NSMutableDictionary *)_mutableIndexFromDiskLocked {
    NSData *data = FLEXingPackReadNewestData([self _indexCandidates]);
    NSDictionary *dict = nil;
    if (data.length > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([json isKindOfClass:NSDictionary.class]) dict = json;
    }
    NSDictionary *packs = [dict[@"packs"] isKindOfClass:NSDictionary.class] ? dict[@"packs"] : @{};
    return [packs mutableCopy];
}

- (NSDictionary *)_indexLocked {
    NSTimeInterval mtime = 0;
    off_t size = 0;
    FLEXingPackNewestCandidatePath([self _indexCandidates], &mtime, &size);
    if (self.cachedIndex && mtime == self.cachedIndexMTime && size == self.cachedIndexSize) {
        return self.cachedIndex;
    }
    NSData *data = FLEXingPackReadNewestData([self _indexCandidates]);
    NSDictionary *dict = nil;
    if (data.length > 0) {
        @try {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([json isKindOfClass:NSDictionary.class]) dict = json;
        } @catch (__unused NSException *e) { dict = nil; }
    }
    if (!dict || ![dict[@"packs"] isKindOfClass:NSDictionary.class]) {
        dict = @{@"version": @1, @"packs": @{}};
    }
    self.cachedIndex = dict;
    self.cachedIndexMTime = mtime;
    self.cachedIndexSize = size;
    [self.packCache removeAllObjects];
    [self.knowledgeCache removeAllObjects];
    return dict;
}

- (BOOL)_persistIndexLocked:(NSDictionary<NSString *, NSDictionary *> *)packs error:(NSError **)outError {
    NSDictionary *root = @{@"version": @1, @"updatedAt": @([[NSDate date] timeIntervalSince1970]), @"packs": packs};
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingWithoutEscapingSlashes error:outError];
    if (!data) return NO;
    BOOL ok = FLEXingPackWriteToCandidates(data, [self _indexCandidates], outError);
    if (ok) {
        [self.knowledgeCache removeAllObjects];
        [self.packCache removeAllObjects]; // 覆盖升级后不能让同会话详情页继续读旧缓存包
        self.cachedIndex = nil; // 下次读时刷新 mtime / 重读磁盘
    }
    return ok;
}

- (nullable NSString *)_payloadPathNewestForID:(NSString *)packID {
    NSArray<NSString *> *candidates = FLEXingPackPathCandidatesForFileName(FLEXingPackPayloadFileName(packID));
    return FLEXingPackNewestCandidatePath(candidates, NULL, NULL);
}

- (nullable NSDictionary *)_packFromDiskForID:(NSString *)packID error:(NSError **)outError {
    if (self.packCache[packID]) return self.packCache[packID];
    NSString *path = [self _payloadPathNewestForID:packID];
    NSData *data = path ? [NSData dataWithContentsOfFile:path options:0 error:nil] : nil;
    if (!data) {
        if (outError) *outError = FLEXingPackError(10, @"找不到已安装的扩展包内容文件（可能已被清理，请重新导入）。");
        return nil;
    }
    NSError *parseErr = nil;
    NSDictionary *pack = [FLEXingPackManager parsePackData:data error:&parseErr];
    if (!pack) {
        if (outError) *outError = parseErr;
        return nil;
    }
    self.packCache[packID] = pack;
    return pack;
}

- (nullable NSDictionary *)_entryFromIndexLocked:(NSString *)packID {
    NSDictionary *idx = [self _indexLocked];
    NSDictionary *entry = [idx[@"packs"] isKindOfClass:NSDictionary.class] ? idx[@"packs"][packID] : nil;
    return [entry isKindOfClass:NSDictionary.class] ? entry : nil;
}

- (nullable NSDictionary *)installedPackWithID:(NSString *)packID {
    if (!FLEXingPackValidPackID(packID)) return nil;
    [self.lock lock];
    NSDictionary *entry = [self _entryFromIndexLocked:packID];
    NSDictionary *pack = entry ? [self _packFromDiskForID:packID error:nil] : nil;
    [self.lock unlock];
    return pack;
}

- (BOOL)isPackEnabled:(NSString *)packID forBundle:(NSString *)bundleID {
    if (packID.length == 0 || bundleID.length == 0) return NO;
    [self.lock lock];
    NSDictionary *entry = [self _entryFromIndexLocked:packID];
    NSNumber *ov = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? entry[@"bundleOverrides"][bundleID] : nil;
    BOOL result = ov ? ov.boolValue : [entry[@"enabled"] boolValue];
    [self.lock unlock];
    return entry != nil && result;
}

// ── 目标 App 与生效映射计算 ──

+ (NSArray<NSString *> *)_computeTargetBundlesForPack:(NSDictionary *)pack entry:(NSDictionary *)entry {
    NSMutableOrderedSet<NSString *> *set = [NSMutableOrderedSet orderedSet];
    void (^addBundle)(id) = ^(id b) {
        if (![b isKindOfClass:NSString.class]) return;
        if (![b isEqualToString:@"*"] && ![b isEqualToString:@"$target"] && FLEXingPackValidBundleID(b)) {
            [set addObject:b];
        }
    };
    for (NSDictionary *r in pack[@"methodRules"]) addBundle(r[@"bundleIdentifier"]);
    for (NSDictionary *r in pack[@"networkRules"]) {
        NSString *scope = FLEXingPackTrimmedString(r[@"appScope"]) ?: @"";
        if (scope.length > 0 && ![scope isEqualToString:@"*"]) addBundle(scope);
    }
    NSDictionary *k = [pack[@"knowledge"] isKindOfClass:NSDictionary.class] ? pack[@"knowledge"] : @{};
    for (NSString *mapKey in @[@"adClasses", @"launchClasses", @"adPrefixes"]) {
        id map = k[mapKey];
        if ([map isKindOfClass:NSDictionary.class]) {
            for (NSString *b in (NSDictionary *)map) addBundle(b);
        }
    }
    NSDictionary *jb = [pack[@"jailbreak"] isKindOfClass:NSDictionary.class] ? pack[@"jailbreak"] : @{};
    NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : @{};
    for (NSString *b in intel[@"bundleHints"] ?: @{}) addBundle(b);
    NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : @{};
    for (NSString *b in lf[@"bundleProfiles"] ?: @{}) addBundle(b);
    for (NSString *b in jb[@"profiles"] ?: @{}) addBundle(b);
    for (NSString *b in jb[@"autoBundles"] ?: @[]) addBundle(b);
    for (id b in entry[@"jailbreakBindings"] ?: @{}) addBundle(b);
    for (id b in entry[@"bundleOverrides"] ?: @{}) addBundle(b);
    return set.array;
}

- (NSArray<NSString *> *)targetBundlesForPackID:(NSString *)packID {
    [self.lock lock];
    NSDictionary *entry = [self _entryFromIndexLocked:packID];
    NSDictionary *pack = entry ? [self _packFromDiskForID:packID error:nil] : nil;
    NSArray *result = pack ? [FLEXingPackManager _computeTargetBundlesForPack:pack entry:entry] : @[];
    [self.lock unlock];
    return result;
}

- (NSArray<NSString *> *)installedPackSummaries {
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSDictionary *packs = idx[@"packs"] ?: @{};
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:packs.count];
    for (NSString *pid in packs) {
        NSDictionary *entry = packs[pid];
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *pack = [self _packFromDiskForID:pid error:nil] ?: @{};
        NSDictionary *stats = [self _statsForPack:pack entry:entry];
        NSMutableDictionary *s = [NSMutableDictionary dictionary];
        for (NSString *key in @[@"id", @"version", @"title", @"summary", @"category", @"author", @"enabled",
                                @"installedAt", @"updatedAt", @"bundleOverrides", @"jailbreakBindings"]) {
            if (entry[key]) s[key] = entry[key];
        }
        s[@"id"] = pid;
        s[@"stats"] = stats;
        s[@"targetBundles"] = [FLEXingPackManager _computeTargetBundlesForPack:pack entry:entry];
        s[@"hasJailbreak"] = @(([pack[@"jailbreak"] isKindOfClass:NSDictionary.class] &&
                                ((NSDictionary *)pack[@"jailbreak"]).count > 0) || s[@"jailbreakBindings"] != nil);
        [out addObject:s];
    }
    [self.lock unlock];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult t = [b[@"installedAt"] compare:a[@"installedAt"] ?: @0];
        if (t != NSOrderedSame) return t;
        return [a[@"title"] compare:b[@"title"] ?: @""];
    }];
    return out;
}

- (NSDictionary *)_statsForPack:(NSDictionary *)pack entry:(NSDictionary *)entry {
    NSDictionary *k = [pack[@"knowledge"] isKindOfClass:NSDictionary.class] ? pack[@"knowledge"] : @{};
    NSUInteger adClasses = 0;
    for (NSArray *a in [k[@"adClasses"] allValues]) adClasses += a.count;
    NSUInteger launchClasses = 0;
    for (NSArray *a in [k[@"launchClasses"] allValues]) launchClasses += a.count;
    NSArray *templates = [pack[@"jailbreak"][@"methodTemplates"] isKindOfClass:NSArray.class]
        ? pack[@"jailbreak"][@"methodTemplates"] : @[];
    NSUInteger jbProfiles = [pack[@"jailbreak"][@"profiles"] count];
    NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : @{};
    NSUInteger hintMethods = 0;
    for (NSDictionary *hb in [intel[@"bundleHints"] allValues]) {
        hintMethods += [hb[@"m"] count];
    }
    NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : @{};
    return @{
        @"methodRules": @([pack[@"methodRules"] count]),
        @"networkRules": @([pack[@"networkRules"] count]),
        @"adClasses": @(adClasses),
        @"launchClasses": @(launchClasses),
        @"sdkGroups": @([k[@"adSDKs"] count]),
        @"selectorPriors": @([intel[@"selectorPriors"] count]),
        @"methodPatterns": @([intel[@"methodPatterns"] count]),
        @"hintBundles": @([intel[@"bundleHints"] count]),
        @"hintMethods": @(hintMethods),
        @"launchFlowPatterns": @([lf[@"patterns"] count]),
        @"launchFlowProfiles": @([lf[@"bundleProfiles"] count]),
        @"templates": @(templates.count),
        @"jailbreakProfiles": @(jbProfiles),
        @"installedMethodRules": @([[[FLEXingRuleStore sharedStore] subscriptionRulesForSubscriptionID:
                                    FLEXingPackMethodSubscriptionID(pack[@"id"] ?: @"")] count]),
    };
}

// ── 规则物化与同步 ──

- (NSArray<FLEXingRule *> *)_materializedMethodRulesForPack:(NSDictionary *)pack entry:(NSDictionary *)entry {
    NSMutableArray<FLEXingRule *> *rules = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *d in pack[@"methodRules"] ?: @[]) {
        FLEXingRule *r = [FLEXingRule fromDictionary:d];
        if (!r || r.bundleIdentifier.length == 0) continue;
        NSString *key = [r deduplicationKey];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [rules addObject:r];
    }
    NSDictionary *jb = [pack[@"jailbreak"] isKindOfClass:NSDictionary.class] ? pack[@"jailbreak"] : @{};
    NSArray *templates = [jb[@"methodTemplates"] isKindOfClass:NSArray.class] ? jb[@"methodTemplates"] : @[];
    NSDictionary *bindings = [entry[@"jailbreakBindings"] isKindOfClass:NSDictionary.class] ? entry[@"jailbreakBindings"] : @{};
    for (NSString *bundle in bindings) {
        if (![bindings[bundle] boolValue] || !FLEXingPackValidBundleID(bundle)) continue;
        for (NSDictionary *td in templates) {
            if (![td isKindOfClass:NSDictionary.class]) continue;
            NSMutableDictionary *md = [td mutableCopy];
            md[@"bundleIdentifier"] = bundle;
            FLEXingRule *r = [FLEXingRule fromDictionary:md];
            if (!r || [r validationError] != nil || FLEXingRuleActionIsSuperseded(r.action)) continue;
            NSString *key = [r deduplicationKey];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [rules addObject:r];
        }
    }
    return rules;
}

- (NSDictionary<NSString *, NSNumber *> *)_enabledByBundleForPack:(NSDictionary *)pack entry:(NSDictionary *)entry {
    BOOL globalEnabled = [entry[@"enabled"] boolValue];
    NSDictionary *overrides = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? entry[@"bundleOverrides"] : @{};
    NSMutableDictionary<NSString *, NSNumber *> *map = [NSMutableDictionary dictionary];
    for (NSString *b in [FLEXingPackManager _computeTargetBundlesForPack:pack entry:entry]) {
        NSNumber *ov = overrides[b];
        map[b] = ov ?: @(globalEnabled);
    }
    return map;
}

- (BOOL)_syncAllRulesForPack:(NSDictionary *)pack entry:(NSMutableDictionary *)entry error:(NSError **)outError {
    NSString *pid = pack[@"id"];
    NSString *subID = FLEXingPackMethodSubscriptionID(pid);
    BOOL globalEnabled = [entry[@"enabled"] boolValue];
    NSDictionary *enabledByBundle = [self _enabledByBundleForPack:pack entry:entry];

    NSArray<FLEXingRule *> *desiredMethods = [self _materializedMethodRulesForPack:pack entry:entry];

    // 检测用户是否在规则列表里手动删掉了上次同步的某条包方法规则：记住其去重键，避免重装时又补回来。
    NSArray<FLEXingRule *> *currentPackRules = [[FLEXingRuleStore sharedStore] subscriptionRulesForSubscriptionID:subID];
    NSMutableSet<NSString *> *liveKeys = [NSMutableSet set];
    for (FLEXingRule *r in currentPackRules) [liveKeys addObject:[r deduplicationKey]];
    NSMutableArray<NSString *> *removedKeys = [NSMutableArray arrayWithArray:entry[@"removedMethodKeys"] ?: @[]];
    NSMutableSet<NSString *> *removedSet = [NSMutableSet setWithArray:removedKeys];
    NSMutableSet<NSString *> *desiredKeysSet = [NSMutableSet set];
    for (FLEXingRule *r in desiredMethods) [desiredKeysSet addObject:[r deduplicationKey]];
    for (NSString *oldKey in entry[@"methodDedupeKeys"] ?: @[]) {
        if (![liveKeys containsObject:oldKey] && [desiredKeysSet containsObject:oldKey] && ![removedSet containsObject:oldKey]) {
            [removedSet addObject:oldKey];
            [removedKeys addObject:oldKey];
            if (removedKeys.count >= 5000) break;
        }
    }

    NSError *methodErr = nil;
    NSDictionary *mres = [[FLEXingRuleStore sharedStore] replacePackRules:desiredMethods
                                                     packSubscriptionID:subID
                                                       subscriptionName:pack[@"title"]
                                                         enabledByBundle:enabledByBundle
                                                              deletedKeys:removedKeys
                                                                    error:&methodErr];
    if (![mres[@"ok"] boolValue]) {
        if (outError) *outError = methodErr ?: FLEXingPackError(20, @"写入扩展包方法规则失败。");
        return NO;
    }
    NSMutableArray *writtenMethodKeys = [NSMutableArray array];
    for (FLEXingRule *r in desiredMethods) {
        if (![removedSet containsObject:[r deduplicationKey]] && ![writtenMethodKeys containsObject:[r deduplicationKey]]) {
            [writtenMethodKeys addObject:[r deduplicationKey]];
        }
    }
    entry[@"methodDedupeKeys"] = writtenMethodKeys;
    entry[@"removedMethodKeys"] = removedKeys;

    // 网络规则：写入 source=local，严格按 owned UUID 归属；与用户本地同键冲突自动跳过。
    FLEXingNetworkRuleStore *netStore = [FLEXingNetworkRuleStore sharedStore];
    NSMutableArray<FLEXingNetworkRule *> *incomingNet = [NSMutableArray array];
    for (NSDictionary *nd in pack[@"networkRules"] ?: @[]) {
        FLEXingNetworkRule *r = [FLEXingNetworkRule fromDictionary:nd];
        if (!r) continue;
        NSString *scope = FLEXingPackTrimmedString(r.appScope) ?: @"";
        NSNumber *bVal = scope.length > 0 && ![scope isEqualToString:@"*"] ? enabledByBundle[scope] : nil;
        r.enabled = bVal ? bVal.boolValue : globalEnabled;
        r.source = @"local";
        r.subscriptionID = nil;
        r.subscriptionName = nil;
        [incomingNet addObject:r];
    }
    NSArray *ownedUUIDs = [entry[@"networkRuleUUIDs"] isKindOfClass:NSArray.class] ? entry[@"networkRuleUUIDs"] : @[];
    NSError *netErr = nil;
    // 全量同步（安装/升级/绑定）时先撤下本包上一轮拥有的全部网络规则再写入当前清单：
    // 同一事务一次落盘，且升级缩减规则时不会把旧 UUID 遗留在本地规则表里继续拦截。
    NSDictionary *nres = [netStore applyPackRules:incomingNet
                                      ownedUUIDs:ownedUUIDs
                                     removedUUIDs:ownedUUIDs
                            preferIncomingEnabled:YES
                                            error:&netErr];
    if (![nres[@"ok"] boolValue]) {
        if (outError) *outError = netErr ?: FLEXingPackError(21, @"写入扩展包网络规则失败。");
        return NO;
    }
    entry[@"networkRuleUUIDs"] = [nres[@"activeUUIDs"] isKindOfClass:NSArray.class] ? nres[@"activeUUIDs"] : @[];
    return YES;
}

// 轻量开关：不重写规则内容，只按目标启停状态改本包已有规则的 enabled。
- (BOOL)_applyEnabledOnlyForEntry:(NSMutableDictionary *)entry packID:(NSString *)pid error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *pack = [self _packFromDiskForID:pid error:outError];
    if (!pack) { [self.lock unlock]; return NO; }
    BOOL globalEnabled = [entry[@"enabled"] boolValue];
    NSDictionary *enabledByBundle = [self _enabledByBundleForPack:pack entry:entry];

    FLEXingRuleStore *rs = [FLEXingRuleStore sharedStore];
    NSArray<FLEXingRule *> *packRules = [rs subscriptionRulesForSubscriptionID:FLEXingPackMethodSubscriptionID(pid)];
    NSMutableArray<NSString *> *enableIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *disableIDs = [NSMutableArray array];
    for (FLEXingRule *r in packRules) {
        NSNumber *target = enabledByBundle[r.bundleIdentifier];
        BOOL enabled = target ? target.boolValue : globalEnabled;
        if (r.ruleUUID.length == 0 || r.enabled == enabled) continue;
        if (enabled) [enableIDs addObject:r.ruleUUID];
        else [disableIDs addObject:r.ruleUUID];
    }
    if (enableIDs.count > 0 || disableIDs.count > 0) {
        [rs applyEnabledRuleIDs:enableIDs disabledRuleIDs:disableIDs];
        [rs schedulePersistAfter:0];
    }

    FLEXingNetworkRuleStore *netStore = [FLEXingNetworkRuleStore sharedStore];
    NSArray *owned = [entry[@"networkRuleUUIDs"] isKindOfClass:NSArray.class] ? entry[@"networkRuleUUIDs"] : @[];
    BOOL netOK = [netStore applyPackEnabledByBundle:enabledByBundle globalEnabled:globalEnabled ownedUUIDs:owned error:outError];
    [self.lock unlock];
    return netOK;
}

- (void)_broadcastChange {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)FLEXingPacksChangedNotification,
                                         NULL, NULL, true);
    [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingPackManagerDidChangeNotification object:self];
}

- (void)_handleExternalPackChange {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [self.lock lock];
        [self.knowledgeCache removeAllObjects];
        [self.packCache removeAllObjects];
        self.cachedIndex = nil;
        [self.lock unlock];
        [FLEXingPackRuntime reload];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:FLEXingPackManagerDidChangeNotification object:self];
        });
    });
}

// ── 安装 / 升级 / 卸载 / 启停 / 绑定 ──

- (nullable NSString *)installPackData:(NSData *)data
                      enableImmediately:(BOOL)enableImmediately
                                  error:(NSError **)outError {
    NSError *parseErr = nil;
    NSDictionary *pack = [FLEXingPackManager parsePackData:data error:&parseErr];
    if (!pack) {
        if (outError) *outError = parseErr;
        return nil;
    }
    NSString *pid = pack[@"id"];

    [self.lock lock];
    NSData *canonicalJSON = [NSJSONSerialization dataWithJSONObject:pack options:NSJSONWritingWithoutEscapingSlashes error:&parseErr];
    NSData *gz = canonicalJSON ? FLEXingPackGzipCompress(canonicalJSON) : nil;
    if (!gz) {
        [self.lock unlock];
        if (outError) *outError = parseErr ?: FLEXingPackError(22, @"扩展包序列化或 gzip 压缩失败。");
        return nil;
    }
    NSArray<NSString *> *payloadCandidates = FLEXingPackPathCandidatesForFileName(FLEXingPackPayloadFileName(pid));
    if (!FLEXingPackWriteToCandidates(gz, payloadCandidates, &parseErr)) {
        [self.lock unlock];
        if (outError) *outError = parseErr ?: FLEXingPackError(23, @"写入扩展包内容文件失败。");
        return nil;
    }

    NSMutableDictionary *indexPacks = [self _mutableIndexFromDiskLocked];
    NSDictionary *oldEntry = [indexPacks[pid] isKindOfClass:NSDictionary.class] ? indexPacks[pid] : nil;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"version", @"title", @"summary", @"category", @"author"]) entry[k] = pack[k];
    entry[@"id"] = pid;
    entry[@"enabled"] = oldEntry ? @([oldEntry[@"enabled"] boolValue]) : @(enableImmediately);
    entry[@"bundleOverrides"] = [oldEntry[@"bundleOverrides"] isKindOfClass:NSDictionary.class]
        ? [oldEntry[@"bundleOverrides"] mutableCopy] : [NSMutableDictionary dictionary];
    entry[@"installedAt"] = oldEntry[@"installedAt"] ?: @(now);
    entry[@"updatedAt"] = @(now);
    entry[@"networkRuleUUIDs"] = [oldEntry[@"networkRuleUUIDs"] isKindOfClass:NSArray.class] ? oldEntry[@"networkRuleUUIDs"] : @[];
    entry[@"methodDedupeKeys"] = [oldEntry[@"methodDedupeKeys"] isKindOfClass:NSArray.class] ? oldEntry[@"methodDedupeKeys"] : @[];
    entry[@"removedMethodKeys"] = [oldEntry[@"removedMethodKeys"] isKindOfClass:NSArray.class] ? oldEntry[@"removedMethodKeys"] : @[];

    // 越狱绑定：新安装预置 autoBundles；升级保留用户已绑定集合（新包新增的 autoBundles 只在用户未手动解绑过时追加由用户决定，这里只保留已有绑定 + 新增包未覆盖项）。
    NSMutableDictionary *bindings = [oldEntry[@"jailbreakBindings"] isKindOfClass:NSDictionary.class]
        ? [oldEntry[@"jailbreakBindings"] mutableCopy] : [NSMutableDictionary dictionary];
    if (!oldEntry) {
        for (NSString *b in pack[@"jailbreak"][@"autoBundles"] ?: @[]) {
            if (FLEXingPackValidBundleID(b)) bindings[b] = @YES;
        }
    }
    entry[@"jailbreakBindings"] = bindings;

    if (![self _syncAllRulesForPack:pack entry:entry error:&parseErr]) {
        [self.lock unlock];
        if (outError) *outError = parseErr;
        return nil;
    }
    entry[@"stats"] = [self _statsForPack:pack entry:entry];
    indexPacks[pid] = entry;
    if (![self _persistIndexLocked:indexPacks error:&parseErr]) {
        [self.lock unlock];
        if (outError) *outError = parseErr;
        return nil;
    }
    [self.lock unlock];
    [self _broadcastChange];
    return pid;
}

- (BOOL)setPackEnabled:(BOOL)enabled forPackID:(NSString *)packID error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSMutableDictionary *packs = [idx[@"packs"] mutableCopy];
    NSDictionary *oldEntry = [packs[packID] isKindOfClass:NSDictionary.class] ? packs[packID] : nil;
    if (!oldEntry) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(24, @"扩展包未安装。");
        return NO;
    }
    NSMutableDictionary *entry = [oldEntry mutableCopy];
    entry[@"enabled"] = @(enabled);
    entry[@"bundleOverrides"] = [NSMutableDictionary dictionary]; // 总开关即最终状态
    entry[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    BOOL ok = [self _applyEnabledOnlyForEntry:entry packID:packID error:outError];
    if (ok) {
        packs[packID] = entry;
        ok = [self _persistIndexLocked:packs error:outError];
    }
    [self.lock unlock];
    if (ok) [self _broadcastChange];
    return ok;
}

- (BOOL)setPackEnabled:(BOOL)enabled forBundleID:(NSString *)bundleID packID:(NSString *)packID error:(NSError **)outError {
    if (!FLEXingPackValidBundleID(bundleID)) {
        if (outError) *outError = FLEXingPackError(25, @"Bundle ID 不合法。");
        return NO;
    }
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSMutableDictionary *packs = [idx[@"packs"] mutableCopy];
    NSDictionary *oldEntry = [packs[packID] isKindOfClass:NSDictionary.class] ? packs[packID] : nil;
    if (!oldEntry) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(24, @"扩展包未安装。");
        return NO;
    }
    NSMutableDictionary *entry = [oldEntry mutableCopy];
    NSMutableDictionary *overrides = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class]
        ? [entry[@"bundleOverrides"] mutableCopy] : [NSMutableDictionary dictionary];
    overrides[bundleID] = @(enabled);
    entry[@"bundleOverrides"] = overrides;
    entry[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    BOOL ok = [self _applyEnabledOnlyForEntry:entry packID:packID error:outError];
    if (ok) {
        packs[packID] = entry;
        ok = [self _persistIndexLocked:packs error:outError];
    }
    [self.lock unlock];
    if (ok) [self _broadcastChange];
    return ok;
}

- (BOOL)clearBundleOverrideForPackID:(NSString *)packID bundleID:(NSString *)bundleID error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSMutableDictionary *packs = [idx[@"packs"] mutableCopy];
    NSDictionary *oldEntry = [packs[packID] isKindOfClass:NSDictionary.class] ? packs[packID] : nil;
    if (!oldEntry) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(24, @"扩展包未安装。");
        return NO;
    }
    NSMutableDictionary *entry = [oldEntry mutableCopy];
    NSMutableDictionary *overrides = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class]
        ? [entry[@"bundleOverrides"] mutableCopy] : [NSMutableDictionary dictionary];
    [overrides removeObjectForKey:bundleID];
    entry[@"bundleOverrides"] = overrides;
    entry[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    BOOL ok = [self _applyEnabledOnlyForEntry:entry packID:packID error:outError];
    if (ok) {
        packs[packID] = entry;
        ok = [self _persistIndexLocked:packs error:outError];
    }
    [self.lock unlock];
    if (ok) [self _broadcastChange];
    return ok;
}

- (BOOL)bindJailbreakPackToBundles:(NSArray<NSString *> *)bundleIDs
                           packID:(NSString *)packID
                             error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSMutableDictionary *packs = [idx[@"packs"] mutableCopy];
    NSDictionary *oldEntry = [packs[packID] isKindOfClass:NSDictionary.class] ? packs[packID] : nil;
    NSDictionary *pack = [self _packFromDiskForID:packID error:outError];
    if (!oldEntry || !pack) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(24, @"扩展包未安装或内容读取失败。");
        return NO;
    }
    NSArray *templates = pack[@"jailbreak"][@"methodTemplates"];
    if (![templates isKindOfClass:NSArray.class] || templates.count == 0) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(26, @"该扩展包没有可绑定的越狱规则模板（jailbreak.methodTemplates）。");
        return NO;
    }
    NSMutableDictionary *entry = [oldEntry mutableCopy];
    NSMutableDictionary *bindings = [entry[@"jailbreakBindings"] isKindOfClass:NSDictionary.class]
        ? [entry[@"jailbreakBindings"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *overrides = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class]
        ? [entry[@"bundleOverrides"] mutableCopy] : [NSMutableDictionary dictionary];
    for (id item in bundleIDs) {
        NSString *b = FLEXingPackTrimmedString(item);
        if (!b || !FLEXingPackValidBundleID(b)) continue;
        bindings[b] = @YES;
        overrides[b] = @YES; // 用户显式绑定某个 App → 该 App 立即生效
    }
    entry[@"jailbreakBindings"] = bindings;
    entry[@"bundleOverrides"] = overrides;
    entry[@"enabled"] = @YES; // 绑定时同步开启包总开关；未覆盖的其它 App 没有绑定不会生成模板规则
    entry[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    if (![self _syncAllRulesForPack:pack entry:entry error:outError]) {
        [self.lock unlock];
        return NO;
    }
    entry[@"stats"] = [self _statsForPack:pack entry:entry];
    packs[packID] = entry;
    BOOL ok = [self _persistIndexLocked:packs error:outError];
    [self.lock unlock];
    if (ok) [self _broadcastChange];
    return ok;
}

- (BOOL)unbindJailbreakPackFromBundles:(NSArray<NSString *> *)bundleIDs
                               packID:(NSString *)packID
                                 error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSMutableDictionary *packs = [idx[@"packs"] mutableCopy];
    NSDictionary *oldEntry = [packs[packID] isKindOfClass:NSDictionary.class] ? packs[packID] : nil;
    NSDictionary *pack = [self _packFromDiskForID:packID error:outError];
    if (!oldEntry || !pack) {
        [self.lock unlock];
        if (outError) *outError = FLEXingPackError(24, @"扩展包未安装或内容读取失败。");
        return NO;
    }
    NSMutableDictionary *entry = [oldEntry mutableCopy];
    NSMutableDictionary *bindings = [entry[@"jailbreakBindings"] isKindOfClass:NSDictionary.class]
        ? [entry[@"jailbreakBindings"] mutableCopy] : [NSMutableDictionary dictionary];
    for (id item in bundleIDs) {
        NSString *b = FLEXingPackTrimmedString(item);
        if (b) [bindings removeObjectForKey:b];
    }
    entry[@"jailbreakBindings"] = bindings;
    entry[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
    if (![self _syncAllRulesForPack:pack entry:entry error:outError]) {
        [self.lock unlock];
        return NO;
    }
    entry[@"stats"] = [self _statsForPack:pack entry:entry];
    packs[packID] = entry;
    BOOL ok = [self _persistIndexLocked:packs error:outError];
    [self.lock unlock];
    if (ok) [self _broadcastChange];
    return ok;
}

- (BOOL)uninstallPackWithID:(NSString *)packID error:(NSError **)outError {
    if (!FLEXingPackValidPackID(packID)) return NO;
    [self.lock lock];
    NSMutableDictionary *packs = [self _mutableIndexFromDiskLocked];
    if (!packs[packID]) {
        [self.lock unlock];
        return YES;
    }
    NSString *subID = FLEXingPackMethodSubscriptionID(packID);
    NSError *err = nil;
    BOOL methodOK = [[FLEXingRuleStore sharedStore] deleteSubscriptionRulesWithID:subID error:&err];

    NSArray *owned = @[];
    id rawEntry = packs[packID];
    if ([rawEntry isKindOfClass:NSDictionary.class] && [rawEntry[@"networkRuleUUIDs"] isKindOfClass:NSArray.class]) {
        owned = rawEntry[@"networkRuleUUIDs"];
    }
    NSDictionary *nres = [[FLEXingNetworkRuleStore sharedStore] applyPackRules:@[]
                                                                    ownedUUIDs:owned
                                                                   removedUUIDs:owned
                                                          preferIncomingEnabled:NO
                                                                          error:&err];
    if (!methodOK || ![nres[@"ok"] boolValue]) {
        [self.lock unlock];
        if (outError) *outError = err ?: FLEXingPackError(27, @"卸载扩展包规则失败，请重试。");
        return NO;
    }

    [packs removeObjectForKey:packID];
    BOOL ok = [self _persistIndexLocked:packs error:&err];
    [self.lock unlock];
    if (!ok) {
        if (outError) *outError = err;
        return NO;
    }

    // 删除负载文件（失败不阻断卸载结果）。
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in FLEXingPackPathCandidatesForFileName(FLEXingPackPayloadFileName(packID))) {
        [fm removeItemAtPath:path error:nil];
    }
    [self.lock lock];
    [self.packCache removeObjectForKey:packID];
    [self.knowledgeCache removeAllObjects];
    self.cachedIndex = nil;
    [self.lock unlock];
    [self _broadcastChange];
    return YES;
}

- (nullable NSData *)exportDataForPackID:(NSString *)packID gzip:(BOOL)gzip error:(NSError **)outError {
    [self.lock lock];
    NSDictionary *pack = [self _packFromDiskForID:packID error:outError];
    [self.lock unlock];
    if (!pack) return nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:pack options:(NSJSONWritingPrettyPrinted | NSJSONWritingWithoutEscapingSlashes) error:outError];
    if (!json || !gzip) return json;
    return FLEXingPackGzipCompress(json);
}

- (NSArray<NSDictionary<NSString *, id> *> *)builtInPacks {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *sub = [[NSBundle mainBundle] pathForResource:@"SmartPacks" ofType:nil];
    if (sub.length > 0) [dirs addObject:sub];
    NSString *resPath = [[NSBundle mainBundle] resourcePath];
    if (resPath.length > 0) [dirs addObject:resPath];

    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seenIDs = [NSMutableSet set];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in dirs) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *file in [files sortedArrayUsingSelector:@selector(compare:)]) {
            NSString *lower = file.lowercaseString;
            if (![lower hasSuffix:@".fxpack"] && ![lower hasSuffix:@".fxpack.gz"] && ![lower hasSuffix:@".fxpack.json"]) continue;
            NSString *path = [dir stringByAppendingPathComponent:file];
            NSData *data = [NSData dataWithContentsOfFile:path];
            NSDictionary *pack = data ? [FLEXingPackManager parsePackData:data error:nil] : nil;
            if (!pack || [seenIDs containsObject:pack[@"id"]]) continue;
            [seenIDs addObject:pack[@"id"]];
            [result addObject:@{@"path": path, @"pack": pack}];
        }
    }
    return result;
}

// ── 画像查询实现（按 bundle 缓存） ──

/// bundleID 在 iOS 中区分大小写，但第三方包/旧构建可能写入全小写或大小写脏键。
/// 统一生成候选键顺序：原始大小写精确键 → 全小写兼容键 →（可选）"*" 通配键 → 忽略大小写匹配键。
static NSArray<NSString *> *FLEXingPackBundleLookupKeys(NSDictionary *map, NSString *bundleID, BOOL includeWildcard) {
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithCapacity:4];
    if (![map isKindOfClass:NSDictionary.class] || bundleID.length == 0) return keys;
    NSMutableArray<NSString *> *head = [NSMutableArray arrayWithObjects:bundleID, bundleID.lowercaseString, nil];
    if (includeWildcard) [head addObject:@"*"];
    for (NSString *k in head) {
        if (![keys containsObject:k]) [keys addObject:k];
    }
    for (NSString *k in map) {
        if ([k isKindOfClass:NSString.class] && [k caseInsensitiveCompare:bundleID] == NSOrderedSame && ![keys containsObject:k]) {
            [keys addObject:k];
        }
    }
    return keys;
}

// 内置识别情报基线：解析编译进二进制的内置整合包，始终作为 intelligence / knowledge 的底层来源。
// 与扩展包安装状态、总开关和按 App 覆盖完全解耦——ADS 与智能识别中心永远能读到基线情报；
// 包内规则落盘、越狱画像与路径隐藏仍只由已安装且生效的扩展包驱动（见 _jailbreakPathProfileForBundle:）。
- (nullable NSDictionary *)_builtInBaselinePack {
    [self.lock lock];
    if (self.builtInBaselineLoaded) {
        NSDictionary *cached = self.cachedBuiltInBaselinePack;
        [self.lock unlock];
        return cached;
    }
    NSDictionary *parsed = nil;
    @try {
        NSData *gz = kFLEXingBuiltInPackBase64.length > 0
            ? [[NSData alloc] initWithBase64EncodedString:kFLEXingBuiltInPackBase64 options:0] : nil;
        if (gz.length > 0) parsed = [FLEXingPackManager parsePackData:gz error:nil];
    } @catch (__unused NSException *e) {
        parsed = nil;
    }
    self.cachedBuiltInBaselinePack = parsed;
    self.builtInBaselineLoaded = YES;
    [self.lock unlock];
    return parsed;
}

- (NSDictionary *)_knowledgeForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @{};
    [self.lock lock];
    NSDictionary *cached = self.knowledgeCache[bundleID];
    if (cached) { [self.lock unlock]; return cached; }

    NSDictionary *idx = [self _indexLocked];
    NSDictionary *packs = idx[@"packs"] ?: @{};
    NSMutableSet *adClassSet = [NSMutableSet set];
    NSMutableSet *launchClassSet = [NSMutableSet set];
    NSMutableArray<NSString *> *adPrefixes = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *sdkByKey = [NSMutableDictionary dictionary];

    // 推理情报合并容器
    NSMutableDictionary<NSString *, NSDictionary *> *priorBySelector = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSDictionary *> *patternByID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDictionary *> *> *hintByClass = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *hintClassTypes = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *sourceTitles = [NSMutableArray array];
    BOOL hasIntel = NO;

    // 启动流程跳过模型合并容器
    NSMutableDictionary<NSString *, NSDictionary *> *lfPatternByID = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSString *> *lfRoleToOutKey = @{
        @"stageEntry": @"stages", @"adGate": @"gates",
        @"homeTransition": @"homes", @"completion": @"completions"
    };
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDictionary *> *> *lfMethodMaps = [NSMutableDictionary dictionary];
    for (NSString *outKey in lfRoleToOutKey.allValues) lfMethodMaps[outKey] = [NSMutableDictionary dictionary];
    NSMutableOrderedSet<NSString *> *lfClassSet = [NSMutableOrderedSet orderedSet];
    NSInteger lfWindowSeconds = 12;
    NSInteger lfMaxStageSkips = 8;
    BOOL hasLaunchFlow = NO;
    BOOL hasActionableBundleProfile = NO;

    // 先收集要合并的包：内置识别情报基线始终参与（不依赖安装/开关）；已安装且对当前 App
    // 生效的扩展包再叠加。若同 ID 内置包已安装并生效，用已安装版本替代基线，避免旧基线条目
    // 把新版本已删掉的线索复活。
    NSMutableArray<NSDictionary *> *activePacks = [NSMutableArray array];
    BOOL hasActiveBuiltInPack = NO;
    for (NSString *pid in packs) {
        NSDictionary *entry = packs[pid];
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSNumber *ov = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? entry[@"bundleOverrides"][bundleID] : nil;
        BOOL active = ov ? ov.boolValue : [entry[@"enabled"] boolValue];
        if (!active) continue;
        NSDictionary *installed = [self _packFromDiskForID:pid error:nil];
        if (![installed isKindOfClass:NSDictionary.class]) continue;
        if ([pid isEqualToString:FLEXING_BUILTIN_PACK_ID]) hasActiveBuiltInPack = YES;
        [activePacks addObject:installed];
    }
    if (!hasActiveBuiltInPack) {
        NSDictionary *baseline = [self _builtInBaselinePack];
        if (baseline) [activePacks insertObject:baseline atIndex:0];
    }

    for (NSDictionary *pack in activePacks) {
        NSString *pid = [pack[@"id"] isKindOfClass:NSString.class] ? pack[@"id"] : @"";

        // ── 合并识别推理情报（intelligence）──
        NSDictionary *intel = [pack[@"intelligence"] isKindOfClass:NSDictionary.class] ? pack[@"intelligence"] : nil;
        if (intel.count > 0) {
            hasIntel = YES;
            NSString *ptitle = pack[@"title"] ?: pid;
            if (![sourceTitles containsObject:ptitle]) [sourceTitles addObject:ptitle];

            NSDictionary *rawPriors = [intel[@"selectorPriors"] isKindOfClass:NSDictionary.class] ? intel[@"selectorPriors"] : @{};
            for (NSString *sel in rawPriors) {
                NSDictionary *row = rawPriors[sel];
                NSDictionary *old = priorBySelector[sel];
                if (!old || [row[@"score"] integerValue] > [old[@"score"] integerValue]) {
                    priorBySelector[sel] = row;
                }
            }
            for (NSDictionary *pat in intel[@"methodPatterns"] ?: @[]) {
                NSString *patID = pat[@"id"];
                NSDictionary *old = patID.length > 0 ? patternByID[patID] : nil;
                if (patID.length > 0 && (!old || [pat[@"score"] integerValue] > [old[@"score"] integerValue])) {
                    patternByID[patID] = pat;
                }
            }
            NSDictionary *rawHints = [intel[@"bundleHints"] isKindOfClass:NSDictionary.class] ? intel[@"bundleHints"] : @{};
            NSArray<NSString *> *hintKeys = FLEXingPackBundleLookupKeys(rawHints, bundleID, YES);
            for (NSString *hintKey in hintKeys) {
                NSDictionary *hb = [rawHints[hintKey] isKindOfClass:NSDictionary.class] ? rawHints[hintKey] : nil;
                if (!hb) continue;
                for (NSArray *r in hb[@"m"] ?: @[]) {
                    if (![r isKindOfClass:NSArray.class] || r.count < 7) continue;
                    NSString *cls = r[0];
                    NSString *sel = r[1];
                    NSMutableDictionary *clsMethods = hintByClass[cls];
                    if (!clsMethods) {
                        clsMethods = [NSMutableDictionary dictionary];
                        hintByClass[cls] = clsMethods;
                    }
                    NSString *mkey = [NSString stringWithFormat:@"%d|%@", [r[2] boolValue] ? 1 : 0, sel];
                    NSDictionary *old = clsMethods[mkey];
                    NSInteger weight = [r[6] integerValue];
                    if (!old || weight > [old[@"weight"] integerValue]) {
                        NSMutableDictionary *md = [NSMutableDictionary dictionaryWithDictionary:@{
                            @"className": cls, @"selector": sel, @"isClassMethod": @([r[2] boolValue]),
                            @"action": r[3], @"valueType": r[4], @"weight": @(weight), @"source": r[7] ?: @"情报",
                        }];
                        if ([r[5] isKindOfClass:NSString.class]) md[@"value"] = r[5];
                        clsMethods[mkey] = md;
                    }
                }
                NSDictionary *rawC = [hb[@"c"] isKindOfClass:NSDictionary.class] ? hb[@"c"] : @{};
                // 精确命中本 App（非 "*" 通配）且标注为开屏广告类型（FLEXingAdTypeLaunch = 1）的类，
                // 并入开屏类画像，供 LaunchFlowSkipper / LaunchAdTerminator 识别自研开屏封装类。
                BOOL exactHintKey = ![hintKey isEqualToString:@"*"] && [hintKey caseInsensitiveCompare:bundleID] == NSOrderedSame;
                for (NSString *cls in rawC) {
                    NSNumber *t = rawC[cls];
                    if (![cls isKindOfClass:NSString.class]) continue;
                    if (!hintClassTypes[cls] || t.integerValue > hintClassTypes[cls].integerValue) {
                        hintClassTypes[cls] = t;
                    }
                    if (exactHintKey && t.integerValue == 1 && cls.length >= 2) {
                        [launchClassSet addObject:cls];
                    }
                }
            }

            // ── 合并启动流程跳过模型（intelligence.launchFlow）──
            NSDictionary *lf = [intel[@"launchFlow"] isKindOfClass:NSDictionary.class] ? intel[@"launchFlow"] : nil;
            if (lf.count > 0) {
                hasLaunchFlow = YES;
                NSInteger ws = [lf[@"windowSeconds"] respondsToSelector:@selector(integerValue)] ? [lf[@"windowSeconds"] integerValue] : 12;
                NSInteger ms = [lf[@"maxStageSkips"] respondsToSelector:@selector(integerValue)] ? [lf[@"maxStageSkips"] integerValue] : 8;
                if (ws >= 4 && ws <= 30 && ws > lfWindowSeconds) lfWindowSeconds = ws;
                if (ms >= 1 && ms <= 20 && ms > lfMaxStageSkips) lfMaxStageSkips = ms;

                for (NSDictionary *pat in lf[@"patterns"] ?: @[]) {
                    NSString *patID = [pat[@"id"] isKindOfClass:NSString.class] ? pat[@"id"] : nil;
                    if (patID.length == 0) continue;
                    NSDictionary *old = lfPatternByID[patID];
                    if (!old || [pat[@"score"] integerValue] > [old[@"score"] integerValue]) {
                        lfPatternByID[patID] = pat;
                    }
                }

                NSDictionary *rawProfiles = [lf[@"bundleProfiles"] isKindOfClass:NSDictionary.class] ? lf[@"bundleProfiles"] : @{};
                NSArray<NSString *> *profKeys = FLEXingPackBundleLookupKeys(rawProfiles, bundleID, NO);
                for (NSString *profKey in profKeys) {
                NSDictionary *prof = [rawProfiles[profKey] isKindOfClass:NSDictionary.class] ? rawProfiles[profKey] : nil;
                if (prof) {
                    for (NSString *cls in prof[@"classes"] ?: @[]) {
                        if ([cls isKindOfClass:NSString.class] && cls.length >= 2) [lfClassSet addObject:cls];
                    }
                    for (NSString *srcKey in @[@"stages", @"gates", @"homes", @"completions"]) {
                        NSMutableDictionary *map = lfMethodMaps[srcKey];
                        for (NSArray *row in prof[srcKey] ?: @[]) {
                            if (![row isKindOfClass:NSArray.class] || row.count < 4) continue;
                            NSString *cls = row[0], *sel = row[1];
                            BOOL isCM = [row[2] boolValue];
                            NSInteger weight = [row[3] integerValue];
                            NSString *mkey = [NSString stringWithFormat:@"%d|%@|%@", isCM ? 1 : 0, cls, sel];
                            NSDictionary *old = map[mkey];
                            if (!old || weight > [old[@"weight"] integerValue]) {
                                map[mkey] = @{
                                    @"className": cls, @"selector": sel, @"isClassMethod": @(isCM),
                                    @"weight": @(weight), @"source": @"bundleProfile"
                                };
                            }
                            if ([srcKey isEqualToString:@"stages"] || [srcKey isEqualToString:@"gates"]) {
                                hasActionableBundleProfile = YES;
                            }
                        }
                    }
                }
                }
            }
        }

        NSDictionary *k = [pack[@"knowledge"] isKindOfClass:NSDictionary.class] ? pack[@"knowledge"] : nil;
        if (!k) continue;
        for (NSString *mapKey in @[@"adClasses", @"launchClasses", @"adPrefixes"]) {
            id mapObj = k[mapKey];
            if (![mapObj isKindOfClass:NSDictionary.class]) continue;
            NSArray *bundleItems = ((NSDictionary *)mapObj)[bundleID];
            if (![bundleItems isKindOfClass:NSArray.class]) bundleItems = ((NSDictionary *)mapObj)[bundleID.lowercaseString];
            NSArray *wildItems = ((NSDictionary *)mapObj)[@"*"];
            if ([bundleItems isKindOfClass:NSArray.class]) {
                if ([mapKey isEqualToString:@"adClasses"]) [adClassSet addObjectsFromArray:bundleItems];
                else if ([mapKey isEqualToString:@"launchClasses"]) [launchClassSet addObjectsFromArray:bundleItems];
                else [adPrefixes addObjectsFromArray:bundleItems];
            }
            if ([wildItems isKindOfClass:NSArray.class]) {
                if ([mapKey isEqualToString:@"adClasses"]) [adClassSet addObjectsFromArray:wildItems];
                else if ([mapKey isEqualToString:@"launchClasses"]) [launchClassSet addObjectsFromArray:wildItems];
                else [adPrefixes addObjectsFromArray:wildItems];
            }
        }
        for (NSDictionary *g in k[@"adSDKs"] ?: @[]) {
            NSString *name = g[@"name"];
            if (name.length == 0) continue;
            NSMutableDictionary *merged = sdkByKey[name.lowercaseString];
            if (!merged) {
                merged = [NSMutableDictionary dictionary];
                merged[@"name"] = name;
                merged[@"sdkKey"] = g[@"sdkKey"] ?: FLEXingPackSlug(name);
                merged[@"prefixes"] = [NSMutableOrderedSet orderedSet];
                merged[@"classes"] = [NSMutableOrderedSet orderedSet];
                merged[@"frameworkHints"] = [NSMutableOrderedSet orderedSet];
                sdkByKey[name.lowercaseString] = merged;
            }
            [(NSMutableOrderedSet *)merged[@"prefixes"] addObjectsFromArray:g[@"prefixes"] ?: @[]];
            [(NSMutableOrderedSet *)merged[@"classes"] addObjectsFromArray:g[@"classes"] ?: @[]];
            [(NSMutableOrderedSet *)merged[@"frameworkHints"] addObjectsFromArray:g[@"frameworkHints"] ?: @[]];
        }
    }

    NSMutableArray *sdkGroups = [NSMutableArray arrayWithCapacity:sdkByKey.count];
    for (NSString *key in [sdkByKey allKeys]) {
        NSDictionary *m = sdkByKey[key];
        [sdkGroups addObject:@{
            @"sdkKey": m[@"sdkKey"] ?: key,
            @"displayName": m[@"name"],
            @"classPrefixes": [m[@"prefixes"] array],
            @"exactClasses": [m[@"classes"] array],
            @"frameworkHints": [m[@"frameworkHints"] array],
        }];
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:@{
        @"adClassSet": [adClassSet copy],
        @"adClasses": adClassSet.allObjects ?: @[],
        @"adPrefixes": adPrefixes.copy ?: @[],
        @"launchClassSet": [launchClassSet copy],
        @"launchClasses": launchClassSet.allObjects ?: @[],
        @"sdkGroups": sdkGroups,
    }];
    if (hasIntel) {
        NSMutableArray *patList = [NSMutableArray arrayWithArray:patternByID.allValues];
        [patList sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
            if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"id"] compare:b[@"id"]];
        }];
        NSMutableDictionary<NSString *, NSArray *> *hintByClassArr = [NSMutableDictionary dictionaryWithCapacity:hintByClass.count];
        NSUInteger totalHints = 0;
        for (NSString *cls in hintByClass) {
            NSArray *arr = hintByClass[cls].allValues;
            hintByClassArr[cls] = arr;
            totalHints += arr.count;
        }
        NSDictionary *intelOut = @{
            @"hasIntelligence": @YES,
            @"priorBySelector": [priorBySelector copy],
            @"patterns": [patList copy],
            @"hintMethodsByClass": [hintByClassArr copy],
            @"hintClassTypes": [hintClassTypes copy],
            @"sourceTitles": [sourceTitles copy],
            @"stats": @{
                @"priorCount": @(priorBySelector.count),
                @"patternCount": @(patList.count),
                @"hintClassCount": @(hintByClass.count),
                @"hintMethodCount": @(totalHints),
            },
        };
        result[@"intelligence"] = intelOut;
    }
    if (hasLaunchFlow) {
        NSMutableArray *lfPatterns = [NSMutableArray arrayWithArray:lfPatternByID.allValues];
        [lfPatterns sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSInteger sa = [a[@"score"] integerValue], sb = [b[@"score"] integerValue];
            if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"id"] compare:b[@"id"]];
        }];
        NSMutableDictionary *lfMethodsOut = [NSMutableDictionary dictionary];
        for (NSString *outKey in lfMethodMaps) {
            NSMutableArray *vals = [NSMutableArray arrayWithArray:lfMethodMaps[outKey].allValues];
            [vals sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                NSInteger wa = [a[@"weight"] integerValue], wb = [b[@"weight"] integerValue];
                if (wa != wb) return wa > wb ? NSOrderedAscending : NSOrderedDescending;
                NSComparisonResult c = [a[@"className"] compare:b[@"className"]];
                if (c != NSOrderedSame) return c;
                return [a[@"selector"] compare:b[@"selector"]];
            }];
            lfMethodsOut[outKey] = vals;
        }
        result[@"launchFlow"] = @{
            @"hasLaunchFlow": @YES,
            @"hasBundleProfile": @(hasActionableBundleProfile),
            @"windowSeconds": @(lfWindowSeconds),
            @"maxStageSkips": @(lfMaxStageSkips),
            @"patterns": lfPatterns,
            @"stages": lfMethodsOut[@"stages"] ?: @[],
            @"gates": lfMethodsOut[@"gates"] ?: @[],
            @"homes": lfMethodsOut[@"homes"] ?: @[],
            @"completions": lfMethodsOut[@"completions"] ?: @[],
            @"classes": [lfClassSet.array copy],
        };
    }
    self.knowledgeCache[bundleID] = [result copy];
    [self.lock unlock];
    return result;
}

// ── 越狱 C 路径画像（供 FLEXingPackRuntime 查询） ──

- (NSDictionary *)_jailbreakPathProfileForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return @{@"paths": @[], @"enabled": @NO};
    [self.lock lock];
    NSDictionary *idx = [self _indexLocked];
    NSDictionary *packs = idx[@"packs"] ?: @{};
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
    BOOL cEnabled = NO;

    for (NSString *pid in packs) {
        NSDictionary *entry = packs[pid];
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSNumber *ov = [entry[@"bundleOverrides"] isKindOfClass:NSDictionary.class] ? entry[@"bundleOverrides"][bundleID] : nil;
        BOOL active = ov ? ov.boolValue : [entry[@"enabled"] boolValue];
        if (!active) continue;

        NSDictionary *pack = [self _packFromDiskForID:pid error:nil];
        NSDictionary *jb = [pack[@"jailbreak"] isKindOfClass:NSDictionary.class] ? pack[@"jailbreak"] : nil;
        if (!jb) continue;

        NSDictionary *profile = [jb[@"profiles"] isKindOfClass:NSDictionary.class] ? jb[@"profiles"][bundleID] : nil;
        BOOL bound = [entry[@"jailbreakBindings"] isKindOfClass:NSDictionary.class] &&
                     [entry[@"jailbreakBindings"][bundleID] boolValue];

        if ([profile isKindOfClass:NSDictionary.class]) {
            for (NSString *p in profile[@"paths"] ?: @[]) [paths addObject:p];
            id flag = profile[@"cPathFilter"];
            if (flag == nil || [flag boolValue]) {
                if (profile[@"paths"] && [profile[@"paths"] count] > 0) cEnabled = YES;
            }
        }
        if (bound) {
            for (NSString *p in jb[@"paths"] ?: @[]) [paths addObject:p];
            if ([jb[@"paths"] count] > 0) cEnabled = YES;
        }
    }

    // 过滤过宽 token，防止误伤普通系统/沙盒文件路径。
    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    NSSet *tooBroad = [NSSet setWithArray:@[@"/var", @"/usr", @"/etc", @"/Library", @"/Applications", @"/private", @"/tmp", @"/var/jb"]];
    for (NSString *p in paths) {
        if (p.length < 5 || p.length > 300 || [tooBroad containsObject:p]) continue;
        if (![clean containsObject:p]) [clean addObject:p];
        if (clean.count >= 300) break;
    }
    [self.lock unlock];
    return @{@"paths": clean, @"enabled": @(cEnabled && clean.count > 0)};
}

@end

// ── C 查询接口（供 Patches 直接调用；纯读取、异常兜底） ──

NSArray<NSString *> *FLEXingPackAdClassesForBundle(NSString *bundleID) {
    @try {
        NSDictionary *k = [[FLEXingPackManager sharedManager] _knowledgeForBundle:bundleID ?: @""];
        return k[@"adClasses"] ?: @[];
    } @catch (__unused NSException *e) { return @[]; }
}

BOOL FLEXingPackIsKnownAdClass(NSString *bundleID, NSString *className) {
    if (className.length == 0 || bundleID.length == 0) return NO;
    @try {
        NSDictionary *k = [[FLEXingPackManager sharedManager] _knowledgeForBundle:bundleID];
        if ([k[@"adClassSet"] containsObject:className]) return YES;
        for (NSString *prefix in k[@"adPrefixes"] ?: @[]) {
            if ([className hasPrefix:prefix]) return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

NSArray<NSDictionary<NSString *, id> *> *FLEXingPackSDKGroupsForBundle(NSString *bundleID) {
    @try {
        NSDictionary *k = [[FLEXingPackManager sharedManager] _knowledgeForBundle:bundleID ?: @""];
        return k[@"sdkGroups"] ?: @[];
    } @catch (__unused NSException *e) { return @[]; }
}

NSString *FLEXingPackSDKNameForClassName(NSString *className, NSString *bundleID) {
    if (className.length == 0) return nil;
    @try {
        NSArray *groups = FLEXingPackSDKGroupsForBundle(bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier);
        NSString *wildcardBundle = bundleID.length > 0 ? bundleID : nil;
        for (NSDictionary *g in groups) {
            for (NSString *exact in g[@"exactClasses"] ?: @[]) {
                if ([className isEqualToString:exact]) return g[@"displayName"];
            }
        }
        // 精确类没命中再比前缀；包级 SDK 前缀也要按当前 bundle 生效包过滤（groups 本身已按 bundle 过滤）。
        (void)wildcardBundle;
        for (NSDictionary *g in groups) {
            for (NSString *prefix in g[@"classPrefixes"] ?: @[]) {
                if (prefix.length >= 2 && [className hasPrefix:prefix]) return g[@"displayName"];
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

NSArray<NSString *> *FLEXingPackLaunchClassesForBundle(NSString *bundleID) {
    @try {
        NSDictionary *k = [[FLEXingPackManager sharedManager] _knowledgeForBundle:bundleID ?: @""];
        return k[@"launchClasses"] ?: @[];
    } @catch (__unused NSException *e) { return @[]; }
}

BOOL FLEXingPackIsLaunchClass(NSString *bundleID, NSString *className) {
    if (className.length == 0) return NO;
    NSString *b = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    if (b.length == 0) return NO;
    @try {
        return [[[FLEXingPackManager sharedManager] _knowledgeForBundle:b][@"launchClassSet"] containsObject:className];
    } @catch (__unused NSException *e) { return NO; }
}

NSDictionary<NSString *, id> *FLEXingPackIntelligenceForBundle(NSString *bundleID) {
    NSString *b = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    if (b.length == 0) return @{};
    @try {
        NSDictionary *intel = [[FLEXingPackManager sharedManager] _knowledgeForBundle:b][@"intelligence"];
        return [intel isKindOfClass:NSDictionary.class] ? intel : @{};
    } @catch (__unused NSException *e) { return @{}; }
}

NSDictionary<NSString *, id> *FLEXingPackLaunchFlowForBundle(NSString *bundleID) {
    NSString *b = bundleID.length > 0 ? bundleID : NSBundle.mainBundle.bundleIdentifier;
    if (b.length == 0) return @{};
    @try {
        NSDictionary *lf = [[FLEXingPackManager sharedManager] _knowledgeForBundle:b][@"launchFlow"];
        return [lf isKindOfClass:NSDictionary.class] ? lf : @{};
    } @catch (__unused NSException *e) { return @{}; }
}

BOOL FLEXingPackHasLaunchFlowProfileForBundle(NSString *bundleID) {
    @try {
        return [FLEXingPackLaunchFlowForBundle(bundleID)[@"hasBundleProfile"] boolValue];
    } @catch (__unused NSException *e) { return NO; }
}

#pragma mark - 越狱 C 层路径隐藏运行时

#ifdef FLEXING_MANAGER_APP

@implementation FLEXingPackRuntime
+ (void)startForBundle:(NSString *)bundleID {}
+ (void)stop {}
+ (void)reload {}
+ (BOOL)isCPathFilterActive { return NO; }
@end

#else

// 热路径只做「一次原子指针读 + C 字符串 strstr」：不创建 NSString、不分配 ObjC 对象、不抛异常。
// 每次切换画像生成新表原子替换，旧表不立即释放（用户点击频率极低，避免并发 reader 读到已释放内存）。
typedef struct {
    int enabled;
    int count;
    char **items;
} FLEXingJBCFilterTable;

static FLEXingJBCFilterTable *gJBCFilterTable = NULL; // 通过 __atomic_* 访问
static int gJBCPathFilterActiveFlag = 0;
static NSString *gJBCBundleID = nil;
static BOOL gJBCStarted = NO;
static BOOL gJBCHooksInstalled = NO;
static NSLock *gJBCHookInstallLock = nil;

typedef int (*FLEXingStatFn)(const char *, struct stat *);
typedef int (*FLEXingAccessFn)(const char *, int);
typedef FILE *(*FLEXingFopenFn)(const char *, const char *);
typedef DIR *(*FLEXingOpendirFn)(const char *);
typedef char *(*FLEXingGetenvFn)(const char *);

static FLEXingStatFn origStatFn = NULL;
static FLEXingStatFn origLstatFn = NULL;
static FLEXingStatFn origStat64Fn = NULL;
static FLEXingStatFn origLstat64Fn = NULL;
static FLEXingAccessFn origAccessFn = NULL;
static FLEXingFopenFn origFopenFn = NULL;
static FLEXingOpendirFn origOpendirFn = NULL;
static FLEXingGetenvFn origGetenvFn = NULL;

static int FLEXingJBCShouldHidePath(const char *path) {
    if (!path || path[0] != '/') return 0;
    FLEXingJBCFilterTable *table = __atomic_load_n(&gJBCFilterTable, __ATOMIC_ACQUIRE);
    if (!table || !table->enabled || table->count <= 0) return 0;
    // 绝不隐藏 FLEXing 自身配置 / FLEX 框架路径，否则连工具自己都读不到规则和 libFLEX。
    if (strcasestr(path, "flexing") || strcasestr(path, "flexpatch") ||
        strcasestr(path, "libflex") || strcasestr(path, "flex.framework")) return 0;
    for (int i = 0; i < table->count; i++) {
        if (table->items[i] && strstr(path, table->items[i]) != NULL) return 1;
    }
    return 0;
}

static int FLEXingHookedStat(const char *path, struct stat *st) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return -1; }
    return origStatFn ? origStatFn(path, st) : -1;
}
static int FLEXingHookedLstat(const char *path, struct stat *st) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return -1; }
    return origLstatFn ? origLstatFn(path, st) : -1;
}
static int FLEXingHookedStat64(const char *path, struct stat *st) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return -1; }
    return origStat64Fn ? origStat64Fn(path, st) : -1;
}
static int FLEXingHookedLstat64(const char *path, struct stat *st) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return -1; }
    return origLstat64Fn ? origLstat64Fn(path, st) : -1;
}
static int FLEXingHookedAccess(const char *path, int mode) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return -1; }
    return origAccessFn ? origAccessFn(path, mode) : -1;
}
static FILE *FLEXingHookedFopen(const char *path, const char *mode) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return NULL; }
    return origFopenFn ? origFopenFn(path, mode) : NULL;
}
static DIR *FLEXingHookedOpendir(const char *path) {
    if (FLEXingJBCShouldHidePath(path)) { errno = ENOENT; return NULL; }
    return origOpendirFn ? origOpendirFn(path) : NULL;
}
static char *FLEXingHookedGetenv(const char *name) {
    FLEXingJBCFilterTable *table = __atomic_load_n(&gJBCFilterTable, __ATOMIC_ACQUIRE);
    if (table && table->enabled && name && strcmp(name, "DYLD_INSERT_LIBRARIES") == 0) return NULL;
    return origGetenvFn ? origGetenvFn(name) : NULL;
}

static void FLEXingInstallJBCFilterHooksIfNeeded(void) {
    if (!gJBCHookInstallLock) gJBCHookInstallLock = [NSLock new];
    [gJBCHookInstallLock lock];
    if (gJBCHooksInstalled) { [gJBCHookInstallLock unlock]; return; }

    typedef void (*MSHookFunctionFn)(void *, void *, void **);
    void *msHook = dlsym(RTLD_DEFAULT, "MSHookFunction");
    void *statSym = dlsym(RTLD_DEFAULT, "stat");
    void *lstatSym = dlsym(RTLD_DEFAULT, "lstat");
    void *accessSym = dlsym(RTLD_DEFAULT, "access");
    void *fopenSym = dlsym(RTLD_DEFAULT, "fopen");
    void *opendirSym = dlsym(RTLD_DEFAULT, "opendir");
    void *getenvSym = dlsym(RTLD_DEFAULT, "getenv");
    if (msHook && statSym && lstatSym && accessSym && fopenSym && opendirSym && getenvSym) {
        gJBCHooksInstalled = YES;
        MSHookFunctionFn hookFn = (MSHookFunctionFn)msHook;
        hookFn(statSym, (void *)FLEXingHookedStat, (void **)&origStatFn);
        hookFn(lstatSym, (void *)FLEXingHookedLstat, (void **)&origLstatFn);
        hookFn(accessSym, (void *)FLEXingHookedAccess, (void **)&origAccessFn);
        hookFn(fopenSym, (void *)FLEXingHookedFopen, (void **)&origFopenFn);
        hookFn(opendirSym, (void *)FLEXingHookedOpendir, (void **)&origOpendirFn);
        hookFn(getenvSym, (void *)FLEXingHookedGetenv, (void **)&origGetenvFn);
        void *stat64 = dlsym(RTLD_DEFAULT, "stat$INODE64");
        void *lstat64 = dlsym(RTLD_DEFAULT, "lstat$INODE64");
        if (stat64) hookFn(stat64, (void *)FLEXingHookedStat64, (void **)&origStat64Fn);
        if (lstat64) hookFn(lstat64, (void *)FLEXingHookedLstat64, (void **)&origLstat64Fn);
    }
    [gJBCHookInstallLock unlock];
}

static void FLEXingPublishJBCFilter(NSArray<NSString *> *paths, BOOL enabled) {
    FLEXingJBCFilterTable *next = (FLEXingJBCFilterTable *)calloc(1, sizeof(FLEXingJBCFilterTable));
    if (!next) return;
    NSUInteger count = enabled ? MIN(paths.count, 300) : 0;
    if (count > 0) {
        next->items = (char **)calloc(count, sizeof(char *));
        if (!next->items) { free(next); return; }
        int written = 0;
        for (NSString *s in paths) {
            if (written >= (int)count) break;
            const char *utf8 = s.UTF8String;
            if (!utf8 || strlen(utf8) < 5) continue;
            next->items[written] = strdup(utf8);
            if (next->items[written]) written++;
        }
        next->count = written;
        next->enabled = written > 0 ? 1 : 0;
    }
    __atomic_store_n(&gJBCFilterTable, next, __ATOMIC_RELEASE);
    __atomic_store_n(&gJBCPathFilterActiveFlag, next->enabled, __ATOMIC_RELEASE);
}

@implementation FLEXingPackRuntime

+ (void)startForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    // 确保 sharedManager 的 Darwin 监听器已注册（包开关变化能热刷新 C 过滤表）。
    (void)[FLEXingPackManager sharedManager];
    @synchronized (self) {
        gJBCBundleID = [bundleID copy];
        gJBCStarted = YES;
    }
    [self reload];
}

+ (void)stop {
    @synchronized (self) { gJBCStarted = NO; }
    FLEXingPublishJBCFilter(@[], NO);
}

+ (void)reload {
    NSString *bundle = nil;
    BOOL started = NO;
    @synchronized (self) {
        bundle = gJBCBundleID;
        started = gJBCStarted;
    }
    BOOL admitted = started && bundle.length > 0 && FLEXingIsBundleAdmittedForPatches(bundle);
    NSDictionary *profile = admitted
        ? [[FLEXingPackManager sharedManager] _jailbreakPathProfileForBundle:bundle]
        : @{@"paths": @[], @"enabled": @NO};
    BOOL enabled = [profile[@"enabled"] boolValue];
    if (enabled) FLEXingInstallJBCFilterHooksIfNeeded();
    FLEXingPublishJBCFilter(profile[@"paths"] ?: @[], enabled && gJBCHooksInstalled);
}

+ (BOOL)isCPathFilterActive {
    return __atomic_load_n(&gJBCPathFilterActiveFlag, __ATOMIC_ACQUIRE) != 0;
}

@end

#endif
