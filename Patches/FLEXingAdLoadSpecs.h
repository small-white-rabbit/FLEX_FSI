//
//  FLEXingAdLoadSpecs.h
//  FlexPatch — 广告 SDK「加载方法 → 失败回调」指纹（只读情报）
//
//  来源：玄屏NOAD 0.4.1（RootHide）ADShieldInstallHookSpecs 的逆向还原结果，
//        共 53 个类 / 68 条（穿山甲 BU、优量汇 GDT、快手 KS、百度 BaiduMob、
//        Google AdMob、AppLovin MAX、Meta Audience Network）。
//
//  定位：给 ADS 全局探索与智能识别中心补充「SDK 集成度」的第二类证据——
//        除了类名 / 镜像指纹外，再核验「该 SDK 的加载入口方法是否真的存在」。
//        只做运行时存在性核验与展示：
//          · 不安装任何 Hook、不 swizzle、不替换 IMP；
//          · 不向宿主类发送消息，不触发 +initialize（只用 objc_getClass /
//            class_getClassMethod / class_getInstanceMethod）；
//          · 不自动生成任何规则，是否生成由用户在界面里决定。
//
//  数据源：Packs/ad_load_specs.json → tools/gen_ad_load_specs.py 生成
//          Patches/FLEXingAdLoadSpecsData.inc（改数据请改 JSON 后重新生成）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一条失败回调：SDK 加载失败时通知 delegate / 回调的 selector，及参数模板编号（0..9）。
@interface FLEXingAdLoadFailureCallback : NSObject

@property (nonatomic, copy, readonly) NSString *selectorName;
/// 参数模板编号（对齐 ADShield 逆向还原的 kind 0..9）。
@property (nonatomic, readonly) NSInteger kind;

/// 参数模板的简短中文说明，例如 `(self, error)`。
- (NSString *)kindText;

@end

/// 一条「SDK 加载方法」指纹。
@interface FLEXingAdLoadSpec : NSObject

@property (nonatomic, copy, readonly) NSString *sdkKey;
@property (nonatomic, copy, readonly) NSString *sdkDisplayName;
@property (nonatomic, copy, readonly) NSString *className;
@property (nonatomic, copy, readonly) NSString *selectorName;
/// 0..4，对应 `v@:` / `v@:@` / `v@:q` / `v@:@@` / `v@:@@@`。
@property (nonatomic, readonly) NSInteger signature;
@property (nonatomic, copy, readonly) NSString *signatureEncoding;
@property (nonatomic, readonly) BOOL classMethod;
/// delegate 取值 selector（通常为 `delegate`；空串表示无 delegate 回调）。
@property (nonatomic, copy, readonly) NSString *delegateGetterName;
/// >0 表示该方法带 completionHandler 且位于第 N 个用户参数（1 起）。
@property (nonatomic, readonly) NSInteger completionArgumentIndex;
@property (nonatomic, copy, readonly) NSArray<FLEXingAdLoadFailureCallback *> *failureCallbacks;

/// 运行时实时核验（每次读取都现查，不缓存，因此能感知启动后才 dlopen 的 SDK）：
/// 类是否在场、方法是否在场（实例方法用 class_getInstanceMethod，会向上找父类）。
@property (nonatomic, readonly) BOOL classPresent;
@property (nonatomic, readonly) BOOL methodPresent;

/// 「命中」/「类不在场」/「方法不在场」。
- (NSString *)presenceText;

/// 一行展示：`- loadAdData (v@:) → nativeAd:didFailWithError:[(self, error)]`。
- (NSString *)displayLine;

@end

@interface FLEXingAdLoadSpecs : NSObject

/// 全部指纹（按 SDK 分组顺序，进程内缓存，只读）。
+ (NSArray<FLEXingAdLoadSpec *> *)allSpecs;
+ (NSUInteger)specCount;
/// 去重后的类名数量。
+ (NSUInteger)classCount;
+ (NSArray<NSString *> *)sdkKeys;
+ (nullable NSString *)sdkDisplayNameForKey:(NSString *)sdkKey;

+ (NSArray<FLEXingAdLoadSpec *> *)specsForSDKKey:(NSString *)sdkKey;
+ (NSUInteger)specCountForSDKKey:(NSString *)sdkKey;

/// 当前进程内「类在场且加载方法在场」的指纹（实时核验，只读）。
+ (NSArray<FLEXingAdLoadSpec *> *)presentSpecs;
+ (NSArray<FLEXingAdLoadSpec *> *)presentSpecsForSDKKey:(NSString *)sdkKey;
+ (NSUInteger)presentSpecCountForSDKKey:(NSString *)sdkKey;

/// 该 selector 是否属于某个广告 SDK 的加载入口（供 ADS 判断「这是不是广告加载方法」）。
+ (BOOL)isKnownLoadSelector:(NSString *)selector;

@end

NS_ASSUME_NONNULL_END
