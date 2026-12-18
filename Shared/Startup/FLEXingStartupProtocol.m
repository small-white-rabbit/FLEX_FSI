#import "FLEXingStartupProtocol.h"

NSString * const FLEXingStartupConfigurationFileName = @"com.github.devnoname120.flexing.startup.plist";
NSString * const FLEXingStartupEventsFileName = @"events.jsonl";
NSString * const FLEXingStartupEventNotification = @"com.github.devnoname120.flexing.startup.event";
NSString * const FLEXingStartupConfigurationChangedNotification = @"com.github.devnoname120.flexing.startup.configchanged";
NSUInteger const FLEXingStartupProtocolVersion = 1;

NSString * const FLEXingStartupKeyEnabled = @"enabled";
NSString * const FLEXingStartupKeyAutomatic = @"automatic";
NSString * const FLEXingStartupKeyManualArmed = @"manualArmed";
NSString * const FLEXingStartupKeyManualExpiresAt = @"manualExpiresAt";
NSString * const FLEXingStartupKeyDeepCapture = @"deepCapture";
NSString * const FLEXingStartupKeyCaptureDuration = @"captureDuration";
NSString * const FLEXingStartupKeyUpdatedAt = @"updatedAt";

NSString * const FLEXingStartupEventKeyProtocol = @"protocolVersion";
NSString * const FLEXingStartupEventKeySessionID = @"sessionID";
NSString * const FLEXingStartupEventKeyProcessStartID = @"processStartID";
NSString * const FLEXingStartupEventKeyBundleID = @"bundleID";
NSString * const FLEXingStartupEventKeyPID = @"pid";
NSString * const FLEXingStartupEventKeySequence = @"sequence";
NSString * const FLEXingStartupEventKeyMonotonicNS = @"monotonicNS";
NSString * const FLEXingStartupEventKeyWallTime = @"wallTime";
NSString * const FLEXingStartupEventKeyCategory = @"category";
NSString * const FLEXingStartupEventKeyType = @"type";
NSString * const FLEXingStartupEventKeyObjectToken = @"objectToken";
NSString * const FLEXingStartupEventKeyClassName = @"className";
NSString * const FLEXingStartupEventKeyPayload = @"payload";
