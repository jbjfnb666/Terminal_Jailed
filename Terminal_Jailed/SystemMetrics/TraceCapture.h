#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TraceCapture : NSObject

+ (void)captureWithCompletion:(void (^)(NSURL * _Nullable traceURL, NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
