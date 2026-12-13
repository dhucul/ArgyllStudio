#import "SpectroKitSpot.h"
#import <dlfcn.h>

// Load the private framework only in the helper, on explicit request.
@protocol ASHLDriver <NSObject>
- (NSDictionary *)calibration;
- (NSDictionary *)diffuserPosition;
@end

@protocol ASSpectro <NSObject>
+ (NSArray *)connectedDevices;
+ (NSArray *)connectedDevicesWithDisplayType:(NSString *)displayType;
- (NSString *)deviceManufacturerString;
- (NSString *)deviceModelString;
- (NSString *)serialNumber;
- (BOOL)setupOK;
- (id<ASHLDriver>)CalibriteDeviceReference;
- (BOOL)measureLxy1931withDict:(NSDictionary **)result;
- (int)close;
@end

static NSDictionary *failure(NSString *message) {
    return @{@"error": message};
}

static NSDictionary *readMeter(id<ASSpectro> meter, BOOL measure, NSString *displayType) {
    if (![meter setupOK] || ![meter serialNumber].length) {
        return failure(@"SpectroKit could not prepare the Display Plus HL. Quit other meter apps and reconnect it.");
    }
    id<ASHLDriver> driver = [meter CalibriteDeviceReference];
    NSNumber *position = [driver diffuserPosition][@"result"][@"diffuserPosition"];
    if (![position isKindOfClass:NSNumber.class] || ![position isEqualToNumber:@0]) {
        return failure(@"Check that the Display Plus HL diffuser is swung away from the lens.");
    }
    NSString *edr = [driver calibration][@"currentCalibration"][@"name"];
    if (![edr isKindOfClass:NSString.class] || !edr.length) {
        return failure(@"SpectroKit did not identify its display correction.");
    }
    if (displayType) {
        // All custom files report "CustomEDR". Only the active parser's
        // descriptor identifies which of the Apple spectra actually loaded.
        NSString *active = [(NSObject *)driver valueForKeyPath:@"edrManager.currentParser.descriptor.comment"];
        if (![edr isEqualToString:@"CustomEDR"] || ![displayType isEqualToString:active]) {
            return failure(@"SpectroKit did not activate typeA.edr for Studio Display XDR. The reading was cancelled.");
        }
        edr = [active stringByAppendingPathExtension:@"edr"];
    }
    NSMutableDictionary *reply = [@{@"serial": [meter serialNumber], @"edr": edr} mutableCopy];
    if (measure) {
        NSDictionary *sample = nil;
        if (![meter measureLxy1931withDict:&sample] || ![sample[@"Status"] isEqual:@0]) {
            return failure(@"SpectroKit could not read the patch. Check the meter and retry.");
        }
        for (NSString *key in @[@"L", @"x", @"y"]) {
            NSNumber *number = sample[key];
            if (![number isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()
                || !isfinite(number.doubleValue)) {
                // Preserve the verified identity. The decoder can then distinguish an
                // incomplete sample from a changed meter or failed device operation.
                return reply;
            }
            reply[key] = number;
        }
    }
    return reply;
}

NSDictionary *ASReadSpectroKit(BOOL measure, NSString *displayType) {
    NSString *unavailable = @"This macOS version lacks a compatible SpectroKit reader. Turn off SpectroKit to use the native reader.";
    @try {
        if (!dlopen("/System/Library/PrivateFrameworks/SpectroKit.framework/SpectroKit", RTLD_LOCAL | RTLD_LAZY)) {
            return failure(unavailable);
        }
        Class<ASSpectro> spectro = NSClassFromString(@"Spectro");
        SEL selector = displayType ? @selector(connectedDevicesWithDisplayType:) : @selector(connectedDevices);
        if (![spectro respondsToSelector:selector]) return failure(unavailable);
        NSArray *devices = displayType ? [spectro connectedDevicesWithDisplayType:displayType] : [spectro connectedDevices];
        @try {
            id<ASSpectro> selected = nil;
            for (id<ASSpectro> device in devices) {
                if (![[device deviceManufacturerString] isEqualToString:@"Calibrite"] ||
                    ![[device deviceModelString] isEqualToString:@"Display Plus HL"]) continue;
                if (selected) return failure(@"Connect only one Display Plus HL for a SpectroKit reading.");
                selected = device;
            }
            if (!selected) return failure(@"SpectroKit found no Display Plus HL. Connect it and quit other meter apps.");
            return readMeter(selected, measure, displayType);
        } @finally {
            for (id<ASSpectro> device in devices) [device close];
        }
    } @catch (NSException *exception) {
        return failure(unavailable);
    }
}
