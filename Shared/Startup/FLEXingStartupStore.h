#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingStartupStore : NSObject
+ (nullable NSString *)containerPathForBundleIdentifier:(NSString *)bundleIdentifier;
+ (nullable NSString *)configurationPathForBundleIdentifier:(NSString *)bundleIdentifier;
+ (nullable NSString *)eventsPathForBundleIdentifier:(NSString *)bundleIdentifier;
+ (NSDictionary *)configurationForCurrentProcess;
+ (BOOL)saveConfiguration:(NSDictionary *)configuration forBundleIdentifier:(NSString *)bundleIdentifier error:(NSError * _Nullable * _Nullable)error;
+ (BOOL)saveConfigurationForCurrentProcess:(NSDictionary *)configuration error:(NSError * _Nullable * _Nullable)error;
+ (NSArray<NSDictionary *> *)eventsForBundleIdentifier:(NSString *)bundleIdentifier limit:(NSUInteger)limit;
+ (BOOL)clearEventsForBundleIdentifier:(NSString *)bundleIdentifier error:(NSError * _Nullable * _Nullable)error;
@end

NS_ASSUME_NONNULL_END
