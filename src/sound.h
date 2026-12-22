// Sound: which speakers and which microphone this Mac uses, and how loud. Main thread only.
#import "engine.h"
#import <CoreAudio/CoreAudio.h>

NS_ASSUME_NONNULL_BEGIN

@interface DMSoundDevice : NSObject
@property (readonly) AudioObjectID deviceID;
@property (readonly) NSString *name;
@property (readonly) NSString *connection;
@end

// One side of the sound: what plays it, or what records it.
@interface DMSound : NSObject
@property (class, readonly) DMSound *speakers;
@property (class, readonly) DMSound *microphones;

@property (readonly) NSArray<DMSoundDevice *> *devices;
// The device macOS uses. Setting it switches.
@property (nonatomic) AudioObjectID chosen;
// 0 to 100, below 0 when there is no reading.
@property (nonatomic) double volume;
@property (readonly) BOOL canMute;
@property (nonatomic) BOOL muted;
// YES until a newly chosen monitor has answered.
@property (readonly) BOOL reading;
@property (readonly, nullable) NSString *problem;
// Asks a monitor again, because its own buttons and the volume keys change it too.
- (void)refresh;
@end

NS_ASSUME_NONNULL_END
