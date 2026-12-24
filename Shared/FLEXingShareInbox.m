//
//  FLEXingShareInbox.m
//  FlexPatch
//

#import "FLEXingShareInbox.h"
#import "FLEXingConfig.h"
#import <CoreFoundation/CoreFoundation.h>
#import <stdlib.h>
#import <string.h>

NSString * const FLEXingShareInboxDidChangeNotification =
    @"com.github.devnoname120.flexing.shareinbox";

static NSString *FLEXingShareInboxSanitizedComponent(NSString *raw, NSString *fallback) {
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

NSString *FLEXingShareInboxDirectory(void) {
    return FLEXING_ROOT_PATH_NS(@"/var/mobile/Library/Preferences/FLEXingShareInbox");
}

static BOOL FLEXingShareInboxEnsureDirectory(NSError **error) {
    NSString *directory = FLEXingShareInboxDirectory();
    BOOL isDirectory = NO;
    NSFileManager *manager = NSFileManager.defaultManager;

    if (FLEXingPathExistsAndIsDirectory(directory, &isDirectory)) {
        return isDirectory;
    }

    return [manager createDirectoryAtPath:directory
              withIntermediateDirectories:YES
                               attributes:@{NSFilePosixPermissions: @(0755)}
                                    error:error];
}

static void FLEXingShareInboxPostChangeNotification(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)FLEXingShareInboxDidChangeNotification,
                                         NULL, NULL, YES);
}

NSArray<NSDictionary *> *FLEXingShareInboxItems(void) {
    NSString *directory = FLEXingShareInboxDirectory();
    NSFileManager *manager = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:directory error:nil] ?: @[];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:nil];
        if (!attributes || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) continue;

        [items addObject:@{
            @"path": path,
            @"name": name,
            @"size": attributes[NSFileSize] ?: @(0),
            @"modifiedDate": attributes[NSFileModificationDate] ?: NSDate.date,
        }];
    }

    return [items sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
        return [(NSDate *)rhs[@"modifiedDate"] compare:(NSDate *)lhs[@"modifiedDate"]];
    }];
}

NSUInteger FLEXingShareInboxItemCount(void) {
    return FLEXingShareInboxItems().count;
}

static NSString *FLEXingShareInboxUniqueName(NSString *originalName) {
    NSTimeInterval stamp = NSDate.date.timeIntervalSince1970;
    uint32_t random = arc4random_uniform(0xFFFF);
    NSString *prefix = [NSString stringWithFormat:@"%.0f-%04x-", stamp, random];
    return [prefix stringByAppendingString:originalName];
}

/// 文件没有扩展名时按内容猜一个：gzip / plist / JSON / 纯文本。
/// 分享扩展拿到的是系统临时文件，文件名可能是无意义的 UUID，靠内容嗅探才稳。
static NSString *FLEXingShareInboxSniffedExtension(NSString *path) {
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

BOOL FLEXingShareInboxStoreItemAtURLWithName(NSURL *url, NSString *nameHint, NSError **error) {
    if (!url.isFileURL) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingShareInbox"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"不是本地文件 URL"}];
        }
        return NO;
    }

    if (!FLEXingShareInboxEnsureDirectory(error)) {
        return NO;
    }

    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *originalName = FLEXingShareInboxSanitizedComponent(url.lastPathComponent, @"SharedItem");
    // 临时文件没有扩展名时优先用分享项自带的 suggestedName（通常保留原始文件名与扩展名）。
    NSString *hint = nameHint.length > 0
        ? FLEXingShareInboxSanitizedComponent(nameHint, originalName) : nil;
    if (originalName.pathExtension.length == 0 && hint.length > 0) {
        originalName = hint;
    }
    NSString *target = [FLEXingShareInboxDirectory()
        stringByAppendingPathComponent:FLEXingShareInboxUniqueName(originalName)];

    NSError *copyError = nil;
    BOOL ok = [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:target]
                                                    error:&copyError];
    if (scoped) [url stopAccessingSecurityScopedResource];

    if (!ok) {
        if (error) *error = copyError;
        return NO;
    }

    // 还是没有扩展名：按内容嗅探补齐，否则管理端预检/预览会认不出文件。
    if (target.pathExtension.length == 0) {
        NSString *extension = FLEXingShareInboxSniffedExtension(target);
        NSString *renamed = [target stringByAppendingPathExtension:extension];
        if (renamed.length > 0 &&
            [NSFileManager.defaultManager moveItemAtPath:target toPath:renamed error:nil]) {
            target = renamed;
        }
    }

    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0644)}
                                   ofItemAtPath:target
                                          error:nil];
    FLEXingShareInboxPostChangeNotification();
    return YES;
}

BOOL FLEXingShareInboxStoreItemAtURL(NSURL *url, NSError **error) {
    return FLEXingShareInboxStoreItemAtURLWithName(url, nil, error);
}

BOOL FLEXingShareInboxStoreText(NSString *text, NSString *filenameHint, NSError **error) {
    if (text.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"FLEXingShareInbox"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"分享内容为空"}];
        }
        return NO;
    }

    if (!FLEXingShareInboxEnsureDirectory(error)) {
        return NO;
    }

    NSString *base = FLEXingShareInboxSanitizedComponent(filenameHint ?: @"SharedText.txt", @"SharedText.txt");
    if (![base.pathExtension isEqualToString:@"txt"]) {
        base = [base stringByAppendingPathExtension:@"txt"];
    }

    NSString *target = [FLEXingShareInboxDirectory()
        stringByAppendingPathComponent:FLEXingShareInboxUniqueName(base)];

    NSError *writeError = nil;
    BOOL ok = [text writeToFile:target atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (!ok) {
        if (error) *error = writeError;
        return NO;
    }

    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @(0644)}
                                   ofItemAtPath:target
                                          error:nil];
    FLEXingShareInboxPostChangeNotification();
    return YES;
}

static BOOL FLEXingShareInboxRemoveItemInternal(NSString *path, BOOL postNotification) {
    if (path.length == 0) return NO;
    // 只允许删收件箱里的东西：先做路径规范化，再要求父目录恰好是收件箱目录本身，
    // 避免 `.../FLEXingShareInbox/../xxx` 这类含 .. 的路径靠前缀匹配绕过。
    NSString *directory = [FLEXingShareInboxDirectory() stringByStandardizingPath];
    NSString *standardized = [path stringByStandardizingPath];
    NSString *parent = [standardized stringByDeletingLastPathComponent];
    if (![parent isEqualToString:directory]) return NO;
    if (standardized.length <= directory.length) return NO;

    BOOL ok = [NSFileManager.defaultManager removeItemAtPath:standardized error:nil];
    if (ok && postNotification) FLEXingShareInboxPostChangeNotification();
    return ok;
}

BOOL FLEXingShareInboxRemoveItemAtPath(NSString *path) {
    return FLEXingShareInboxRemoveItemInternal(path, YES);
}

NSUInteger FLEXingShareInboxClearAll(void) {
    NSUInteger removed = 0;
    for (NSDictionary *item in FLEXingShareInboxItems()) {
        if (FLEXingShareInboxRemoveItemInternal(item[@"path"], NO)) removed++;
    }
    // 逐条删除只广播一次，避免收件箱条目多时通知风暴。
    if (removed > 0) FLEXingShareInboxPostChangeNotification();
    return removed;
}
