//
//  FLEXingAdLoadSpecs.m
//  FlexPatch — 广告 SDK「加载方法 → 失败回调」指纹（只读情报）
//
//  数据表由 tools/gen_ad_load_specs.py 从 Packs/ad_load_specs.json 生成到
//  FLEXingAdLoadSpecsData.inc；本文件只负责：
//    · 把 C 原始表包装成只读模型（FLEXingAdLoadSpec / FLEXingAdLoadFailureCallback）；
//    · 运行时实时核验类与方法是否存在（不缓存结果，兼容启动后 dlopen 的 SDK）；
//    · 提供按 SDK / 是否在场 / selector 归属的查询。
//
//  安全边界：不安装 Hook、不 swizzle、不替换 IMP、不向宿主类发消息、不触发 +initialize。
//

#import "FLEXingAdLoadSpecs.h"
#import <objc/runtime.h>
#include <string.h>

#include "FLEXingAdLoadSpecsData.inc"

// 签名编号 → 类型编码（与生成脚本的 signatures 数组一一对应）。
static NSString * const kFLEXingAdLoadSignatureEncodings[5] = {
    @"v@:", @"v@:@", @"v@:q", @"v@:@@", @"v@:@@@"
};

@interface FLEXingAdLoadFailureCallback ()
@property (nonatomic, copy, readwrite) NSString *selectorName;
@property (nonatomic, readwrite) NSInteger kind;
@end

@implementation FLEXingAdLoadFailureCallback

- (NSString *)kindText {
    switch (self.kind) {
        case 0: return @"(self, error)";
        case 1: return @"(error)";
        case 2: return @"(self)";
        case 3: return @"(self, nil)";
        case 4: return @"(nil, self)";
        case 5: return @"(nil)";
        case 6: return @"(AD_SHIELD, error)";
        case 7: return @"(nil, error)";
        case 8: return @"(AD_SHIELD_BLOCKED, message, self)";
        case 9: return @"(AD_SHIELD_BLOCKED, message, self, nil)";
        default: return @"(未知模板)";
    }
}

@end

@interface FLEXingAdLoadSpec ()
@property (nonatomic, copy, readwrite) NSString *sdkKey;
@property (nonatomic, copy, readwrite) NSString *sdkDisplayName;
@property (nonatomic, copy, readwrite) NSString *className;
@property (nonatomic, copy, readwrite) NSString *selectorName;
@property (nonatomic, readwrite) NSInteger signature;
@property (nonatomic, copy, readwrite) NSString *signatureEncoding;
@property (nonatomic, readwrite) BOOL classMethod;
@property (nonatomic, copy, readwrite) NSString *delegateGetterName;
@property (nonatomic, readwrite) NSInteger completionArgumentIndex;
@property (nonatomic, copy, readwrite) NSArray<FLEXingAdLoadFailureCallback *> *failureCallbacks;
@end

@implementation FLEXingAdLoadSpec

- (BOOL)classPresent {
    if (self.className.length == 0) return NO;
    const char *name = self.className.UTF8String;
    if (!name) return NO;
    return objc_getClass(name) != NULL;
}

- (BOOL)methodPresent {
    if (self.className.length == 0 || self.selectorName.length == 0) return NO;
    const char *name = self.className.UTF8String;
    if (!name) return NO;
    Class cls = objc_getClass(name);
    if (!cls) return NO;
    SEL sel = NSSelectorFromString(self.selectorName);
    if (!sel) return NO;
    Method method = self.classMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    return method != NULL;
}

- (NSString *)presenceText {
    if (!self.classPresent) return @"类不在场";
    if (!self.methodPresent) return @"方法不在场";
    return @"命中";
}

- (NSString *)displayLine {
    NSString *prefix = self.classMethod ? @"+" : @"-";
    NSMutableString *line = [NSMutableString stringWithFormat:@"%@ %@ (%@)",
                             prefix, self.selectorName, self.signatureEncoding];
    if (self.failureCallbacks.count > 0) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (FLEXingAdLoadFailureCallback *callback in self.failureCallbacks) {
            [parts addObject:[NSString stringWithFormat:@"%@%@", callback.selectorName, [callback kindText]]];
        }
        [line appendFormat:@" → %@", [parts componentsJoinedByString:@" / "]];
    } else if (self.completionArgumentIndex > 0) {
        [line appendFormat:@" → completionHandler(第 %ld 个参数)", (long)self.completionArgumentIndex];
    }
    return line;
}

@end

@implementation FLEXingAdLoadSpecs

+ (nullable NSString *)sdkDisplayNameForKey:(NSString *)sdkKey {
    if (sdkKey.length == 0) return nil;
    const char *key = sdkKey.UTF8String;
    if (!key) return nil;
    for (unsigned int i = 0; i < kFLEXingAdLoadSdkCount; i++) {
        const FLEXingAdLoadSdkRaw *raw = &kFLEXingAdLoadSdksRaw[i];
        if (raw->sdkKey && strcmp(raw->sdkKey, key) == 0) {
            return [NSString stringWithUTF8String:raw->displayName] ?: sdkKey;
        }
    }
    return nil;
}

