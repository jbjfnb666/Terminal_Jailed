#import "TraceCapture.h"
#import <dlfcn.h>
#import <objc/message.h>

@implementation TraceCapture

+ (NSDictionary *)traceConfiguration {
    return @{
        @"traceTemplate": @"PTTraceConfigTraceTemplateProfile",
        @"traceName": @"MXMiOSProcessList",
        @"traceDurationSecs": @1,
        @"traceTimeoutS": @10,
        @"compressWhenFinished": @NO,
        @"includeOSLogs": @NO,
        @"includeOSSignposts": @NO,
        @"skipNotification": @YES,
        @"symbolicate": @NO,
    };
}

+ (NSError *)err:(NSString *)description {
    return [NSError errorWithDomain:@"MetriciOSPoC" code:1 userInfo:@{NSLocalizedDescriptionKey: description}];
}

+ (void)finish:(void (^)(NSURL *, NSError *))completion url:(NSURL *)url error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(url, error);
    });
}

+ (void)captureWithCompletion:(void (^)(NSURL *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/MetricMeasurement.framework/MetricMeasurement", RTLD_NOW
        );
        
        Class managerClass = NSClassFromString(@"MXMProxyServiceManager");
        if (!managerClass) {
            [self finish:completion url:nil error:[self err:@"MXMProxyServiceManager is unavailable"]];
            return;
        }

        id manager = ((id (*)(id, SEL))objc_msgSend)((id)managerClass, sel_registerName("shared"));
        
        if (!manager) {
            [self finish:completion url:nil error:[self err:@"helper manager could not be created"]];
            return;
        }

        void (^startReply)(BOOL, id, id, id) = ^(BOOL ok, id a, id b, id c) {
            if (!ok) {
                [self finish:completion url:nil error:[self err:@"MetricMeasurementHelper rejected the trace start request"]];
                return;
            }

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                ^{
                    void (^stopReply)(id, id, id, id, id, id, id) =
                        ^(id valueURL, id valueToken, id c, id d, id e, id f, id g) {
                            if (![valueURL isKindOfClass:[NSURL class]] || ![valueToken isKindOfClass:[NSString class]]) {
                                [self finish:completion url:nil error:[self err:@"helper did not return a trace URL and sandbox token"]];
                                return;
                            }

                            typedef int64_t (*SandboxExtensionConsume)(const char *);
                            SandboxExtensionConsume consume = (SandboxExtensionConsume)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
                            if (!consume || consume([(NSString *)valueToken UTF8String]) < 0) {
                                [self finish:completion url:nil error:[self err:@"the returned sandbox extension could not be consumed"]];
                                return;
                            }

                            NSURL *documents = [[[NSFileManager defaultManager]
                                URLsForDirectory:NSDocumentDirectory
                                inDomains:NSUserDomainMask] firstObject];
                            NSURL *destination = [documents URLByAppendingPathComponent:@"latest.atrc"];
                            [[NSFileManager defaultManager] removeItemAtURL:destination error:nil];

                            NSError *copyError = nil;
                            if (![[NSFileManager defaultManager] copyItemAtURL:valueURL
                                                                         toURL:destination
                                                                         error:&copyError]) {
                                [self finish:completion url:nil error:copyError];
                                return;
                            }

                            [self finish:completion url:destination error:nil];
                        };

                    ((void (*)(id, SEL, id))objc_msgSend)(
                        manager, sel_registerName("_stopPerformanceTrace:"), stopReply
                    );
                }
            );
        };

        ((void (*)(id, SEL, id, id))objc_msgSend)(
            manager,
            sel_registerName("_startPerformanceTrace:response:"),
            [self traceConfiguration],
            startReply
        );
    });
}

@end
