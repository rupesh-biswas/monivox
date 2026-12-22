// Display Match engine: finds screens, reads the room light, sets brightness and warmth.
// Main thread only.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// One screen as it is right now. nil text means no reading.
@interface DMScreen : NSObject
@property (readonly) CGDirectDisplayID displayID;
@property (readonly) NSString *name;
@property (readonly) NSRect frame;
@property (readonly) BOOL builtIn;
@property (readonly) BOOL busy;
@property (readonly) BOOL softwareOnly;
@property (readonly) BOOL adjusted;
@property (readonly) NSString *connection;
@property (readonly) NSString *picture;
@property (readonly, nullable) NSString *setting;
@property (readonly, nullable) NSString *before;
@property (readonly, nullable) NSString *problem;
@property (readonly) double percent;
@property (readonly) double lowestPercent;
@property (readonly) NSInteger warmth;
@end

@interface DMEngine : NSObject
@property (class, readonly) DMEngine *shared;
@property (class, readonly) NSNotificationName changed;

@property (readonly) NSArray<DMScreen *> *screens;
@property (readonly) BOOL matching;
@property (readonly) BOOL fading;
@property (readonly) BOOL waiting;
// Room light, below 0 when there is no reading.
@property (readonly) double lux;
@property (readonly) double nits;
@property (readonly) double lowestNits;
@property (readonly) double highestNits;
@property (readonly, nullable) NSString *limitingScreen;
@property (nonatomic) BOOL autoOn;

+ (int)selfcheck;
- (BOOL)load;
- (BOOL)claimScreens;
- (void)start;
- (void)stop:(void (^)(void))done;
- (void)readMonitors;
- (void)pretendLux:(double)lux;
- (void)setAllNits:(double)nits;
- (void)setPercent:(double)percent forScreen:(NSString *)name;
- (void)setWarmth:(NSInteger)warmth forScreen:(NSString *)name;
- (void)setAutomatically:(NSString *)name;
@end

NS_ASSUME_NONNULL_END