+ (NSArray<FLEXingAdLoadSpec *> *)allSpecs {
    static NSArray<FLEXingAdLoadSpec *> *specs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<FLEXingAdLoadSpec *> *list = [NSMutableArray arrayWithCapacity:kFLEXingAdLoadSpecCount];
        for (unsigned int i = 0; i < kFLEXingAdLoadSpecCount; i++) {
            const FLEXingAdLoadSpecRaw *raw = &kFLEXingAdLoadSpecsRaw[i];
            FLEXingAdLoadSpec *spec = [[FLEXingAdLoadSpec alloc] init];
            spec.sdkKey = [NSString stringWithUTF8String:raw->sdkKey] ?: @"";
            spec.sdkDisplayName = [self sdkDisplayNameForKey:spec.sdkKey] ?: spec.sdkKey;
            spec.className = [NSString stringWithUTF8String:raw->className] ?: @"";
            spec.selectorName = [NSString stringWithUTF8String:raw->selector] ?: @"";
            spec.signature = (NSInteger)raw->signature;
            spec.signatureEncoding = (raw->signature <= 4) ? kFLEXingAdLoadSignatureEncodings[raw->signature] : @"";
            spec.classMethod = (raw->classMethod != 0);
            spec.delegateGetterName = [NSString stringWithUTF8String:raw->delegateGetter] ?: @"";
            spec.completionArgumentIndex = (NSInteger)raw->completionArgumentIndex;

            NSMutableArray<FLEXingAdLoadFailureCallback *> *callbacks =
                [NSMutableArray arrayWithCapacity:raw->callbackCount];
            for (unsigned int j = 0; j < raw->callbackCount; j++) {
                const FLEXingAdLoadCallbackRaw *callbackRaw = &kFLEXingAdLoadCallbacksRaw[raw->callbackStart + j];
                FLEXingAdLoadFailureCallback *callback = [[FLEXingAdLoadFailureCallback alloc] init];
                callback.selectorName = [NSString stringWithUTF8String:callbackRaw->selector] ?: @"";
                callback.kind = (NSInteger)callbackRaw->kind;
                [callbacks addObject:callback];
            }
            spec.failureCallbacks = [callbacks copy];
            [list addObject:spec];
        }
        specs = [list copy];
    });
    return specs ?: @[];
}

+ (NSUInteger)specCount {
    return (NSUInteger)kFLEXingAdLoadSpecCount;
}

+ (NSUInteger)classCount {
    static NSUInteger count;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet<NSString *> *names = [NSMutableSet set];
        for (FLEXingAdLoadSpec *spec in [self allSpecs]) {
            if (spec.className.length > 0) [names addObject:spec.className];
        }
        count = names.count;
    });
    return count;
}

+ (NSArray<NSString *> *)sdkKeys {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *list = [NSMutableArray arrayWithCapacity:kFLEXingAdLoadSdkCount];
        for (unsigned int i = 0; i < kFLEXingAdLoadSdkCount; i++) {
            const FLEXingAdLoadSdkRaw *raw = &kFLEXingAdLoadSdksRaw[i];
            NSString *key = [NSString stringWithUTF8String:raw->sdkKey];
            if (key.length > 0) [list addObject:key];
        }
        keys = [list copy];
    });
    return keys ?: @[];
}

+ (NSArray<FLEXingAdLoadSpec *> *)specsForSDKKey:(NSString *)sdkKey {
    if (sdkKey.length == 0) return @[];
    NSMutableArray<FLEXingAdLoadSpec *> *result = [NSMutableArray array];
    for (FLEXingAdLoadSpec *spec in [self allSpecs]) {
        if ([spec.sdkKey isEqualToString:sdkKey]) [result addObject:spec];
    }
    return [result copy];
}

+ (NSUInteger)specCountForSDKKey:(NSString *)sdkKey {
    return [self specsForSDKKey:sdkKey].count;
}

+ (NSArray<FLEXingAdLoadSpec *> *)presentSpecs {
    NSMutableArray<FLEXingAdLoadSpec *> *result = [NSMutableArray array];
    for (FLEXingAdLoadSpec *spec in [self allSpecs]) {
        if ([spec methodPresent]) [result addObject:spec];
    }
    return [result copy];
}

+ (NSArray<FLEXingAdLoadSpec *> *)presentSpecsForSDKKey:(NSString *)sdkKey {
    if (sdkKey.length == 0) return @[];
    NSMutableArray<FLEXingAdLoadSpec *> *result = [NSMutableArray array];
    for (FLEXingAdLoadSpec *spec in [self specsForSDKKey:sdkKey]) {
        if ([spec methodPresent]) [result addObject:spec];
    }
    return [result copy];
}

+ (NSUInteger)presentSpecCountForSDKKey:(NSString *)sdkKey {
    return [self presentSpecsForSDKKey:sdkKey].count;
}

+ (BOOL)isKnownLoadSelector:(NSString *)selector {
    if (selector.length == 0) return NO;
    static NSSet<NSString *> *selectors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet<NSString *> *set = [NSMutableSet set];
        for (FLEXingAdLoadSpec *spec in [self allSpecs]) {
            if (spec.selectorName.length > 0) [set addObject:spec.selectorName];
        }
        selectors = [set copy];
    });
    return [selectors containsObject:selector];
}

@end
