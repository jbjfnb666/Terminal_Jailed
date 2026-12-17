#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ProcessMetricSampler : NSObject

+ (void)fetchForProcessIdentifier:(int32_t)processIdentifier
                        completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> * _Nullable sections,
                                             NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
