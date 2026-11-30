#import "MonitorUSB.h"
#import <IOUSBHost/IOUSBHost.h>
#import <IOKit/IOKitLib.h>

static NSError *TransportError(NSString *message) {
    return [NSError errorWithDomain:@"MonitorUSB" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL PropertyMatches(io_service_t service, CFStringRef key, uint16_t expected) {
    id value = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0));
    return [value isKindOfClass:[NSNumber class]] && [value unsignedIntValue] == expected;
}

@implementation MonitorUSB {
    IOUSBHostInterface *_interface;
    IOUSBHostPipe *_input;
}

- (instancetype)initWithVendor:(uint16_t)vendor product:(uint16_t)product error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    io_iterator_t matches = IO_OBJECT_NULL;
    kern_return_t result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &matches);
    if (result != KERN_SUCCESS) {
        if (error) *error = TransportError(@"macOS could not enumerate meter interfaces.");
        return nil;
    }
    io_service_t service = IO_OBJECT_NULL;
    BOOL duplicate = NO;
    for (io_service_t candidate; (candidate = IOIteratorNext(matches)) != IO_OBJECT_NULL;) {
        BOOL matching = PropertyMatches(candidate, CFSTR("idVendor"), vendor)
            && PropertyMatches(candidate, CFSTR("idProduct"), product)
            && PropertyMatches(candidate, CFSTR("bInterfaceNumber"), 0);
        if (matching && !service) {
            service = candidate;
        } else {
            IOObjectRelease(candidate);
            if (matching) { duplicate = YES; break; }
        }
    }
    IOObjectRelease(matches);
    if (duplicate) {
        IOObjectRelease(service);
        if (error) *error = TransportError(@"Connect one meter of this model for the native session.");
        return nil;
    }
    if (!service) {
        if (error) *error = TransportError(@"The meter is disconnected.");
        return nil;
    }
    _interface = [[IOUSBHostInterface alloc] initWithIOService:service options:0 queue:nil error:error interestHandler:nil];
    IOObjectRelease(service);
    if (!_interface) return nil;
    _input = [_interface copyPipeWithAddress:0x81 error:error];
    if (!_input) return nil;
    return self;
}

- (void)dealloc {
    _input = nil;
    [_interface destroy];
}

- (NSData *)readControl:(uint8_t)request length:(uint16_t)length error:(NSError **)error {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    IOUSBDeviceRequest command = {.bmRequestType = 0xc0, .bRequest = request, .wLength = length};
    NSUInteger count = 0;
    if (![_interface sendDeviceRequest:command data:data bytesTransferred:&count completionTimeout:2 error:error]) return nil;
    data.length = count;
    return data;
}

- (BOOL)writeControl:(uint8_t)request payload:(NSData *)payload error:(NSError **)error {
    if (payload.length > UINT16_MAX) {
        if (error) *error = TransportError(@"The meter control payload exceeds the USB transfer limit.");
        return NO;
    }
    IOUSBDeviceRequest command = {.bmRequestType = 0x40, .bRequest = request, .wLength = (uint16_t)payload.length};
    NSUInteger count = 0;
    NSMutableData *data = [payload mutableCopy];
    if (![_interface sendDeviceRequest:command data:data bytesTransferred:&count completionTimeout:2 error:error]) return NO;
    if (count == payload.length) return YES;
    if (error) *error = TransportError(@"The meter accepted only part of a USB command.");
    return NO;
}

- (NSData *)exchange:(uint8_t)request payload:(NSData *)payload
                length:(NSUInteger)length timeout:(NSTimeInterval)timeout error:(NSError **)error {
    // Queue the bulk transfer before issuing the command. The meter starts streaming immediately.
    NSMutableData *data = [NSMutableData dataWithLength:length];
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    __block NSUInteger received = 0;
    __block IOReturn status = kIOReturnError;
    if (![_input enqueueIORequestWithData:data completionTimeout:timeout error:error
                       completionHandler:^(IOReturn result, NSUInteger count) {
        status = result;
        received = count;
        dispatch_semaphore_signal(completed);
    }]) return nil;
    if (![self writeControl:request payload:payload error:error]) {
        [_input abortWithError:nil];
        return nil;
    }
    if (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 1) * NSEC_PER_SEC)))) {
        [_input abortWithError:nil];
        if (error) *error = TransportError(@"The meter did not complete its USB transfer.");
        return nil;
    }
    if (status != kIOReturnSuccess) {
        if (error) *error = [NSError errorWithDomain:NSMachErrorDomain code:status
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Meter USB transfer failed (0x%08x).", status]}];
        return nil;
    }
    data.length = received;
    return data;
}
@end
