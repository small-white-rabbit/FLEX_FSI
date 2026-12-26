//
//  FLEXingImportClassifier.h
//  FLEXingManager
//
//  外部文件 / 剪贴板导入内容的统一分类与解析。
//  手动「从文件导入」、外部「用 FLEXing 打开」与 flexing://import 共用这一份口径。
//

#import <Foundation/Foundation.h>
#import "../Patches/FLEXingRuleModel.h"
#import "../Shared/FLEXingNetworkRuleModel.h"
#import "../Shared/FLEXingNetworkRuleStore.h"

NS_ASSUME_NONNULL_BEGIN

/// 外部导入文件的内容类型。
typedef NS_ENUM(NSInteger, FLEXingExternalImportKind) {
    FLEXingExternalImportKindUnknown = 0,
    FLEXingExternalImportKindMethodRules = 1,   // 方法规则 JSON / Flex3 patches.plist
    FLEXingExternalImportKindNetworkRules = 2,  // 网络规则 / 订阅导出 JSON / 文本规则
    FLEXingExternalImportKindSmartPack = 3,     // 智能扩展包 .fxpack / FLEXing.Pack/v1 JSON
};

/// 判断一份**已解压**数据是方法规则、网络规则 / 订阅还是智能扩展包。
FLEXingExternalImportKind FLEXingClassifyImportedPayload(NSData *payload);

/// 解析方法规则（JSON 数组 / 单对象 / {"rules":[...]} / Flex3 patches.plist）。
/// 返回 nil 表示完全无法解析；返回空数组表示格式对但没有带 bundleIdentifier 的规则。
/// skipped 为跳过的无效条目数；errorTitle / errorMessage 可为 NULL。
NSArray<FLEXingRule *> * _Nullable FLEXingParseMethodRulesData(NSData *payload,
                                                               NSUInteger * _Nullable outSkipped,
                                                               NSString * _Nullable * _Nullable outErrorTitle,
                                                               NSString * _Nullable * _Nullable outErrorMessage);

/// 解析网络规则 / 订阅文本（JSON 或 Loon / Surge / Clash / hosts 等文本）。
/// 若内容其实是 FLEXing.Pack/v1 扩展包，outIsPack = YES，其它输出为 nil。
void FLEXingParseNetworkImportText(NSString *text,
                                   NSArray<FLEXingNetworkRule *> * _Nullable * _Nullable outRules,
                                   NSArray<FLEXingNetworkSubscription *> * _Nullable * _Nullable outSubs,
                                   BOOL * _Nullable outIsPack);

NS_ASSUME_NONNULL_END
