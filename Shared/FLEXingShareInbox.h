//
//  FLEXingShareInbox.h
//  FlexPatch
//
//  「分享进 FLEXing」的落盘中转站。系统分享扩展（FLEXingShare.appex）把身体里的
//  文件/文本落到这里，管理 App 在「导入导出」页把它当成本地文件来导入。
//
//  为什么不用 App Group：roothide 下 App 与扩展各自签名、各自沙盒，App Group 容器
//  不稳定；两边都用 platform-application + no-sandbox 后，直接写 jbroot 下的固定
//  目录最可靠（和目标 App 写共享 Preferences 是同一套路径）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 分享收件箱变化（Darwin 通知，跨进程）。扩展写完立刻发，管理 App 收到后刷新。
extern NSString * const FLEXingShareInboxDidChangeNotification;

/// <jbroot>/var/mobile/Library/Preferences/FLEXingShareInbox
NSString *FLEXingShareInboxDirectory(void);

/// 收件箱里的文件，按修改时间倒序。每项：path / name / size / modifiedDate。
NSArray<NSDictionary *> *FLEXingShareInboxItems(void);
NSUInteger FLEXingShareInboxItemCount(void);

/// 把分享进来的文件落盘到收件箱：保留原扩展名，文件名加时间戳前缀避免覆盖。
BOOL FLEXingShareInboxStoreItemAtURL(NSURL *url, NSError **error);

/// 带文件名提示的落盘：系统/文件管理器给扩展的临时文件经常是无扩展名的随机名
/// （例如 `loadFileRepresentation` 的 tmp 文件），此时优先用分享项自带的
/// suggestedName；仍然没有扩展名时按文件内容魔数补齐 .json / .plist / .json.gz / .txt，
/// 否则管理端按扩展名预检时会认不出文件、只显示一个路径。
BOOL FLEXingShareInboxStoreItemAtURLWithName(NSURL *url,
                                             NSString * _Nullable nameHint,
                                             NSError **error);

/// 把一段文本存成 .txt（分享纯文本时用）。
BOOL FLEXingShareInboxStoreText(NSString *text, NSString * _Nullable filenameHint, NSError **error);

BOOL FLEXingShareInboxRemoveItemAtPath(NSString *path);
NSUInteger FLEXingShareInboxClearAll(void);

NS_ASSUME_NONNULL_END
