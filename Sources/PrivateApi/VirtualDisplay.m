#import "private.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain) dispatch_queue_t queue;
@property (retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property (retain) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly) CGDirectDisplayID displayID;
@end

static CGVirtualDisplay *ownedDisplays[2]; // Indexed by hiDPI
static const uint32_t vendor = 0xA3A0, product = 1;

bool isParkingDisplay(uint32_t displayId) {
    return CGDisplayVendorNumber(displayId) == vendor && CGDisplayModelNumber(displayId) == product;
}

static BOOL supportsSelectors(Class cls, NSArray<NSString *> *selectors) {
    for (NSString *name in selectors) {
        if (!class_getInstanceMethod(cls, NSSelectorFromString(name))) return NO;
    }
    return YES;
}

static void releaseObject(id object) {
#if !__has_feature(objc_arc)
    [object release];
#else
    (void)object;
#endif
}

uint32_t startOwnedVirtualDisplay(bool hiDPI) {
    if (ownedDisplays[hiDPI]) return ownedDisplays[hiDPI].displayID;
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptorClass || !modeClass || !settingsClass || !displayClass ||
        !supportsSelectors(descriptorClass, @[@"setQueue:", @"setName:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
                                              @"setVendorID:", @"setProductID:", @"setSerialNum:", @"setSizeInMillimeters:"]) ||
        !supportsSelectors(modeClass, @[@"initWithWidth:height:refreshRate:"]) ||
        !supportsSelectors(settingsClass, @[@"setHiDPI:", @"setModes:"]) ||
        !supportsSelectors(displayClass, @[@"initWithDescriptor:", @"applySettings:", @"displayID"])) {
        return 0;
    }

    const unsigned width = 2880, height = 1800;
    CGVirtualDisplayDescriptor *descriptor = [(CGVirtualDisplayDescriptor *)[descriptorClass alloc] init];
    CGVirtualDisplayMode *mode = [(CGVirtualDisplayMode *)[modeClass alloc] initWithWidth:width height:height refreshRate:60.0];
    CGVirtualDisplaySettings *settings = [settingsClass new];
    if (!descriptor || !mode || !settings) {
        releaseObject(descriptor);
        releaseObject(mode);
        releaseObject(settings);
        return 0;
    }
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = @"AeroSpace Parking";
    // The mode is in points. macOS runs it at 2x only if the display has the pixels for it
    descriptor.maxPixelsWide = hiDPI ? width * 2 : width;
    descriptor.maxPixelsHigh = hiDPI ? height * 2 : height;
    descriptor.vendorID = vendor;
    descriptor.productID = product;
    descriptor.serialNum = hiDPI ? 2 : 1;
    descriptor.sizeInMillimeters = CGSizeMake(width * 0.26, height * 0.26);
    settings.hiDPI = hiDPI;
    settings.modes = @[mode];

    CGVirtualDisplay *display = [(CGVirtualDisplay *)[displayClass alloc] initWithDescriptor:descriptor];
    BOOL applied = [display applySettings:settings];
    releaseObject(descriptor);
    releaseObject(mode);
    releaseObject(settings);
    if (!applied || !display.displayID) {
        releaseObject(display);
        return 0;
    }
    ownedDisplays[hiDPI] = display;
    return display.displayID;
}

void stopOwnedVirtualDisplays(void) {
    for (int i = 0; i < 2; i++) {
        releaseObject(ownedDisplays[i]);
        ownedDisplays[i] = nil;
    }
}
