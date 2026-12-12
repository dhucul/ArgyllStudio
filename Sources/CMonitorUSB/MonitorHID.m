#import "MonitorHID.h"
#import <IOKit/hid/IOHIDLib.h>

@interface MeterReports : NSObject
@property NSCondition *condition;
@property NSData *reply;
@property BOOL waiting;
@property BOOL sending;
@property IOReturn sendResult;
@property (nonatomic, copy) NSData *outgoing;
@property BOOL disconnected;
@property BOOL failed;
@end
@implementation MeterReports
@end

static NSError *HIDError(NSString *message) {
    return [NSError errorWithDomain:@"MonitorHID" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static void InputReport(void *context, IOReturn result, void *sender, IOHIDReportType type,
                        uint32_t reportID, uint8_t *bytes, CFIndex length) {
    MeterReports *state = (__bridge MeterReports *)context;
    [state.condition lock];
    if (state.waiting) {
        if (result == kIOReturnSuccess && length == 64) {
            state.reply = [NSData dataWithBytes:bytes length:64];
        } else {
            state.failed = YES;
        }
        state.waiting = NO;
        [state.condition signal];
    }
    [state.condition unlock];
}

static void OutputSent(void *context, IOReturn result, void *sender, IOHIDReportType type,
                       uint32_t reportID, uint8_t *bytes, CFIndex length) {
    MeterReports *state = (__bridge MeterReports *)context;
    [state.condition lock];
    state.sending = NO;
    state.sendResult = result;
    state.outgoing = nil;
    if (result != kIOReturnSuccess) state.failed = YES;
    [state.condition signal];
    [state.condition unlock];
}

static void DeviceRemoved(void *context, IOReturn result, void *sender) {
    MeterReports *state = (__bridge MeterReports *)context;
    [state.condition lock];
    state.disconnected = YES;
    [state.condition signal];
    [state.condition unlock];
}

@implementation MonitorHID {
    IOHIDDeviceRef _device;
    MeterReports *_reports;
}

- (instancetype)initWithVendor:(uint16_t)vendor product:(uint16_t)product error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    IOHIDManagerRef manager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    NSDictionary *match = @{@kIOHIDVendorIDKey:@(vendor), @kIOHIDProductIDKey:@(product)};
    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)match);
    NSSet *devices = CFBridgingRelease(IOHIDManagerCopyDevices(manager));
    IOHIDDeviceRef device = (__bridge IOHIDDeviceRef)devices.anyObject;
    if (devices.count == 1) CFRetain(device);
    CFRelease(manager);
    if (devices.count != 1) {
        if (error) *error = HIDError(devices.count ? @"Connect just one USB colorimeter for the native session." : @"The USB colorimeter is disconnected.");
        return nil;
    }
    IOReturn result = IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) {
        CFRelease(device);
        if (error) *error = HIDError([NSString stringWithFormat:@"macOS could not open the USB colorimeter (0x%08x).", result]);
        return nil;
    }
    NSMutableData *buffer = [NSMutableData dataWithLength:64];
    MeterReports *reports = [MeterReports new];
    reports.condition = [NSCondition new];
    IOHIDDeviceRegisterInputReportCallback(device, buffer.mutableBytes, buffer.length, InputReport, (__bridge void *)reports);
    IOHIDDeviceRegisterRemovalCallback(device, DeviceRemoved, (__bridge void *)reports);
    IOHIDDeviceSetDispatchQueue(device, dispatch_queue_create("local.argyllstudio.i1display", DISPATCH_QUEUE_SERIAL));
    IOHIDDeviceSetCancelHandler(device, ^{
        IOHIDDeviceClose(device, kIOHIDOptionsTypeNone);
        CFRelease(device);
        (void)buffer;
        (void)reports;
    });
    _device = device;
    _reports = reports;
    IOHIDDeviceActivate(device);
    return self;
}

- (void)dealloc {
    if (_device) IOHIDDeviceCancel(_device);
}

- (NSData *)exchange:(NSData *)report timeout:(NSTimeInterval)timeout error:(NSError **)error {
    if (report.length != 64 || !isfinite(timeout) || timeout <= 0) {
        if (error) *error = HIDError(@"Invalid colorimeter output report.");
        return nil;
    }
    [_reports.condition lock];
    if (_reports.disconnected || _reports.failed) {
        [_reports.condition unlock];
        if (error) *error = HIDError(@"The USB colorimeter connection was interrupted. Start a new session.");
        return nil;
    }
    if (_reports.waiting || _reports.sending) {
        [_reports.condition unlock];
        if (error) *error = HIDError(@"A colorimeter exchange is already in progress.");
        return nil;
    }
    // The cancel handler retains the context and any outstanding report until callbacks drain.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    _reports.outgoing = report;
    NSData *outgoing = _reports.outgoing;
    _reports.sending = YES;
    _reports.sendResult = kIOReturnTimeout;
    _reports.reply = nil;
    _reports.waiting = YES;
    [_reports.condition unlock];
    IOReturn queued = IOHIDDeviceSetReportWithCallback(_device, kIOHIDReportTypeOutput, 9,
        outgoing.bytes, outgoing.length, timeout * 1000.0, OutputSent, (__bridge void *)_reports);
    [_reports.condition lock];
    if (queued != kIOReturnSuccess) {
        _reports.sending = NO;
        _reports.failed = YES;
        _reports.sendResult = queued;
        _reports.outgoing = nil;
    }
    while ((_reports.sending || _reports.waiting) && !_reports.failed && !_reports.disconnected) {
        if (![_reports.condition waitUntilDate:deadline]) break;
    }
    BOOL done = !_reports.sending && !_reports.waiting;
    NSData *reply = done && !_reports.failed && !_reports.disconnected ? _reports.reply : nil;
    IOReturn sent = _reports.sendResult;
    if (sent == kIOReturnSuccess && !reply) sent = done ? kIOReturnError : kIOReturnTimeout;
    _reports.waiting = NO;
    _reports.failed = reply == nil;
    BOOL disconnected = _reports.disconnected;
    [_reports.condition unlock];
    if (!reply && error) *error = HIDError(disconnected ? @"The USB colorimeter disconnected."
                    : [NSString stringWithFormat:@"The USB colorimeter did not complete its HID exchange (0x%08x).", sent]);
    return reply;
}
@end
