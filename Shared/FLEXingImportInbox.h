//
//  FLEXingImportInbox.h
//  FlexPatch
//
//  「用 FLEXing 打开」/ 外部投递的统一导入收件箱。
//
//  目录位于 jbroot 共享 Preferences 下（FLEXING_ROOT_PATH_NS），管理 App、
//  注入侧与分享扩展都能读写；不依赖 App Group（roothide 下不稳定）。
//  目录本身就是持久化队列：文件名即 token，进程被杀后重启仍可继续消费。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 收件箱内容变化（Darwin 通知，跨进程）。投递方写完即发。
extern NSString * const FLEXingImportInboxDidChangeNotification;

/// 单文件上限 32MB（防超大文件拖垮主线程 / 内存）。
extern const NSUInteger FLEXingImportInboxMaxFileSize;

/// <jbroot>/var/mobile/Library/Preferences/FLEXingImportInbox
NSString *FLEXingImportInboxDirectory(void);

/// 确保目录存在且权限为 0777（注入侧与管理端跨进程共享）。
BOOL FLEXingImportInboxEnsureDirectory(NSError **error);

/// 待处理条目，按修改时间升序（FIFO）。
/// 每项：token / path / name / size / modifiedDate。
NSArray<NSDictionary *> *FLEXingImportInboxPendingItems(void);

/// 写入一份数据，返回 token（即收件箱内文件名）；失败返回 nil。
NSString * _Nullable FLEXingImportInboxStoreData(NSData *data,
                                                 NSString * _Nullable nameHint,
                                                 NSError **error);

/// 从任意文件 URL 复制进收件箱（内部处理 security scope 与无扩展名嗅探）。
/// 不删除源文件；位于 Documents/Inbox 的源文件由调用方复制成功后删除。
NSString * _Nullable FLEXingImportInboxStoreFileURL(NSURL *url,
                                                    NSString * _Nullable nameHint,
                                                    NSError **error);

/// 按 token 读取内容；token 非法或文件不存在返回 nil。
NSData * _Nullable FLEXingImportInboxReadItem(NSString *token, NSError **error);

/// 消费一条：只允许删除收件箱目录内条目，成功后广播通知。
BOOL FLEXingImportInboxConsumeItem(NSString *token);

/// 删除超过 maxAge 秒的残留（默认 7 天），只广播一次通知。
NSUInteger FLEXingImportInboxCleanup(NSTimeInterval maxAge);

/// 从 token 还原用户可读的原始文件名（去掉时间戳前缀与随机串）。
NSString *FLEXingImportDisplayNameFromToken(NSString *token);

NS_ASSUME_NONNULL_END
