#import "ProcessMetricSampler.h"
#import <dlfcn.h>
#import <objc/message.h>

static NSString * const ProcessMetricSamplerErrorDomain = @"ProcessMetricSampler";

@implementation ProcessMetricSampler

+ (NSError *)errorWithDescription:(NSString *)description {
    return [NSError errorWithDomain:ProcessMetricSamplerErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

+ (NSDictionary<NSString *, id> *)sectionWithIdentifier:(NSString *)identifier
                                             metricClass:(NSString *)metricClassName
                                       processIdentifier:(int32_t)processIdentifier {
    Class metricClass = NSClassFromString(metricClassName);
    Class proxyMetricClass = NSClassFromString(@"MXMProxyMetric");
    Class proxyProbeClass = NSClassFromString(@"MXMProxyProbe");
    if (!metricClass || !proxyMetricClass || !proxyProbeClass) {
        return @{ @"identifier": identifier, @"samples": @[] };
    }

    id allocatedMetric = ((id (*)(id, SEL))objc_msgSend)(
        (id)metricClass, sel_registerName("alloc")
    );
    id metric = ((id (*)(id, SEL, int32_t))objc_msgSend)(
        allocatedMetric,
        sel_registerName("initWithProcessIdentifier:"),
        processIdentifier
    );

    id allocatedProxyMetric = ((id (*)(id, SEL))objc_msgSend)(
        (id)proxyMetricClass, sel_registerName("alloc")
    );
    id proxyMetric = ((id (*)(id, SEL, id))objc_msgSend)(
        allocatedProxyMetric,
        sel_registerName("initWithMetric:"),
        metric
    );

    id allocatedProxyProbe = ((id (*)(id, SEL))objc_msgSend)(
        (id)proxyProbeClass, sel_registerName("alloc")
    );
    id proxyProbe = ((id (*)(id, SEL, id))objc_msgSend)(
        allocatedProxyProbe,
        sel_registerName("initWithProxyMetric:"),
        proxyMetric
    );

    NSUInteger stopReason = 0;
    id data = ((id (*)(id, SEL, double, NSUInteger *))objc_msgSend)(
        proxyProbe,
        sel_registerName("sampleWithTimeout:stopReason:"),
        0.75,
        &stopReason
    );
    NSArray *samples = [data respondsToSelector:sel_registerName("samples")]
        ? ((id (*)(id, SEL))objc_msgSend)(data, sel_registerName("samples"))
        : @[];

    NSMutableArray<NSDictionary<NSString *, id> *> *normalized = [NSMutableArray array];
    for (id sample in samples) {
        id tag = [sample respondsToSelector:sel_registerName("tag")]
            ? ((id (*)(id, SEL))objc_msgSend)(sample, sel_registerName("tag"))
            : nil;
        NSString *tagName = [tag respondsToSelector:sel_registerName("domainNameString")]
            ? ((id (*)(id, SEL))objc_msgSend)(tag, sel_registerName("domainNameString"))
            : [tag description];
        NSNumber *value = [sample respondsToSelector:sel_registerName("asNumberValue")]
            ? ((id (*)(id, SEL))objc_msgSend)(sample, sel_registerName("asNumberValue"))
            : nil;
        id unit = [sample respondsToSelector:sel_registerName("unit")]
            ? ((id (*)(id, SEL))objc_msgSend)(sample, sel_registerName("unit"))
            : nil;
        NSString *unitSymbol = [unit respondsToSelector:sel_registerName("symbol")]
            ? ((id (*)(id, SEL))objc_msgSend)(unit, sel_registerName("symbol"))
            : @"";

        if (tagName.length > 0 && value) {
            [normalized addObject:@{
                @"tag": tagName,
                @"value": value,
                @"unit": unitSymbol ?: @"",
            }];
        }
    }

    [normalized sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [left[@"tag"] compare:right[@"tag"]];
    }];
    return @{ @"identifier": identifier, @"samples": normalized };
}

+ (void)fetchForProcessIdentifier:(int32_t)processIdentifier
                        completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/MetricMeasurement.framework/MetricMeasurement",
            RTLD_NOW
        );
        if (!handle) {
            NSError *error = [self errorWithDescription:@"MetricMeasurement is unavailable on this device."];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }

        @try {
            NSArray *sections = @[
                [self sectionWithIdentifier:@"cpu"
                                metricClass:@"MXMCPUMetric"
                          processIdentifier:processIdentifier],
                [self sectionWithIdentifier:@"memory"
                                metricClass:@"MXMMemoryMetric"
                          processIdentifier:processIdentifier],
                [self sectionWithIdentifier:@"disk"
                                metricClass:@"MXMDiskMetric"
                          processIdentifier:processIdentifier],
                [self sectionWithIdentifier:@"network"
                                metricClass:@"MXMNetworkMetric"
                          processIdentifier:processIdentifier],
            ];

            NSUInteger sampleCount = 0;
            for (NSDictionary *section in sections) {
                sampleCount += [section[@"samples"] count];
            }
            if (sampleCount == 0) {
                NSError *error = [self errorWithDescription:
                    @"No metrics were returned. The process may have exited or may be protected."];
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
                return;
            }

            dispatch_async(dispatch_get_main_queue(), ^{ completion(sections, nil); });
        } @catch (NSException *exception) {
            NSError *error = [self errorWithDescription:
                exception.reason ?: @"Metric collection failed."];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
        }
    });
}

@end
