// macOS sets the volume of most devices itself. A monitor on HDMI or DisplayPort only takes it over DDC/CI.
#import "sound.h"
#import <AudioToolbox/AudioToolbox.h>

#define VOLUME_CODE @"62"

static BOOL get(AudioObjectID object, AudioObjectPropertySelector what, AudioObjectPropertyScope scope, void *value, UInt32 size) {
    AudioObjectPropertyAddress address = {what, scope, kAudioObjectPropertyElementMain};
    return AudioObjectHasProperty(object, &address) && AudioObjectGetPropertyData(object, &address, 0, NULL, &size, value) == noErr;
}

static BOOL can_set(AudioObjectID object, AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress address = {what, scope, kAudioObjectPropertyElementMain};
    Boolean allowed = false;
    return AudioObjectHasProperty(object, &address) && AudioObjectIsPropertySettable(object, &address, &allowed) == noErr && allowed;
}

static BOOL set(AudioObjectID object, AudioObjectPropertySelector what, AudioObjectPropertyScope scope, const void *value, UInt32 size) {
    AudioObjectPropertyAddress address = {what, scope, kAudioObjectPropertyElementMain};
    return AudioObjectSetPropertyData(object, &address, 0, NULL, size, value) == noErr;
}

static UInt32 number_of(AudioObjectID object, AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    UInt32 value = 0;
    return get(object, what, scope, &value, sizeof(value)) ? value : 0;
}

static NSString *name_of(AudioObjectID device) {
    CFStringRef name = NULL;
    return get(device, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name, sizeof(name)) && name ? CFBridgingRelease(name) : nil;
}

static NSString *connection_named(UInt32 transport) {
    switch (transport) {
        case kAudioDeviceTransportTypeBuiltIn: return @"Built in";
        case kAudioDeviceTransportTypeUSB: return @"USB";
        case kAudioDeviceTransportTypeDisplayPort: return @"DisplayPort";
        case kAudioDeviceTransportTypeHDMI: return @"HDMI";
        case kAudioDeviceTransportTypeThunderbolt: return @"Thunderbolt";
        case kAudioDeviceTransportTypeBluetooth:
        case kAudioDeviceTransportTypeBluetoothLE: return @"Bluetooth";
        case kAudioDeviceTransportTypeAirPlay: return @"AirPlay";
        case kAudioDeviceTransportTypeContinuityCaptureWired:
        case kAudioDeviceTransportTypeContinuityCaptureWireless: return @"iPhone or iPad";
        case kAudioDeviceTransportTypeAggregate:
        case kAudioDeviceTransportTypeAutoAggregate: return @"Several devices";
        case kAudioDeviceTransportTypeVirtual: return @"Software";
        default: return @"-";
    }
}

@interface DMSoundDevice ()
@property (readwrite) AudioObjectID deviceID;
@property (readwrite) NSString *name;
@property (readwrite) NSString *connection;
@end

@implementation DMSoundDevice
@end

@implementation DMSound {
    AudioObjectPropertyScope _scope;
    AudioObjectPropertySelector _default;
    NSMutableSet<NSNumber *> *_watched;
    AudioObjectID _switching;
    NSString *_refused;
    // The monitor that answered last, what it said, and the value still to send.
    NSString *_monitor;
    int _level;
    int _most;
    NSNumber *_wanted;
    BOOL _asking;
    BOOL _missed;
}

+ (DMSound *)speakers {
    static DMSound *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[DMSound alloc] initWithScope:kAudioObjectPropertyScopeOutput default:kAudioHardwarePropertyDefaultOutputDevice]; });
    return shared;
}

+ (DMSound *)microphones {
    static DMSound *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[DMSound alloc] initWithScope:kAudioObjectPropertyScopeInput default:kAudioHardwarePropertyDefaultInputDevice]; });
    return shared;
}

- (instancetype)initWithScope:(AudioObjectPropertyScope)scope default:(AudioObjectPropertySelector)selector {
    self = [super init];
    _scope = scope;
    _default = selector;
    _watched = [NSMutableSet set];
    [self watch:kAudioObjectSystemObject for:kAudioHardwarePropertyDevices scope:kAudioObjectPropertyScopeGlobal];
    [self watch:kAudioObjectSystemObject for:selector scope:kAudioObjectPropertyScopeGlobal];
    [self watchDevices];
    return self;
}

// Other apps, the volume keys and System Settings change sound too.
- (void)watch:(AudioObjectID)object for:(AudioObjectPropertySelector)what scope:(AudioObjectPropertyScope)scope {
    AudioObjectPropertyAddress address = {what, scope, kAudioObjectPropertyElementMain};
    AudioObjectAddPropertyListenerBlock(object, &address, dispatch_get_main_queue(), ^(UInt32 count, const AudioObjectPropertyAddress *changed) {
        (void)count;
        (void)changed;
        if (what == self->_default) {
            self->_refused = nil;
        }
        [self watchDevices];
        [self refresh];
        [self announce];
    });
}

- (void)watchDevices {
    for (DMSoundDevice *device in self.devices) {
        if ([_watched containsObject:@(device.deviceID)]) {
            continue;
        }
        [_watched addObject:@(device.deviceID)];
        [self watch:device.deviceID for:kAudioHardwareServiceDeviceProperty_VirtualMainVolume scope:_scope];
        [self watch:device.deviceID for:kAudioDevicePropertyMute scope:_scope];
    }
}

- (void)announce {
    [NSNotificationCenter.defaultCenter postNotificationName:DMEngine.changed object:nil];
}

// -- Devices

