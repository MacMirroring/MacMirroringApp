#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Narrow wrapper over CoreGraphics' undocumented CGVirtualDisplay classes.
/// Creating an instance creates a real display on the live desktop.
@interface MMVirtualDisplay : NSObject

/// True when all four private classes and every selector we use are present.
+ (BOOL)isSupported;

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                               serial:(uint32_t)serial
                      sizeMillimeters:(CGSize)size
                         logicalWidth:(uint32_t)width
                        logicalHeight:(uint32_t)height
                          refreshRate:(double)refreshRate
                          onTerminate:(void (^)(void))onTerminate;

/// 0 if creation failed.
@property (nonatomic, readonly) CGDirectDisplayID displayID;

/// Reapply settings to this display only; keeps its identity and owner alive.
- (BOOL)setPortrait:(BOOL)portrait;
- (BOOL)setLogicalWidth:(uint32_t)width height:(uint32_t)height;

/// Drops the strong reference to the CGVirtualDisplay. Idempotent.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
