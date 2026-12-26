//
//  FLEXingImportInbox.m
//  FlexPatch
//

#import "FLEXingImportInbox.h"
#import "FLEXingConfig.h"
// 本文件同时编进 tweak 与 FLEXingManager：tweak 侧 FLEXING_ROOT_PATH_NS 展开为
// rootless.h 的 ROOT_PATH_NS，必须显式导入（App 侧由 -DFLEXING_MANAGER_APP=1
// 走 FLEXingResolveRootPath，不会触发 libroothide 硬链）。
#import <rootless.h>
#import <CoreFoundation/CoreFoundation.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>

NSString * const FLEXingImportInboxDidChangeNotification =
    @"com.github.devnoname120.flexing.importinbox";
const NSUInteger FLEXingImportInboxMaxFileSize = 32 * 1024 * 1024;

NSString *FLEXingImportInboxDirectory(void) {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/FLEXingImportInbox");
}

static void FLEXingImportInboxPostChange(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)FLEXingImportInboxDidChangeNotification,
                                         NULL, NULL, YES);
}

BOOL FLEXingImportInboxEnsureDirectory(NSError **error) {
    NSString *directory = FLEXingImportInboxDirectory();
    if (directory.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"无法解析 jbroot 收件箱路径"}];
        }
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (FLEXingPathExistsAndIsDirectory(directory, &isDir)) {
        if (isDir) {
            chmod(directory.fileSystemRepresentation, 0777);
            return YES;
        }
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"收件箱路径不是目录"}];
        }
        return NO;
    }
    if (![fm createDirectoryAtPath:directory
       withIntermediateDirectories:YES
                        attributes:@{NSFilePosixPermissions: @0777}
                             error:error]) {
        return NO;
    }
    chmod(directory.fileSystemRepresentation, 0777);
    return YES;
}

/// 只允许单层文件名：不含路径分隔符、不是 . 或 ..。
static BOOL FLEXingImportTokenAllowed(NSString *token) {
    if (token.length == 0) return NO;
    if ([token containsString:@"/"] || [token containsString:@"\\"]) return NO;
    if ([token isEqualToString:@"."] || [token isEqualToString:@".."]) return NO;
    NSString *dir = [[FLEXingImportInboxDirectory() stringByStandardizingPath]
        stringByResolvingSymlinksInPath];
    NSString *path = [[dir stringByAppendingPathComponent:token] stringByStandardizingPath];
    NSString *parent = [path stringByDeletingLastPathComponent];
    return [parent isEqualToString:dir];
}

static NSString *FLEXingImportInboxSanitizeName(NSString *raw, NSString *fallback) {
    NSString *name = [raw lastPathComponent] ?: @"";
    if (name.length == 0) return fallback;
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t"];
    name = [[name componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    name = [name stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"-. "]];
    if (name.length == 0) return fallback;
    if (name.length > 80) name = [name substringToIndex:80];
    return name;
}

/// 无扩展名时按文件头嗅探：gzip / bplist / JSON / 文本。
static NSString *FLEXingImportInboxSniffedExtension(NSString *path) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *head = [handle readDataOfLength:256];
    [handle closeFile];
    if (head.length == 0) return @"txt";

    const uint8_t *bytes = head.bytes;
    if (head.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) return @"json.gz";
    if (head.length >= 6 && memcmp(bytes, "bplist", 6) == 0) return @"plist";

    NSString *text = [[NSString alloc] initWithData:head encoding:NSUTF8StringEncoding];
    if (text.length > 0) {
        NSString *trimmed = [text stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0) {
            unichar first = [trimmed characterAtIndex:0];
            if (first == '{' || first == '[') return @"json";
            if (first == '<') {
                if ([trimmed rangeOfString:@"plist"].location != NSNotFound) return @"plist";
                return @"txt";
            }
        }
    }
    return @"txt";
}

static NSString *FLEXingImportInboxUniqueName(NSString *originalName) {
    long long stamp = (long long)(NSDate.date.timeIntervalSince1970 * 1000.0);
    uint32_t rnd = arc4random_uniform(0xFFFF);
    return [NSString stringWithFormat:@"%lld-%04x-%@", stamp, rnd, originalName];
}

NSString *FLEXingImportDisplayNameFromToken(NSString *token) {
    if (!FLEXingImportTokenAllowed(token)) return @"文件";
    // 形如 1735123456789-ab12-FLEXingRules.json，取第三个 '-' 之后的部分。
    NSArray<NSString *> *parts = [token componentsSeparatedByString:@"-"];
    if (parts.count >= 3) {
        NSString *tail = [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)]
                          componentsJoinedByString:@"-"];
        if (tail.length > 0) return tail;
    }
    return token;
}

NSArray<NSDictionary *> *FLEXingImportInboxPendingItems(void) {
    NSString *directory = FLEXingImportInboxDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:directory error:nil] ?: @[];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."] || !FLEXingImportTokenAllowed(name)) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs || ![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
        [items addObject:@{
            @"token": name,
            @"path": path,
            @"name": FLEXingImportDisplayNameFromToken(name),
            @"size": attrs[NSFileSize] ?: @0,
            @"modifiedDate": attrs[NSFileModificationDate] ?: NSDate.date,
        }];
    }
    return [items sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSDate *)a[@"modifiedDate"] compare:(NSDate *)b[@"modifiedDate"]];
    }];
}

