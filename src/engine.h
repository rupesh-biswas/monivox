// The engine: finds screens, reads the room light, sets brightness and warmth.
// Main thread only.
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// One setting that a monitor keeps itself, such as its contrast.
@interface DMOption : NSObject
@property (readonly) NSString *code;
@property (readonly) NSString *title;
@property (readonly) NSInteger value;
@property (readonly) NSInteger most;
// Above 0 when it moves in steps of this size.
@property (readonly) NSInteger step;
// Values to pick from, nil for a plain number.
@property (readonly, nullable) NSArray<NSNumber *> *choices;
// Its value before the first change made here, nil while unchanged.
@property (readonly, nullable) NSNumber *before;
- (NSString *)nameOf:(NSNumber *)value;
@end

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
@property (readonly, nullable) NSString *highest;
@property (readonly, nullable) NSString *setting;
@property (readonly, nullable) NSString *before;
@property (readonly, nullable) NSString *problem;
@property (readonly) double percent;
@property (readonly) double lowestPercent;
@property (readonly) NSInteger warmth;
@property (readonly) BOOL trueTone;
// nil until readOptions has an answer.
@property (readonly, nullable) NSArray<DMOption *> *options;
@end

typedef NS_ENUM(NSInteger, DMMode) {
    // All screens equally bright.
    DMModeMatch,
    // Every screen as bright as it can be in this room, whatever the others do.
    DMModeBest,
    // Every screen has the settings from before this app.
    DMModeDefault,
};

@interface DMEngine : NSObject
@property (class, readonly) DMEngine *shared;
@property (class, readonly) NSNotificationName changed;

@property (readonly) NSArray<DMScreen *> *screens;
// The app sets the screens now. NO without a monitor and at Default.
@property (readonly) BOOL matching;
// At least one screen is off.
@property (readonly) BOOL asleep;
@property (readonly) BOOL fading;
@property (readonly) BOOL waiting;
// Room light, below 0 when there is no reading.
@property (readonly) double lux;
@property (readonly) double nits;
@property (readonly) double lowestNits;
@property (readonly) double highestNits;
@property (readonly, nullable) NSString *limitingScreen;
@property (nonatomic) BOOL autoOn;
@property (nonatomic) DMMode mode;
// How slowly Auto Brightness reacts: 1 is recommended, 2 takes twice as long.
@property (nonatomic) double pace;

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
- (void)setTrueTone:(BOOL)on;
- (void)readOptions:(NSString *)name;
- (void)setOption:(NSString *)code to:(NSInteger)value forScreen:(NSString *)name;
- (void)setAutomatically:(NSString *)name;
- (void)setAllAutomatically;
// Docks a screen to the nearest free side of another one, in points with y up. NO when macOS refuses.
- (BOOL)moveScreen:(CGDirectDisplayID)display by:(NSSize)distance;
// Reads one setting of a monitor by hex VCP code, or sets it first. Waits for earlier requests. -1 without an answer.
- (void)monitor:(NSString *)name setting:(NSString *)code to:(nullable NSNumber *)value then:(void (^)(int now, int most))done;
@end

NS_ASSUME_NONNULL_END
