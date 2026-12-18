#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface FLEXingStartupReportBuilder : NSObject
+ (NSString *)summaryForEvents:(NSArray<NSDictionary *> *)events bundleIdentifier:(NSString *)bundleIdentifier;
@end

NS_ASSUME_NONNULL_END
