#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MonitorHID : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithVendor:(uint16_t)vendor product:(uint16_t)product
                                   error:(NSError **)error NS_SWIFT_NAME(init(vendor:product:));
- (nullable NSData *)exchange:(NSData *)report timeout:(NSTimeInterval)timeout
                        error:(NSError **)error NS_SWIFT_NAME(exchange(_:timeout:));
@end

NS_ASSUME_NONNULL_END
