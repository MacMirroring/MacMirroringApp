#import "VirtualDisplayBridge.h"

// Private declarations, confirmed by runtime introspection. Kept out of the header.
@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic) uint32_t serialNumber;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic, strong) dispatch_queue_t queue;
// The real argument list is unverified, so both are unsafe_unretained: a wrong
// guess must never make ARC retain or release whatever is passed.
@property (nonatomic, copy, nullable) void (^terminationHandler)(__unsafe_unretained id, __unsafe_unretained id);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, strong) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

static const uint32_t kMobileViewportMaxLogicalSide = 1376;

@implementation MMVirtualDisplay {
    id _display;
    dispatch_queue_t _queue;
    uint32_t _width, _height;
    double _refreshRate;
    BOOL _portrait;
    uint32_t _currentWidth, _currentHeight;
}

+ (BOOL)isSupported {
    Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class display = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptor || !mode || !settings || !display) return NO;

    SEL descriptorSelectors[] = {
        @selector(setName:), @selector(setVendorID:), @selector(setProductID:),
        @selector(setSerialNum:), @selector(setSerialNumber:), @selector(setSizeInMillimeters:),
        @selector(setMaxPixelsWide:), @selector(setMaxPixelsHigh:), @selector(setQueue:),
        @selector(setTerminationHandler:),
    };
    for (size_t i = 0; i < sizeof(descriptorSelectors) / sizeof(SEL); i++) {
        if (![descriptor instancesRespondToSelector:descriptorSelectors[i]]) return NO;
    }
    if (![mode instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) return NO;
    if (![settings instancesRespondToSelector:@selector(setModes:)]) return NO;
    if (![settings instancesRespondToSelector:@selector(setHiDPI:)]) return NO;
    if (![display instancesRespondToSelector:@selector(initWithDescriptor:)]) return NO;
    if (![display instancesRespondToSelector:@selector(applySettings:)]) return NO;
    if (![display instancesRespondToSelector:@selector(displayID)]) return NO;
    return YES;
}

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                               serial:(uint32_t)serial
                      sizeMillimeters:(CGSize)size
                         logicalWidth:(uint32_t)width
                        logicalHeight:(uint32_t)height
                          refreshRate:(double)refreshRate
                          onTerminate:(void (^)(void))onTerminate {
    self = [super init];
    if (!self) return nil;
    if (![MMVirtualDisplay isSupported]) return nil;

    _queue = dispatch_queue_create("com.macmirroring.virtual-display", DISPATCH_QUEUE_SERIAL);

    CGVirtualDisplayDescriptor *descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    descriptor.name = name;
    descriptor.vendorID = vendorID;
    descriptor.productID = productID;
    descriptor.serialNum = serial;
    descriptor.serialNumber = serial;
    descriptor.sizeInMillimeters = size;
    // A phone can connect before final canvas layout, then need a larger mode.
    // Keep room for the whole mobile viewport range (1376 logical points),
    // while preserving larger initial modes used by the Mac viewer.
    uint32_t maxRetinaPixels = MAX(kMobileViewportMaxLogicalSide, MAX(width, height)) * 2;
    descriptor.maxPixelsWide = maxRetinaPixels;
    descriptor.maxPixelsHigh = maxRetinaPixels;
    descriptor.queue = _queue;
    void (^handler)(void) = [onTerminate copy];
    descriptor.terminationHandler = ^(__unsafe_unretained id a, __unsafe_unretained id b) {
        (void)a; (void)b;
        if (handler) dispatch_async(dispatch_get_main_queue(), handler);
    };

    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    if (!display) return nil;

    CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:width height:height refreshRate:refreshRate];
    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.hiDPI = 1;
    CGVirtualDisplayMode *portrait = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:height height:width refreshRate:refreshRate];
    settings.modes = @[mode, portrait];
    if (![display applySettings:settings]) return nil;
    if (display.displayID == 0) return nil;

    _currentWidth = width; _currentHeight = height; _width = width; _height = height; _refreshRate = refreshRate; _portrait = height > width;
    _display = display;
    return self;
}

- (CGDirectDisplayID)displayID {
    id display = _display;
    return display ? ((CGVirtualDisplay *)display).displayID : 0;
}

- (BOOL)applyWidth:(uint32_t)width height:(uint32_t)height {
    uint32_t maxLogicalSide = MAX(kMobileViewportMaxLogicalSide, MAX(_width, _height));
    if (!_display || width < 320 || height < 320 || width > maxLogicalSide || height > maxLogicalSide) return NO;
    CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:width height:height refreshRate:_refreshRate];
    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.hiDPI = 1; settings.modes = @[mode];
    return [(CGVirtualDisplay *)_display applySettings:settings];
}
- (BOOL)setLogicalWidth:(uint32_t)width height:(uint32_t)height {
    if (!_display) return NO;
    if ([self applyWidth:width height:height]) {
        _currentWidth = width; _currentHeight = height; _portrait = height > width; return YES;
    }
    [self applyWidth:_currentWidth height:_currentHeight];
    return NO;
}
- (BOOL)setPortrait:(BOOL)portrait {
    uint32_t shortSide = MIN(_width, _height), longSide = MAX(_width, _height);
    return [self setLogicalWidth:portrait ? shortSide : longSide height:portrait ? longSide : shortSide];
}

- (void)invalidate {
    _display = nil;
}

@end