NSString *FLEXingImportInboxStoreData(NSData *data, NSString *nameHint, NSError **error) {
    if (data.length == 0 || data.length > FLEXingImportInboxMaxFileSize) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"文件为空或超过 32MB 上限"}];
        }
        return nil;
    }
    NSError *dirError = nil;
    if (!FLEXingImportInboxEnsureDirectory(&dirError)) {
        if (error) *error = dirError;
        return nil;
    }
    NSString *base = FLEXingImportInboxSanitizeName(nameHint, @"导入规则.json");
    if (base.pathExtension.length == 0) {
        // 先按内容猜扩展名，避免预览页/手工排查认不出文件。
        NSString *headText = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)8))]
                                                   encoding:NSUTF8StringEncoding];
        unichar first = headText.length > 0 ? [headText characterAtIndex:0] : 0;
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        NSString *ext = (data.length >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) ? @"json.gz" :
                        (first == '{' || first == '[') ? @"json" :
                        (data.length >= 6 && memcmp(bytes, "bplist", 6) == 0) ? @"plist" : @"txt";
        base = [base stringByAppendingPathExtension:ext];
    }
    NSString *token = FLEXingImportInboxUniqueName(base);
    NSString *path = [FLEXingImportInboxDirectory() stringByAppendingPathComponent:token];
    NSError *writeError = nil;
    if (![data writeToFile:path options:NSDataWritingAtomic error:&writeError]) {
        if (error) *error = writeError;
        return nil;
    }
    chmod(path.fileSystemRepresentation, 0666);
    FLEXingImportInboxPostChange();
    return token;
}

NSString *FLEXingImportInboxStoreFileURL(NSURL *url, NSString *nameHint, NSError **error) {
    if (!url.isFileURL) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:4
                                     userInfo:@{NSLocalizedDescriptionKey: @"不是本地文件 URL"}];
        }
        return nil;
    }
    NSError *dirError = nil;
    if (!FLEXingImportInboxEnsureDirectory(&dirError)) {
        if (error) *error = dirError;
        return nil;
    }
    BOOL scoped = [url startAccessingSecurityScopedResource];
    // 直接 stat(2)，不依赖 NSFileManager 的文件属性查询接口（不同 Xcode/iOS SDK
    // 下该方法的可见性有差异，且宿主越狱检测常 hook NSFileManager）。
    const char *fsPath = url.fileSystemRepresentation;
    struct stat st;
    BOOL hasAttrs = fsPath != NULL && stat(fsPath, &st) == 0;
    unsigned long long size = hasAttrs ? (unsigned long long)st.st_size : 0;
    if (!hasAttrs || size > FLEXingImportInboxMaxFileSize) {
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (!hasAttrs && error && !*error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:5
                                     userInfo:@{NSLocalizedDescriptionKey: @"无法读取文件属性"}];
        } else if (size > FLEXingImportInboxMaxFileSize && error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:6
                                     userInfo:@{NSLocalizedDescriptionKey: @"文件超过 32MB 上限"}];
        }
        return nil;
    }
    NSString *original = nameHint.length > 0
        ? FLEXingImportInboxSanitizeName(nameHint, @"导入规则.json")
        : FLEXingImportInboxSanitizeName(url.lastPathComponent, @"导入规则.json");
    if (original.pathExtension.length == 0 && url.lastPathComponent.pathExtension.length > 0) {
        original = [original stringByAppendingPathExtension:url.lastPathComponent.pathExtension];
    }
    NSString *token = FLEXingImportInboxUniqueName(original);
    NSString *target = [FLEXingImportInboxDirectory() stringByAppendingPathComponent:token];
    NSError *copyError = nil;
    BOOL ok = [NSFileManager.defaultManager copyItemAtURL:url
                                                    toURL:[NSURL fileURLWithPath:target]
                                                    error:&copyError];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!ok) {
        if (error) *error = copyError;
        return nil;
    }
    if ([target pathExtension].length == 0) {
        NSString *ext = FLEXingImportInboxSniffedExtension(target);
        NSString *renamed = [target stringByAppendingPathExtension:ext];
        if (renamed.length > 0 &&
            [NSFileManager.defaultManager moveItemAtPath:target toPath:renamed error:nil]) {
            token = renamed.lastPathComponent;
            target = renamed;
        }
    }
    chmod(target.fileSystemRepresentation, 0666);
    FLEXingImportInboxPostChange();
    return token;
}

NSData *FLEXingImportInboxReadItem(NSString *token, NSError **error) {
    if (!FLEXingImportTokenAllowed(token)) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingImportInbox"
                                         code:7
                                     userInfo:@{NSLocalizedDescriptionKey: @"非法收件箱 token"}];
        }
        return nil;
    }
    NSString *path = [FLEXingImportInboxDirectory() stringByAppendingPathComponent:token];
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:&readError];
    if (!data && error) *error = readError;
    return data;
}

BOOL FLEXingImportInboxConsumeItem(NSString *token) {
    if (!FLEXingImportTokenAllowed(token)) return NO;
    NSString *path = [FLEXingImportInboxDirectory() stringByAppendingPathComponent:token];
    BOOL ok = [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    if (ok) FLEXingImportInboxPostChange();
    return ok;
}

NSUInteger FLEXingImportInboxCleanup(NSTimeInterval maxAge) {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-maxAge];
    NSUInteger removed = 0;
    for (NSDictionary *item in FLEXingImportInboxPendingItems()) {
        NSDate *date = item[@"modifiedDate"];
        if ([date compare:cutoff] == NSOrderedDescending) continue;
        if (FLEXingImportInboxConsumeItem(item[@"token"])) removed += 1;
    }
    return removed;
}
