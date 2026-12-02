#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface MonitorUSB : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithVendor:(uint16_t)vendor
                                 product:(uint16_t)product
                                   error:(NSError **)error NS_SWIFT_NAME(init(vendor:product:));
- (nullable NSData *)readControl:(uint8_t)request length:(uint16_t)length error:(NSError **)error
    NS_SWIFT_NAME(readControl(_:length:));
- (BOOL)writeControl:(uint8_t)request payload:(NSData *)payload error:(NSError **)error
    NS_SWIFT_NAME(writeControl(_:payload:));
- (nullable NSData *)exchange:(uint8_t)request payload:(NSData *)payload
                       length:(NSUInteger)length timeout:(NSTimeInterval)timeout error:(NSError **)error
    NS_SWIFT_NAME(exchange(_:payload:length:timeout:));
@end

NS_ASSUME_NONNULL_END