// The same devices that System Settings offers.
- (NSArray<DMSoundDevice *> *)devices {
    AudioObjectPropertyAddress all = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &all, 0, NULL, &size) != noErr) {
        return @[];
    }
    NSMutableData *found = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &all, 0, NULL, &size, found.mutableBytes) != noErr) {
        return @[];
    }
    const AudioObjectID *ids = found.bytes;
    NSMutableArray *devices = [NSMutableArray array];
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, _scope, kAudioObjectPropertyElementMain};
        UInt32 length = 0;
        AudioObjectGetPropertyDataSize(ids[i], &streams, 0, NULL, &length);
        BOOL usable = length > 0 && number_of(ids[i], kAudioDevicePropertyDeviceCanBeDefaultDevice, _scope) == 1;
        NSString *name = name_of(ids[i]);
        if (!usable || name == nil || number_of(ids[i], kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 1) {
            continue;
        }
        DMSoundDevice *device = [[DMSoundDevice alloc] init];
        device.deviceID = ids[i];
        device.name = name;
        device.connection = connection_named(number_of(ids[i], kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal));
        [devices addObject:device];
    }
    return devices;
}

- (AudioObjectID)chosen {
    return _switching ?: number_of(kAudioObjectSystemObject, _default, kAudioObjectPropertyScopeGlobal);
}

- (void)setChosen:(AudioObjectID)device {
    _refused = nil;
    set(kAudioObjectSystemObject, _default, kAudioObjectPropertyScopeGlobal, &device, sizeof(device));
    NSLog(@"sound %@ %@", _scope == kAudioObjectPropertyScopeOutput ? @"to" : @"from", name_of(device));
    // macOS takes a moment to switch, and the window must not jump back meanwhile.
    _switching = device;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self->_switching != device) {
            return;
        }
        self->_switching = 0;
        // A device unplugged meanwhile has no name and has left the list too.
        NSString *name = name_of(device);
        if (name != nil && self.chosen != device) {
            self->_refused = [NSString stringWithFormat:@"macOS did not switch to %@.", name];
            NSLog(@"FAILED: %@", self->_refused);
        }
        [self refresh];
        [self announce];
    });
    [self refresh];
    [self announce];
}

// -- Volume

// The chosen device, when it is a monitor whose volume macOS cannot set.
- (NSString *)monitor {
    AudioObjectID device = self.chosen;
    UInt32 transport = number_of(device, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal);
    BOOL cable = transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI;
    BOOL silent = !can_set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, _scope);
    return cable && silent && _scope == kAudioObjectPropertyScopeOutput ? name_of(device) : nil;
}

- (double)volume {
    NSString *monitor = self.monitor;
    if (monitor != nil) {
        return [monitor isEqualToString:_monitor] && _level >= 0 && _most > 0 ? 100.0 * _level / _most : -1;
    }
    Float32 volume = 0;
    AudioObjectID device = self.chosen;
    return can_set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, _scope) &&
        get(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, _scope, &volume, sizeof(volume)) ? 100 * volume : -1;
}

- (void)setVolume:(double)percent {
    if (self.monitor != nil) {
        if (self.volume >= 0) {
            _level = (int)lround(percent / 100 * _most);
            _wanted = @(_level);
            [self refresh];
        }
    } else {
        Float32 volume = (Float32)(percent / 100);
        set(self.chosen, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, _scope, &volume, sizeof(volume));
    }
    [self announce];
}

- (BOOL)canMute {
    return can_set(self.chosen, kAudioDevicePropertyMute, _scope);
}

- (BOOL)muted {
    return number_of(self.chosen, kAudioDevicePropertyMute, _scope) == 1;
}

- (void)setMuted:(BOOL)muted {
    UInt32 value = muted;
    set(self.chosen, kAudioDevicePropertyMute, _scope, &value, sizeof(value));
    [self announce];
}

- (BOOL)reading {
    NSString *monitor = self.monitor;
    return monitor != nil && ![monitor isEqualToString:_monitor];
}

- (NSString *)problem {
    if (_refused != nil || self.reading || self.volume >= 0) {
        return _refused;
    }
    if (self.monitor == nil) {
        return @"This device has no volume that a Mac can set.";
    }
    if ([[NSCountedSet setWithArray:[self.devices valueForKey:@"name"]] countForObject:self.monitor] > 1) {
        return @"Two monitors have this name, so the app cannot tell which one to change. Use its own buttons.";
    }
    return _most > 0
        ? @"This monitor does not answer right now."
        : @"This monitor does not take its volume from a Mac. Use its own buttons, or turn on DDC/CI in its menu.";
}

// Sends the last wanted volume, or only asks for the current one.
- (void)refresh {
    NSString *monitor = self.monitor;
    BOOL known = [monitor isEqualToString:_monitor];
    if (!known) {
        // A volume meant for one monitor must never reach another.
        _wanted = nil;
    }
    if (monitor == nil || _asking) {
        return;
    }
    NSNumber *value = _wanted;
    _wanted = nil;
    _asking = YES;
    [DMEngine.shared monitor:monitor setting:VOLUME_CODE to:value then:^(int now, int most) {
        self->_asking = NO;
        // Moved on meanwhile: this answer is already old.
        if (self->_wanted != nil || ![monitor isEqualToString:self.monitor]) {
            [self refresh];
            return;
        }
        // One missed answer proves nothing, so ask once more.
        if (now < 0 && known && self->_level >= 0 && !self->_missed) {
            self->_missed = YES;
            [self refresh];
            return;
        }
        self->_missed = NO;
        self->_monitor = monitor;
        self->_level = now;
        // Only a plain read tells the highest value.
        self->_most = most > 0 ? most : known ? self->_most : 0;
        [self announce];
    }];
}
@end
