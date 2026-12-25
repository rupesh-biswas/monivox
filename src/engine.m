#import "engine.h"
#include <IOKit/IOKitLib.h>
#include <IOKit/graphics/IOGraphicsTypes.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <objc/message.h>

// -- Room light to screen light. Pure functions, covered by selfcheck.

#define DARK_LUX 10.0
#define LIT_LUX 250.0
#define NIGHT_NITS 50.0
#define DAY_NITS 140.0
// Best View in a dark room: what the sRGB standard has a screen show in dim light.
#define BEST_NIGHT_NITS 80.0
#define LOWEST_NITS 20.0
#define MAC_NITS 600.0
#define MONITOR_NITS 350.0
#define SCREEN_GAMMA 2.2
// ponytail: LCD backlights rarely go below about 15% of maximum; hand adjustment covers monitors that differ.
#define BACKLIGHT_FLOOR 0.15

// Changes are in doublings of light: 0.16 is 12%, 0.5 is 41%.
#define SMALL_CHANGE 0.16
#define BIG_CHANGE 0.5
#define SMALL_WAIT 60.0
#define BIG_WAIT 8.0
#define FADE_SECONDS_PER_DOUBLING 12.0
#define SAMPLE_SECONDS 2.0
#define FADE_TICK 0.1
#define READINGS 5
#define RETRY_SAMPLES 5
#define DDC_TRIES 3
#define LARGEST_RISE 5
// Below what this app ever sets: someone turned the Mac screen down to black on purpose.
#define MAC_BLACK 0.008f

static double clamp(double value, double low, double high) {
    return MAX(low, MIN(high, value));
}

// 0 in a dark room, 1 in a lit one, above 1 when brighter still.
static double room_level(double lux) {
    return MAX(0, log(MAX(lux, 0.01) / DARK_LUX) / log(LIT_LUX / DARK_LUX));
}

static double nits_for_room(double lux, double night, double day) {
    return night * pow(day / night, room_level(lux));
}

static double between(double low, double high, double level) {
    return low + (high - low) * level;
}

// Moves the nearer end so the line passes through `wanted` at this level; the other end moves only at a limit.
static void solve_ends(double *low, double *high, double level, double wanted, double least, double most) {
    if (level >= 0.5) {
        *high = clamp((wanted - *low * (1 - level)) / level, least, most);
        if (level < 1) {
            *low = clamp((wanted - *high * level) / (1 - level), least, most);
        }
    } else {
        *low = clamp((wanted - *high * level) / (1 - level), least, most);
        if (level > 0) {
            *high = clamp((wanted - *low * (1 - level)) / level, least, most);
        }
    }
}

// Values: mac is linear light 0 to 1, software is picture level 0 to 1, ddc is percent (below 0: dimmed picture).
static double light_of(NSString *kind, double most, double value) {
    if ([kind isEqualToString:@"mac"]) {
        return most * value;
    }
    if ([kind isEqualToString:@"software"]) {
        return most * pow(value, SCREEN_GAMMA);
    }
    if (value < 0) {
        return most * BACKLIGHT_FLOOR * pow(1 + value / 100, SCREEN_GAMMA);
    }
    return most * (BACKLIGHT_FLOOR + (1 - BACKLIGHT_FLOOR) * value / 100);
}

static double lowest_value(NSString *kind) {
    return [kind isEqualToString:@"mac"] ? 0.01 : [kind isEqualToString:@"software"] ? 0.3 : -50;
}

static double highest_value(NSString *kind) {
    return [kind isEqualToString:@"ddc"] ? 100 : 1;
}

static double value_for(NSString *kind, double most, double nits) {
    double share = nits / most;
    double value = share;
    if ([kind isEqualToString:@"software"]) {
        value = pow(share, 1 / SCREEN_GAMMA);
    } else if ([kind isEqualToString:@"ddc"]) {
        if (share < BACKLIGHT_FLOOR) {
            value = -100 * (1 - pow(share / BACKLIGHT_FLOOR, 1 / SCREEN_GAMMA));
        } else {
            value = 100 * (share - BACKLIGHT_FLOOR) / (1 - BACKLIGHT_FLOOR);
        }
    }
    return clamp(value, lowest_value(kind), highest_value(kind));
}

typedef struct {
    double last[READINGS];
    int count;
} Readings;

static int by_size(const void *a, const void *b) {
    double left = *(const double *)a;
    double right = *(const double *)b;
    return (left > right) - (left < right);
}

// The middle one of the last readings, so a hand or shadow passing the sensor changes nothing.
static double steady(Readings *readings, double lux) {
    readings->last[readings->count % READINGS] = lux;
    readings->count++;
    int used = MIN(readings->count, READINGS);
    double sorted[READINGS];
    memcpy(sorted, readings->last, used * sizeof(double));
    qsort(sorted, used, sizeof(double), by_size);
    return sorted[used / 2];
}

typedef struct {
    double waited;
    int direction;
} RoomWatch;

// YES once the room has really changed: a lamp counts after seconds, a small drift only after a minute.
static BOOL room_changed(RoomWatch *watch, double current, double wanted, double seconds) {
    double change = log2(wanted / current);
    int direction = change > SMALL_CHANGE ? 1 : change < -SMALL_CHANGE ? -1 : 0;
    if (direction != watch->direction) {
        watch->direction = direction;
        watch->waited = 0;
    }
    if (direction == 0) {
        return NO;
    }
    watch->waited += seconds;
    if (watch->waited < (fabs(change) >= BIG_CHANGE ? BIG_WAIT : SMALL_WAIT)) {
        return NO;
    }
    *watch = (RoomWatch){0, 0};
    return YES;
}

// Plays a room through the watcher and returns how often the screens would change.
static int changes_for(double (^room)(double second), double seconds, double *nits) {
    RoomWatch watch = {0, 0};
    Readings readings = {{0}, 0};
    int changes = 0;
    for (double now = 0; now < seconds; now += SAMPLE_SECONDS) {
        double wanted = nits_for_room(steady(&readings, room(now)), NIGHT_NITS, DAY_NITS);
        if (room_changed(&watch, *nits, wanted, SAMPLE_SECONDS)) {
            *nits = wanted;
            changes++;
        }
    }
    return changes;
}

// -- Private Apple APIs. ponytail: a macOS update can break them; load reports it.

typedef struct __IOHIDEvent *HIDEventRef;
typedef struct __IOHIDServiceClient *HIDServiceRef;
typedef struct __IOHIDEventSystemClient *HIDSystemRef;
extern HIDSystemRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern int IOHIDEventSystemClientSetMatching(HIDSystemRef client, CFDictionaryRef match);
extern CFArrayRef IOHIDEventSystemClientCopyServices(HIDSystemRef client);
extern HIDEventRef IOHIDServiceClientCopyEvent(HIDServiceRef service, int64_t type, int32_t options, int64_t timeout);
extern double IOHIDEventGetFloatValue(HIDEventRef event, int32_t field);
#define HID_LIGHT_EVENT 12

static int (*get_brightness)(CGDirectDisplayID, float *);
static int (*get_linear)(CGDirectDisplayID, float *);
static int (*set_linear)(CGDirectDisplayID, float);
static int (*get_auto)(CGDirectDisplayID, bool *);
static int (*set_auto)(CGDirectDisplayID, bool);
static id true_tone;

static BOOL load_apis(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
    if (h == NULL) {
        return NO;
    }
    get_brightness = dlsym(h, "DisplayServicesGetBrightness");
    get_linear = dlsym(h, "DisplayServicesGetLinearBrightness");
    set_linear = dlsym(h, "DisplayServicesSetLinearBrightness");
    get_auto = dlsym(h, "DisplayServicesAmbientLightCompensationEnabled");
    set_auto = dlsym(h, "DisplayServicesEnableAmbientLightCompensation");
    true_tone = [[NSClassFromString(@"CBTrueToneClient") alloc] init];
    return get_brightness && get_linear && set_linear && get_auto && set_auto && true_tone;
}

static BOOL get_true_tone(void) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(true_tone, NSSelectorFromString(@"enabled"));
}

static void set_true_tone(BOOL on) {
    ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(true_tone, NSSelectorFromString(@"setEnabled:"), on);
}

// Lux from the MacBook's light sensor, or -1 when there is no reading.
static double read_lux(void) {
    static HIDSystemRef client;
    if (client == NULL) {
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
        if (client == NULL) {
            return -1;
        }
        IOHIDEventSystemClientSetMatching(client, (__bridge CFDictionaryRef)@{@"PrimaryUsagePage": @0xff00, @"PrimaryUsage": @4});
    }
    double lux = -1;
    NSArray *services = CFBridgingRelease(IOHIDEventSystemClientCopyServices(client));
    for (id service in services) {
        HIDEventRef event = IOHIDServiceClientCopyEvent((__bridge HIDServiceRef)service, HID_LIGHT_EVENT, 0, 0);
        if (event != NULL) {
            lux = IOHIDEventGetFloatValue(event, HID_LIGHT_EVENT << 16);
            CFRelease(event);
            break;
        }
    }
    return lux;
}

// -- What macOS knows about a screen

static CGDirectDisplayID screen_id(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static BOOL is_mac(NSScreen *screen) {
    return CGDisplayIsBuiltin(screen_id(screen)) != 0;
}

// One property that the display driver keeps for a monitor, nil without a match.
static id driver_value(NSScreen *screen, NSString *key) {
    NSNumber *vendor = @(CGDisplayVendorNumber(screen_id(screen)));
    NSNumber *model = @(CGDisplayModelNumber(screen_id(screen)));
    id value = nil;
    io_iterator_t found = MACH_PORT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &found) != KERN_SUCCESS) {
        return nil;
    }
    io_service_t service;
    while ((service = IOIteratorNext(found)) != MACH_PORT_NULL) {
        NSDictionary *attributes = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, CFSTR("DisplayAttributes"), NULL, 0));
        NSDictionary *product = attributes[@"ProductAttributes"];
        if ([product[@"LegacyManufacturerID"] isEqual:vendor] && [product[@"ProductID"] isEqual:model]) {
            value = CFBridgingRelease(IORegistryEntryCreateCFProperty(service, (__bridge CFStringRef)key, NULL, 0));
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(found);
    return value;
}

static NSString *connection_of(NSScreen *screen) {
    if (is_mac(screen)) {
        return @"Built in";
    }
    NSString *plug = driver_value(screen, @"Transport")[@"Downstream"];
    // No Apple silicon Mac has a DisplayPort socket, so DisplayPort always arrives over USB-C.
    if ([plug isEqualToString:@"DP"]) {
        return @"USB-C (DisplayPort)";
    }
    return plug ?: @"Connection unknown";
}

static double longer_side(NSSize size) {
    return MAX(size.width, size.height);
}

static NSString *size_text(NSSize size) {
    return [NSString stringWithFormat:@"%.0f × %.0f", size.width, size.height];
}

static NSSize mode_size(CGDisplayModeRef mode) {
    return NSMakeSize(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
}

static NSSize size_now(NSScreen *screen) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(screen_id(screen));
    NSSize size = mode == NULL ? NSZeroSize : mode_size(mode);
    CGDisplayModeRelease(mode);
    return size;
}

// macOS flags the largest size, even one that an adapter added. The panel's own is listed first, but only up to 4095 pixels.
static NSSize panel_size(NSSize flagged, NSSize first, NSSize now) {
    BOOL proven = longer_side(flagged) > 4095 || longer_side(now) >= longer_side(flagged);
    return first.width > 0 && (flagged.width == 0 || !proven) ? first : flagged;
}

// The highest resolution a screen has, zero when unknown.
static NSSize highest_of(NSScreen *screen) {
    NSSize flagged = NSZeroSize;
    for (id each in CFBridgingRelease(CGDisplayCopyAllDisplayModes(screen_id(screen), NULL))) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)each;
        BOOL native = (CGDisplayModeGetIOFlags(mode) & kDisplayModeNativeFlag) != 0;
        if (native && longer_side(mode_size(mode)) > longer_side(flagged)) {
            flagged = mode_size(mode);
        }
    }
    NSDictionary *first = [driver_value(screen, @"PreferredTimingElements") firstObject];
    double width = [first[@"HorizontalAttributes"][@"Active"] doubleValue];
    double height = [first[@"VerticalAttributes"][@"Active"] doubleValue];
    return panel_size(flagged, NSMakeSize(width, height), size_now(screen));
}

// "4K (3840 × 2160)", with the largest name that fits.
static NSString *named_size(NSSize size) {
    double wide = longer_side(size);
    double high = MIN(size.width, size.height);
    NSString *name = nil;
    if (wide >= 7680 && high >= 4320) {
        name = @"8K";
    } else if (wide >= 6016 && high >= 3384) {
        name = @"6K";
    } else if (wide >= 5120 && high >= 2880) {
        name = @"5K";
    } else if (wide >= 3840 && high >= 2160) {
        name = @"4K";
    }
    return name == nil ? size_text(size) : [NSString stringWithFormat:@"%@ (%@)", name, size_text(size)];
}

static NSString *picture_of(NSScreen *screen, NSSize highest) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(screen_id(screen));
    if (mode == NULL) {
        return @"Resolution unknown";
    }
    // macOS draws some scaled modes larger than the panel and shrinks them.
    BOOL shrunk = highest.width > 0 && longer_side(mode_size(mode)) > longer_side(highest);
    NSString *text = size_text(shrunk ? highest : mode_size(mode));
    double hertz = CGDisplayModeGetRefreshRate(mode);
    CGDisplayModeRelease(mode);
    return hertz > 0 ? [text stringByAppendingFormat:@", %.0f Hz", hertz] : text;
}

// Runs the ddc helper (0.2 s, its list 2 s), so never on the main thread. nil when it cannot start.
static NSString *run_ddc(NSString *name, NSArray<NSString *> *request) {
    NSTask *task = [[NSTask alloc] init];
    NSString *folder = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    task.executableURL = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"ddc"]];
    task.arguments = [@[name] arrayByAddingObjectsFromArray:request];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    if (![task launchAndReturnError:nil]) {
        return nil;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
}

// The number after a word in the helper's answer, or -1 without one.
static int number_after(NSString *word, NSString *answer) {
    NSRange place = [answer rangeOfString:word];
    return answer == nil || place.location == NSNotFound ? -1 : [answer substringFromIndex:NSMaxRange(place)].intValue;
}

static int percent_of(int value, int most) {
    return value < 0 || most <= 0 ? -1 : (int)lround(100.0 * value / most);
}

// Percent the monitor keeps after being asked for `percent`, or -1 without an answer.
static int send_brightness(NSString *name, int percent, int most) {
    int value = (int)lround(percent * most / 100.0);
    int kept = number_after(@"read back ", run_ddc(name, @[@"10", @(value).stringValue]));
    return kept == value ? percent : percent_of(kept, most);
}

// -- Arrangement, in points with y up. Screens must touch and must not overlap.

#define SNAP 60.0
#define SHARED_EDGE 100.0

// Lines up with a neighbour when close, and always shares enough edge for the pointer to cross.
static double aligned(double start, double length, double from, double to) {
    double spots[] = {from, to - length, (from + to - length) / 2};
    for (int i = 0; i < 3; i++) {
        if (fabs(start - spots[i]) < SNAP) {
            return round(spots[i]);
        }
    }
    return round(clamp(start, from - length + SHARED_EDGE, to - SHARED_EDGE));
}

// The free place beside a neighbour that is nearest to where a screen was dropped.
static NSRect docked(NSRect dropped, NSArray<NSValue *> *others) {
    NSRect best = dropped;
    double nearest = INFINITY;
    for (NSValue *each in others) {
        NSRect side = each.rectValue;
        double x = aligned(NSMinX(dropped), NSWidth(dropped), NSMinX(side), NSMaxX(side));
        double y = aligned(NSMinY(dropped), NSHeight(dropped), NSMinY(side), NSMaxY(side));
        NSPoint places[] = {
            {NSMinX(side) - NSWidth(dropped), y},
            {NSMaxX(side), y},
            {x, NSMinY(side) - NSHeight(dropped)},
            {x, NSMaxY(side)},
        };
        for (int i = 0; i < 4; i++) {
            NSRect place = {places[i], dropped.size};
            double away = hypot(NSMinX(place) - NSMinX(dropped), NSMinY(place) - NSMinY(dropped));
            BOOL available = away < nearest;
            for (NSValue *other in others) {
                available = available && !NSIntersectsRect(place, other.rectValue);
            }
            if (available) {
                nearest = away;
                best = place;
            }
        }
    }
    return best;
}

// -- Settings a monitor keeps itself, by hex VCP code

// Code, title and named values. Auto Set puts them back in this order, because a mode can move those below it.
static NSArray<NSArray *> *known_options(void) {
    return @[
        @[@"DC", @"Picture mode", @{@0: @"Standard", @1: @"Productivity", @2: @"Mixed", @3: @"Movie", @4: @"User", @5: @"Games", @6: @"Sports", @7: @"Professional", @8: @"Standard, less power", @9: @"Standard, low power"}],
        @[@"14", @"Color", @{@1: @"sRGB", @2: @"Native", @3: @"4000 K", @4: @"5000 K", @5: @"6500 K", @6: @"7500 K", @7: @"8200 K", @8: @"9300 K", @9: @"10000 K", @10: @"11500 K", @11: @"User 1", @12: @"User 2", @13: @"User 3"}],
        @[@"16", @"Red"],
        @[@"18", @"Green"],
        @[@"1A", @"Blue"],
        @[@"12", @"Contrast"],
        @[@"87", @"Sharpness"],
    ];
}

// "vcp(10 14(01 05))" becomes {10: [], 14: [1, 5]}.
static NSDictionary<NSString *, NSArray<NSNumber *> *> *offers_in(NSString *list) {
    NSMutableDictionary *offers = [NSMutableDictionary dictionary];
    NSRange start = [list rangeOfString:@"vcp(" options:NSCaseInsensitiveSearch];
    if (list == nil || start.location == NSNotFound) {
        return offers;
    }
    NSScanner *scanner = [NSScanner scannerWithString:[list substringFromIndex:NSMaxRange(start)]];
    NSMutableArray *values = nil;
    BOOL inside = NO;
    unsigned number = 0;
    while (YES) {
        if ([scanner scanHexInt:&number]) {
            if (inside) {
                [values addObject:@(number)];
            } else {
                values = [NSMutableArray array];
                offers[[NSString stringWithFormat:@"%02X", number]] = values;
            }
        } else if ([scanner scanString:inside ? @")" : @"(" intoString:nil]) {
            inside = !inside;
        } else {
            return offers;
        }
    }
}

// Value and maximum by code, for everything known that the monitor lists and answers.
static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *read_options(NSString *name, NSDictionary *offers) {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (NSArray *known in known_options()) {
        NSString *code = known[0];
        if (offers[code] == nil) {
            continue;
        }
        NSString *answer = run_ddc(name, @[code]);
        int value = number_after(@"current=", answer);
        int most = number_after(@"max=", answer);
        if (value >= 0 && most > 0) {
            found[code] = @[@(value), @(most)];
        }
    }
    return found;
}

@interface DMOption ()
@property (readwrite) NSString *code;
@property (readwrite) NSString *title;
@property (readwrite) NSInteger value;
@property (readwrite) NSInteger most;
@property (readwrite) NSInteger step;
@property (readwrite, nullable) NSArray<NSNumber *> *choices;
@property (readwrite, nullable) NSNumber *before;
@property (nullable) NSDictionary<NSNumber *, NSString *> *names;
@end
@implementation DMOption
- (NSString *)nameOf:(NSNumber *)value {
    return self.names[value] ?: value.stringValue;
}
@end

@interface DMScreen ()
@property (readwrite) CGDirectDisplayID displayID;
@property (readwrite) NSString *name;
@property (readwrite) NSRect frame;
@property (readwrite) BOOL builtIn;
@property (readwrite) BOOL busy;
@property (readwrite) BOOL softwareOnly;
@property (readwrite) BOOL adjusted;
@property (readwrite) NSString *connection;
@property (readwrite) NSString *picture;
@property (readwrite, nullable) NSString *highest;
@property (readwrite, nullable) NSString *setting;
@property (readwrite, nullable) NSString *before;
@property (readwrite, nullable) NSString *problem;
@property (readwrite) double percent;
@property (readwrite) double lowestPercent;
@property (readwrite) NSInteger warmth;
@property (readwrite) BOOL trueTone;
@property (readwrite, nullable) NSArray<DMOption *> *options;
@end
@implementation DMScreen
@end

@implementation DMEngine {
    NSMutableDictionary *_state;
    NSTimer *_saveTimer;
    NSTimer *_fadeTimer;
    NSTimer *_settleTimer;
    id _fadeActivity;
    double _fadeTarget;
    double _pretendLux;
    double _lastSample;
    int _samples;
    Readings _readings;
    RoomWatch _watch;
    NSString *_layout;
    NSArray<NSValue *> *_places;
    // Where Best View is between night and day, 0 until it has looked at the room.
    double _bestNits;
    // Mac light as last set by this app, and as last seen after somebody else changed it.
    float _macSet;
    float _macMoved;
    dispatch_queue_t _queue;
    // By monitor name: percent last read back, percent still to send, last failure, connection text.
    NSMutableDictionary<NSString *, NSNumber *> *_confirmed;
    NSMutableDictionary<NSString *, NSNumber *> *_wanted;
    NSMutableDictionary<NSString *, NSString *> *_problems;
    // By monitor name: highest percent it accepts, known once it refused more.
    NSMutableDictionary<NSString *, NSNumber *> *_limits;
    NSMutableDictionary<NSString *, NSString *> *_connections;
    NSMutableDictionary<NSString *, NSValue *> *_highest;
    NSMutableSet<NSString *> *_reading;
    // Monitors whose own slider was moved, until they answer.
    NSMutableSet<NSString *> *_byHand;
    // Monitors whose settings Auto Set is putting back.
    NSMutableSet<NSString *> *_undoing;
    // By monitor name, then code: values it offers, value and maximum last read back, value still to send.
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSArray<NSNumber *> *> *> *_offers;
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *> *_options;
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSNumber *> *> *_asked;
    // By display id: untouched color table, and the change now in effect.
    NSMutableDictionary<NSNumber *, NSArray<NSData *> *> *_tables;
    NSMutableDictionary<NSNumber *, NSString *> *_applied;
    // Last value of red, green and blue as sent.
    NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *_ends;
}

+ (DMEngine *)shared {
    static DMEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [[DMEngine alloc] init]; });
    return engine;
}

+ (NSNotificationName)changed {
    return @"DMChanged";
}

- (void)announce {
    [NSNotificationCenter.defaultCenter postNotificationName:DMEngine.changed object:nil];
}

// -- Saved state

static NSString *state_folder(void) {
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MoniVox"];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

static NSString *state_path(void) {
    return [state_folder() stringByAppendingPathComponent:@"state.plist"];
}

- (BOOL)load {
    _pretendLux = -1;
    _lux = -1;
    _confirmed = [NSMutableDictionary dictionary];
    _wanted = [NSMutableDictionary dictionary];
    _problems = [NSMutableDictionary dictionary];
    _limits = [NSMutableDictionary dictionary];
    _connections = [NSMutableDictionary dictionary];
    _highest = [NSMutableDictionary dictionary];
    _reading = [NSMutableSet set];
    _byHand = [NSMutableSet set];
    _undoing = [NSMutableSet set];
    _offers = [NSMutableDictionary dictionary];
    _options = [NSMutableDictionary dictionary];
    _asked = [NSMutableDictionary dictionary];
    _applied = [NSMutableDictionary dictionary];
    _ends = [NSMutableDictionary dictionary];
    _queue = dispatch_queue_create("ddc", DISPATCH_QUEUE_SERIAL);
    NSData *data = [NSData dataWithContentsOfFile:state_path()];
    if (data != nil) {
        _state = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:nil error:nil];
    }
    _state = _state ?: [NSMutableDictionary dictionary];
    NSDictionary *defaults = @{@"auto": @YES, @"night": @(NIGHT_NITS), @"day": @(DAY_NITS), @"nits": @(DAY_NITS), @"pace": @1};
    for (NSString *key in defaults) {
        _state[key] = _state[key] ?: defaults[key];
    }
    _state[@"screens"] = _state[@"screens"] ?: [NSMutableDictionary dictionary];
    return load_apis();
}

// NO when another copy is running. The lock lasts until this process ends.
- (BOOL)claimScreens {
    NSString *path = [state_folder() stringByAppendingPathComponent:@"lock"];
    int lock = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0600);
    return lock >= 0 || errno != EWOULDBLOCK;
}

- (BOOL)save {
    [_saveTimer invalidate];
    _saveTimer = nil;
    BOOL ok = [_state writeToFile:state_path() atomically:YES];
    if (!ok) {
        NSLog(@"FAILED: cannot save %@", state_path());
    }
    return ok;
}

- (void)saveSoon {
    [_saveTimer invalidate];
    _saveTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:NO block:^(NSTimer *t) { (void)t; [self save]; }];
}

- (BOOL)autoOn {
    return [_state[@"auto"] boolValue];
}

- (DMMode)mode {
    return [_state[@"mode"] integerValue];
}

- (BOOL)best {
    return self.mode == DMModeBest;
}

// Best View moves on the same scale from night to day, but leaves the matched light alone.
- (double)nits {
    double matched = [_state[@"nits"] doubleValue];
    return !self.best ? matched : _bestNits > 0 ? _bestNits : clamp(matched, NIGHT_NITS, DAY_NITS);
}

- (double)pace {
    return [_state[@"pace"] doubleValue];
}

- (void)setPace:(double)pace {
    _state[@"pace"] = @(clamp(pace, 0.5, 2));
    [self saveSoon];
    [self announce];
}

// -- Screens. In a saved entry, night and day are hand corrections in doublings, held means still to be put back.

- (NSMutableDictionary *)entryFor:(NSString *)name {
    return _state[@"screens"][name];
}

- (NSScreen *)screenNamed:(NSString *)name {
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.localizedName isEqualToString:name]) {
            return screen;
        }
    }
    return nil;
}

- (NSMutableDictionary *)addEntry:(NSString *)name kind:(NSString *)kind most:(double)most {
    NSNumber *warmth = [self entryFor:name][@"warmth"] ?: @0;
    NSMutableDictionary *entry = [@{@"kind": kind, @"most": @(most), @"night": @0.0, @"day": @0.0, @"warmth": warmth, @"autoWarmth": warmth, @"held": @NO} mutableCopy];
    _state[@"screens"][name] = entry;
    NSLog(@"found %@: %@, about %.0f nits at full", name, kind, most);
    [self saveSoon];
    return entry;
}

// 0 at night light, 1 at day light: where the hand corrections apply.
static double hand_level(double nits) {
    return clamp(log(nits / NIGHT_NITS) / log(DAY_NITS / NIGHT_NITS), 0, 1);
}

// What a screen shows on its own: from a comfortable night to all it can by day.
static double best_nits(double most, double nits) {
    return MIN(most, BEST_NIGHT_NITS * pow(most / BEST_NIGHT_NITS, hand_level(nits)));
}

// What a screen shows when all are set to `nits`, its hand correction included.
static double with_hand(NSDictionary *entry, double nits) {
    return nits * exp2(between([entry[@"night"] doubleValue], [entry[@"day"] doubleValue], hand_level(nits)));
}

- (double)nitsFor:(NSDictionary *)entry {
    if (self.best) {
        return best_nits([entry[@"most"] doubleValue], self.nits) * exp2([entry[@"bestHand"] doubleValue]);
    }
    return with_hand(entry, self.nits);
}

- (double)valueFor:(NSDictionary *)entry {
    return value_for(entry[@"kind"], [entry[@"most"] doubleValue], [self nitsFor:entry]);
}

- (double)lowestNits {
    return LOWEST_NITS;
}

- (double)mostNitsOf:(NSString *)name {
    NSDictionary *entry = [self entryFor:name];
    NSString *kind = entry[@"kind"];
    double highest = _limits[name] ? _limits[name].doubleValue : highest_value(kind);
    return light_of(kind, [entry[@"most"] doubleValue], highest);
}

// The weakest screen sets the ceiling, else the others would outshine it.
- (double)findCeiling:(NSString **)name {
    double ceiling = MAC_NITS;
    for (NSScreen *screen in NSScreen.screens) {
        NSDictionary *entry = [self entryFor:screen.localizedName];
        double most = [self mostNitsOf:screen.localizedName] * 1.001;
        if (entry == nil || with_hand(entry, ceiling) <= most) {
            continue;
        }
        // The hand correction changes with the light, so close in on the level this screen just reaches.
        double low = LOWEST_NITS;
        for (int i = 0; i < 20; i++) {
            double middle = sqrt(low * ceiling);
            if (with_hand(entry, middle) <= most) {
                low = middle;
            } else {
                ceiling = middle;
            }
        }
        *name = screen.localizedName;
    }
    return ceiling;
}

- (double)highestNits {
    NSString *name = nil;
    return [self findCeiling:&name];
}

- (NSString *)limitingScreen {
    if (self.best) {
        return nil;
    }
    NSString *name = nil;
    double ceiling = [self findCeiling:&name];
    return self.nits > ceiling * 0.98 ? name : nil;
}

- (double)nitsForRoom:(double)lux {
    if (self.best) {
        return nits_for_room(lux, NIGHT_NITS, DAY_NITS);
    }
    return nits_for_room(lux, [_state[@"night"] doubleValue], [_state[@"day"] doubleValue]);
}

- (double)reachable:(double)nits {
    if (self.best) {
        return clamp(nits, NIGHT_NITS, DAY_NITS);
    }
    return clamp(nits, self.lowestNits, self.highestNits);
}

- (NSArray<DMScreen *> *)screens {
    NSMutableArray *all = [NSMutableArray array];
    for (NSScreen *screen in NSScreen.screens) {
        NSString *name = screen.localizedName;
        NSDictionary *entry = [self entryFor:name];
        DMScreen *view = [[DMScreen alloc] init];
        view.displayID = screen_id(screen);
        view.name = name;
        view.frame = screen.frame;
        view.builtIn = is_mac(screen);
        view.busy = [_reading containsObject:name];
        view.softwareOnly = [entry[@"kind"] isEqualToString:@"software"];
        _connections[name] = _connections[name] ?: connection_of(screen);
        view.connection = _connections[name];
        _highest[name] = _highest[name] ?: [NSValue valueWithSize:highest_of(screen)];
        NSSize highest = _highest[name].sizeValue;
        view.picture = picture_of(screen, highest);
        if (highest.width > 0) {
            BOOL in_use = longer_side(size_now(screen)) >= longer_side(highest);
            view.highest = [named_size(highest) stringByAppendingString:in_use ? @", in use" : @", not in use"];
        }
        view.problem = _problems[name];
        view.warmth = [self warmthOf:entry];
        BOOL moved = fabs([entry[@"night"] doubleValue]) > 0.02 || fabs([entry[@"day"] doubleValue]) > 0.02;
        view.adjusted = moved || (entry != nil && ![entry[@"warmth"] isEqual:entry[@"autoWarmth"]]);
        if (self.best) {
            view.adjusted = fabs([entry[@"bestHand"] doubleValue]) > 0.02 || view.warmth != 0;
        }
        if (view.builtIn) {
            [self describeMac:view entry:entry screen:screen];
        } else if (entry != nil) {
            [self describeMonitor:view entry:entry];
        }
        [all addObject:view];
    }
    return all;
}

- (NSInteger)warmthOf:(NSDictionary *)entry {
    return [entry[self.best ? @"bestWarmth" : @"warmth"] integerValue];
}

// Settings shown are read back from the screen, not what the app meant to set.
- (void)describeMac:(DMScreen *)view entry:(NSDictionary *)entry screen:(NSScreen *)screen {
    float slider = 0;
    float linear = 0;
    if (get_brightness(screen_id(screen), &slider) != 0 || get_linear(screen_id(screen), &linear) != 0) {
        view.problem = @"macOS did not report the brightness.";
        return;
    }
    // The meaning of macOS's own percent shifts with its auto-brightness, so the slider follows the light.
    view.percent = 100 * pow(linear, 1 / SCREEN_GAMMA);
    view.lowestPercent = 20;
    view.trueTone = get_true_tone();
    view.setting = [NSString stringWithFormat:@"%.0f%%", slider * 100];
    if ([entry[@"held"] boolValue]) {
        view.before = [NSString stringWithFormat:@"%.0f%%", [entry[@"before"][@"slider"] doubleValue] * 100];
    }
}

- (void)describeMonitor:(DMScreen *)view entry:(NSDictionary *)entry {
    double value = [self valueFor:entry];
    if (view.softwareOnly) {
        view.percent = value * 100;
        view.lowestPercent = 100 * lowest_value(entry[@"kind"]);
        view.setting = [NSString stringWithFormat:@"%.0f%%", _matching ? value * 100 : 100];
        return;
    }
    view.options = [self optionsOf:view.name];
    view.percent = MAX(0, value);
    NSNumber *limit = _limits[view.name];
    if (_matching && limit != nil && value > limit.intValue - 1) {
        view.percent = limit.intValue;
        view.problem = view.problem ?: [NSString stringWithFormat:@"This monitor stops near %@%%. If it asks about power use, choose Yes with its own buttons, then click %@.", limit, self.best ? @"Best View" : @"Auto Set"];
    }
    if ([entry[@"held"] boolValue]) {
        view.before = [NSString stringWithFormat:@"%@%%", entry[@"before"]];
    }
    NSNumber *confirmed = _confirmed[view.name];
    if (confirmed == nil) {
        return;
    }
    BOOL below = _matching && confirmed.intValue == 0 && value < -0.5;
    view.setting = [NSString stringWithFormat:below ? @"%@%%, dimmed further by the Mac" : @"%@%%", confirmed];
    BOOL settled = _matching && !self.fading && _wanted[view.name] == nil;
    BOOL changed_outside = settled && abs(confirmed.intValue - (int)clamp(lround(value), 0, limit ? limit.doubleValue : 100)) > 1;
    view.adjusted = view.adjusted || changed_outside;
}

// -- Setting screens

// Sends only the newest value, so a dragged slider never builds a backlog.
- (void)send:(NSString *)name percent:(int)percent {
    if (_limits[name] != nil) {
        percent = MIN(percent, _limits[name].intValue);
    }
    BOOL busy = _wanted[name] != nil;
    if (!busy && [_confirmed[name] isEqual:@(percent)]) {
        [_problems removeObjectForKey:name];
        return;
    }
    _wanted[name] = @(percent);
    if (busy) {
        return;
    }
    int most = [[self entryFor:name][@"steps"] intValue] ?: 100;
    dispatch_async(_queue, ^{
        __block int target = percent;
        while (target >= 0) {
            dispatch_sync(dispatch_get_main_queue(), ^{ target = [self nextStep:name]; });
            int result = -1;
            for (int tries = 0; tries < DDC_TRIES && result != target; tries++) {
                result = send_brightness(name, target, most);
            }
            dispatch_sync(dispatch_get_main_queue(), ^{
                BOOL last = result != target || self->_wanted[name].intValue == target;
                if (last) {
                    [self->_wanted removeObjectForKey:name];
                }
                [self monitor:name answered:result for:target];
                target = last ? -1 : target;
            });
        }
    });
}

// Rises in small steps, so a monitor that refuses more shows where it stops. Giving a setting back takes one step.
- (int)nextStep:(NSString *)name {
    int wanted = _wanted[name].intValue;
    NSNumber *now = _confirmed[name];
    return !_matching || now == nil ? wanted : MIN(wanted, now.intValue + LARGEST_RISE);
}

- (void)monitor:(NSString *)name answered:(int)result for:(int)target {
    BOOL by_hand = [_byHand containsObject:name];
    if (_wanted[name] == nil) {
        [_byHand removeObject:name];
    }
    if (result >= 0) {
        _confirmed[name] = @(result);
        [_problems removeObjectForKey:name];
    }
    // Below half, a refusal is a hiccup, not the monitor's limit.
    if (result >= 50 && result < target) {
        NSLog(@"%@ refused %d%%, its limit is %d%%", name, target, result);
        _limits[name] = @(result);
        // Its own slider asked for too much, so only this monitor stops there. Otherwise all stop with it.
        if (by_hand) {
            [self setNits:[self mostNitsOf:name] forScreen:name];
        } else {
            [self changeNits:self.nits];
        }
    } else if (result >= 0 && result != target) {
        NSLog(@"FAILED: %@ refused %d%%, stays at %d%%", name, target, result);
        _problems[name] = [NSString stringWithFormat:@"Refused the change and stays at %d%%.", result];
    } else if (result < 0) {
        NSNumber *last = _confirmed[name];
        // Retried every few seconds, so say it once.
        if (last != nil || _problems[name] == nil) {
            _problems[name] = last ? [NSString stringWithFormat:@"Not responding. Last confirmed at %@%%.", last] : @"Not responding.";
            NSLog(@"FAILED: %@ is not responding", name);
        }
        [_confirmed removeObjectForKey:name];
    }
    [self announce];
}

// -- Monitor settings: changed only by hand, put back by Auto Set and Default. The monitor stores them, so quitting leaves them.

- (nullable NSArray<DMOption *> *)optionsOf:(NSString *)name {
    NSDictionary *found = _options[name];
    if (found == nil) {
        return nil;
    }
    NSMutableArray *all = [NSMutableArray array];
    for (NSArray *known in known_options()) {
        NSString *code = known[0];
        if (found[code] == nil) {
            continue;
        }
        DMOption *option = [[DMOption alloc] init];
        option.code = code;
        option.title = known[1];
        option.value = [(_asked[name][code] ?: found[code][0]) integerValue];
        option.most = [found[code][1] integerValue];
        NSNumber *before = [self entryFor:name][@"options"][code];
        option.before = [before isEqual:@(option.value)] ? nil : before;
        // Monitors that count sharpness to 100 often accept only tens.
        option.step = [code isEqualToString:@"87"] ? MAX(1, option.most / 10) : 0;
        if (known.count > 2) {
            option.names = known[2];
            option.choices = [self choicesFor:option offered:_offers[name][code]];
        }
        [all addObject:option];
    }
    return all;
}

- (NSArray<NSNumber *> *)choicesFor:(DMOption *)option offered:(NSArray<NSNumber *> *)offered {
    NSMutableArray *choices = [NSMutableArray array];
    for (NSNumber *value in offered) {
        if (option.names[value] != nil) {
            [choices addObject:value];
        }
    }
    // The menu needs the current value, even one without a name.
    if (![choices containsObject:@(option.value)]) {
        [choices addObject:@(option.value)];
    }
    return choices;
}

- (void)readOptions:(NSString *)name {
    NSDictionary *known = _offers[name];
    dispatch_async(_queue, ^{
        NSDictionary *offers = known ?: offers_in(run_ddc(name, @[@"list"]));
        NSMutableDictionary *found = read_options(name, offers);
        dispatch_async(dispatch_get_main_queue(), ^{ [self monitor:name offers:offers with:found]; });
    });
}

- (void)monitor:(NSString *)name offers:(NSDictionary *)offers with:(NSMutableDictionary *)found {
    _offers[name] = offers.count > 0 ? offers : nil;
    _options[name] = found;
    NSDictionary *before = [self entryFor:name][@"options"];
    if (before == nil || _asked[name].count > 0) {
        [self announce];
        return;
    }
    BOOL all_back = YES;
    for (NSString *code in before) {
        all_back = all_back && [found[code][0] isEqual:before[code]];
    }
    BOOL undoing = [_undoing containsObject:name];
    [_undoing removeObject:name];
    if (all_back) {
        [[self entryFor:name] removeObjectForKey:@"options"];
        [self saveSoon];
    } else if (undoing) {
        // Putting one setting back can move another, so once more.
        [self ask:name for:before];
    }
    [self announce];
}

- (void)undoOptions:(NSString *)name {
    NSDictionary *before = [self entryFor:name][@"options"];
    if (before != nil) {
        [_undoing addObject:name];
        [self ask:name for:before];
    }
}

- (void)setOption:(NSString *)code to:(NSInteger)value forScreen:(NSString *)name {
    NSMutableDictionary *entry = [self entryFor:name];
    NSDictionary *found = _options[name];
    if (found[code] == nil) {
        return;
    }
    if (entry[@"options"] == nil) {
        NSMutableDictionary *before = [NSMutableDictionary dictionary];
        for (NSString *each in found) {
            before[each] = found[each][0];
        }
        entry[@"options"] = before;
        // Saved before the first change, so Auto Set can undo all of them even after a crash.
        if (![self save]) {
            [entry removeObjectForKey:@"options"];
            return;
        }
    }
    [_undoing removeObject:name];
    [self ask:name for:@{code: @(value)}];
    // A mode can bring its own brightness and its own limit.
    NSScreen *screen = [self screenNamed:name];
    if (screen != nil && [@[@"DC", @"14"] containsObject:code]) {
        [_limits removeObjectForKey:name];
        [self readMonitor:screen then:^{ [self applyScreen:screen]; }];
    }
}

// Sends only the newest value of each setting, then reads them all again, because one can move others.
- (void)monitor:(NSString *)name setting:(NSString *)code to:(NSNumber *)value then:(void (^)(int, int))done {
    dispatch_async(_queue, ^{
        NSString *answer = run_ddc(name, value ? @[code, value.stringValue] : @[code]);
        int now = number_after(value ? @"read back " : @"current=", answer);
        int most = number_after(@"max=", answer);
        dispatch_async(dispatch_get_main_queue(), ^{ done(now, most); });
    });
}

- (void)ask:(NSString *)name for:(NSDictionary<NSString *, NSNumber *> *)values {
    BOOL busy = _asked[name].count > 0;
    _asked[name] = _asked[name] ?: [NSMutableDictionary dictionary];
    [_asked[name] addEntriesFromDictionary:values];
    [self announce];
    if (busy) {
        return;
    }
    dispatch_async(_queue, ^{
        __block NSString *code = nil;
        __block NSNumber *value = nil;
        dispatch_block_t next = ^{
            code = [self nextAsked:name];
            value = code ? self->_asked[name][code] : nil;
        };
        dispatch_sync(dispatch_get_main_queue(), next);
        while (code != nil) {
            int kept = number_after(@"read back ", run_ddc(name, @[code, value.stringValue]));
            dispatch_sync(dispatch_get_main_queue(), ^{
                [self monitor:name kept:kept of:code asked:value];
                next();
            });
        }
    });
    [self readOptions:name];
}

- (nullable NSString *)nextAsked:(NSString *)name {
    for (NSArray *known in known_options()) {
        if (_asked[name][known[0]] != nil) {
            return known[0];
        }
    }
    return nil;
}

- (void)monitor:(NSString *)name kept:(int)kept of:(NSString *)code asked:(NSNumber *)value {
    if (kept >= 0 && _options[name][code] != nil) {
        _options[name][code] = @[@(kept), _options[name][code][1]];
    }
    if (kept != value.intValue) {
        NSLog(@"%@ setting %@: asked for %@, it keeps %d", name, code, value, kept);
    }
    // A newer value may have arrived meanwhile.
    if ([_asked[name][code] isEqual:value]) {
        [_asked[name] removeObjectForKey:code];
    }
    [self announce];
}

- (void)captureTables {
    CGDisplayRestoreColorSyncSettings();
    _tables = [NSMutableDictionary dictionary];
    [_applied removeAllObjects];
    for (NSScreen *screen in NSScreen.screens) {
        CGGammaValue r[1024], g[1024], b[1024];
        uint32_t count = 0;
        if (CGGetDisplayTransferByTable(screen_id(screen), 1024, r, g, b, &count) != kCGErrorSuccess) {
            NSLog(@"FAILED: cannot read the color table of %@", screen.localizedName);
            continue;
        }
        size_t bytes = count * sizeof(CGGammaValue);
        _tables[@(screen_id(screen))] = @[[NSData dataWithBytes:r length:bytes], [NSData dataWithBytes:g length:bytes], [NSData dataWithBytes:b length:bytes]];
    }
}

- (void)setTable:(NSScreen *)screen level:(float)level warmth:(int)warmth {
    NSNumber *key = @(screen_id(screen));
    NSArray<NSData *> *base = _tables[key];
    NSString *change = [NSString stringWithFormat:@"%.4f %d", level, warmth];
    if (base == nil || [_applied[key] isEqual:change]) {
        return;
    }
    float scale[3] = {level, level, level};
    if (warmth > 0) {
        scale[1] *= 1 - 0.010f * warmth;
        scale[2] *= 1 - 0.025f * warmth;
    } else {
        scale[0] *= 1 + 0.020f * warmth;
        scale[1] *= 1 + 0.006f * warmth;
    }
    CGGammaValue table[3][1024];
    uint32_t count = (uint32_t)(base[0].length / sizeof(CGGammaValue));
    for (int channel = 0; channel < 3; channel++) {
        const CGGammaValue *from = base[channel].bytes;
        for (uint32_t i = 0; i < count; i++) {
            table[channel][i] = from[i] * scale[channel];
        }
    }
    if (CGSetDisplayTransferByTable(screen_id(screen), count, table[0], table[1], table[2]) != kCGErrorSuccess) {
        _problems[screen.localizedName] = @"macOS refused the color change.";
        NSLog(@"FAILED: cannot set the color table of %@", screen.localizedName);
        return;
    }
    _applied[key] = change;
    _ends[key] = @[@(table[0][count - 1]), @(table[1][count - 1]), @(table[2][count - 1])];
}

// macOS drops color tables after some changes, now and then seconds later and without a notice.
- (void)keepColors {
    for (NSScreen *screen in NSScreen.screens) {
        NSNumber *key = @(screen_id(screen));
        CGGammaValue table[3][1024];
        uint32_t count = 0;
        if (_applied[key] == nil || CGGetDisplayTransferByTable(screen_id(screen), 1024, table[0], table[1], table[2], &count) != kCGErrorSuccess || count == 0) {
            continue;
        }
        float off = 0;
        for (int channel = 0; channel < 3; channel++) {
            off = MAX(off, fabsf(table[channel][count - 1] - [_ends[key][channel] floatValue]));
        }
        if (off > 0.01f) {
            NSLog(@"%@ lost its colors, set again", screen.localizedName);
            [_applied removeObjectForKey:key];
            [self applyScreen:screen];
        }
    }
}

- (void)setMac:(NSScreen *)screen linear:(float)linear {
    float now = 0;
    if (get_linear(screen_id(screen), &now) == 0 && now < MAC_BLACK) {
        return;
    }
    _macSet = linear;
    NSString *problem = nil;
    if (set_linear(screen_id(screen), linear) != 0) {
        problem = @"macOS refused the brightness change.";
        NSLog(@"FAILED: cannot set the Mac's brightness");
    }
    _problems[screen.localizedName] = problem;
}

- (void)applyScreen:(NSScreen *)screen {
    NSString *name = screen.localizedName;
    NSDictionary *entry = [self entryFor:name];
    if (!_matching || entry == nil) {
        return;
    }
    NSString *kind = entry[@"kind"];
    double value = [self valueFor:entry];
    double picture = 1;
    if ([kind isEqualToString:@"mac"]) {
        [self setMac:screen linear:(float)value];
    } else if ([kind isEqualToString:@"ddc"]) {
        // Its own setting must be read and saved before the first change.
        if ([entry[@"held"] boolValue] && ![_reading containsObject:name]) {
            [self send:name percent:(int)MAX(0, lround(value))];
        }
        picture = value < 0 ? 1 + value / 100 : 1;
    } else {
        picture = value;
    }
    [self setTable:screen level:(float)picture warmth:(int)[self warmthOf:entry]];
}

- (void)applyAll {
    for (NSScreen *screen in NSScreen.screens) {
        [self applyScreen:screen];
    }
}

- (void)changeNits:(double)nits {
    if (self.best) {
        _bestNits = [self reachable:nits];
    } else {
        _state[@"nits"] = @([self reachable:nits]);
    }
    [self applyAll];
    [self saveSoon];
    [self announce];
}

// -- Taking over screens and giving them back

- (BOOL)holdMac:(NSScreen *)screen {
    CGDirectDisplayID mac = screen_id(screen);
    NSMutableDictionary *entry = [self entryFor:screen.localizedName] ?: [self addEntry:screen.localizedName kind:@"mac" most:MAC_NITS];
    if (![entry[@"held"] boolValue]) {
        float slider = 0;
        float linear = 0;
        bool automatic = false;
        if (get_brightness(mac, &slider) != 0 || get_linear(mac, &linear) != 0 || get_auto(mac, &automatic) != 0) {
            NSLog(@"FAILED: cannot read the Mac's settings, changing nothing");
            return NO;
        }
        entry[@"before"] = @{@"slider": @(slider), @"linear": @(linear), @"auto": @(automatic), @"trueTone": @(get_true_tone())};
        entry[@"held"] = @YES;
        // Saved before anything changes, so a crash can still be undone.
        if (![self save]) {
            entry[@"held"] = @NO;
            return NO;
        }
    }
    // Matching needs a steady white. On its own the Mac keeps what was chosen for it.
    NSNumber *own = entry[@"bestTrueTone"] ?: entry[@"before"][@"trueTone"];
    set_true_tone([self.best ? own : entry[@"trueTone"] boolValue]);
    if (set_auto(mac, false) != 0) {
        NSLog(@"FAILED: cannot pause macOS auto-brightness");
    }
    return YES;
}

- (void)releaseMac {
    for (NSScreen *screen in NSScreen.screens) {
        NSMutableDictionary *entry = [self entryFor:screen.localizedName];
        if (!is_mac(screen) || ![entry[@"held"] boolValue]) {
            continue;
        }
        NSDictionary *before = entry[@"before"];
        BOOL automatic = [before[@"auto"] boolValue];
        int error = set_auto(screen_id(screen), automatic);
        // With auto-brightness back on, macOS picks the level for this room itself.
        if (!automatic) {
            error |= set_linear(screen_id(screen), [before[@"linear"] floatValue]);
        }
        set_true_tone([before[@"trueTone"] boolValue]);
        entry[@"held"] = @(error != 0);
        NSLog(@"Mac back to its own settings: %@", error == 0 ? @"done" : @"FAILED");
        [self save];
    }
}

// Its own settings go first, because a picture mode brings its own brightness.
- (void)releaseMonitor:(NSScreen *)screen {
    [self undoOptions:screen.localizedName];
    [self readMonitor:screen then:^{
        [self sendBefore:screen];
        [self waitForMonitors:50 then:^{ [self announce]; }];
    }];
}

- (void)sendBefore:(NSScreen *)screen {
    NSDictionary *entry = [self entryFor:screen.localizedName];
    if (!_matching && [entry[@"kind"] isEqualToString:@"ddc"] && [entry[@"held"] boolValue]) {
        [self send:screen.localizedName percent:[entry[@"before"] intValue]];
    }
}

- (void)readMonitor:(NSScreen *)screen then:(void (^)(void))next {
    NSString *name = screen.localizedName;
    [_reading addObject:name];
    dispatch_async(_queue, ^{
        NSString *answer = run_ddc(name, @[@"10"]);
        int most = number_after(@"max=", answer);
        int percent = percent_of(number_after(@"current=", answer), most);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_reading removeObject:name];
            [self monitor:name reads:percent steps:most];
            next();
            [self announce];
        });
    });
}

- (void)monitor:(NSString *)name reads:(int)percent steps:(int)steps {
    NSMutableDictionary *entry = [self entryFor:name];
    if (percent < 0) {
        if (entry == nil) {
            // Its light is unknown, so assume it suits the day and only ever dim it.
            [self addEntry:name kind:@"software" most:[_state[@"day"] doubleValue]];
        } else if ([entry[@"kind"] isEqualToString:@"ddc"]) {
            [self monitor:name answered:-1 for:-1];
        } else {
            [_problems removeObjectForKey:name];
        }
        return;
    }
    if (![entry[@"kind"] isEqualToString:@"ddc"]) {
        entry = [self addEntry:name kind:@"ddc" most:MONITOR_NITS];
    }
    if (_problems[name] != nil && _confirmed[name] == nil) {
        NSLog(@"%@ answers again, at %d%%", name, percent);
    }
    // A refusal stays true while the monitor keeps its old value.
    if (![_confirmed[name] isEqual:@(percent)]) {
        [_problems removeObjectForKey:name];
    }
    if (_limits[name] != nil && percent > _limits[name].intValue) {
        [_limits removeObjectForKey:name];
    }
    entry[@"steps"] = @(steps);
    _confirmed[name] = @(percent);
    if (_matching && ![entry[@"held"] boolValue]) {
        entry[@"before"] = @(percent);
        entry[@"held"] = @YES;
        [self save];
    }
}

- (void)readMonitors {
    for (NSScreen *screen in NSScreen.screens) {
        NSDictionary *entry = [self entryFor:screen.localizedName];
        if (_wanted[screen.localizedName] == nil && [entry[@"kind"] isEqualToString:@"ddc"]) {
            [self readMonitor:screen then:^{}];
        }
    }
}

- (NSString *)layout {
    NSMutableString *text = [NSMutableString string];
    for (NSScreen *screen in NSScreen.screens) {
        [text appendFormat:@"%u %@ %@\n", screen_id(screen), screen.localizedName, picture_of(screen, NSZeroSize)];
    }
    return text;
}

// A sleeping screen would miss a change or wake up from it.
- (BOOL)asleep {
    for (NSScreen *screen in NSScreen.screens) {
        if (CGDisplayIsAsleep(screen_id(screen))) {
            return YES;
        }
    }
    return NO;
}

- (void)findScreens {
    if (self.asleep) {
        [self findScreensAfter:2];
        return;
    }
    NSScreen *mac = nil;
    BOOL external = NO;
    for (NSScreen *screen in NSScreen.screens) {
        if (is_mac(screen)) {
            mac = screen;
        } else {
            external = YES;
        }
    }
    [self stopFade];
    // Same screens after a sleep: asking a limited monitor for more again would only repeat its power message.
    if (![self.layout isEqualToString:_layout]) {
        [_limits removeAllObjects];
    }
    _layout = self.layout;
    _watch = (RoomWatch){0, 0};
    _readings.count = 0;
    _macSet = 0;
    [_connections removeAllObjects];
    [_highest removeAllObjects];
    [_confirmed removeAllObjects];
    [_problems removeAllObjects];
    [self readRoom];
    if (!external || self.mode == DMModeDefault) {
        _matching = NO;
        CGDisplayRestoreColorSyncSettings();
        [_applied removeAllObjects];
        [self releaseMac];
        for (NSScreen *screen in NSScreen.screens) {
            if (!is_mac(screen)) {
                [self releaseMonitor:screen];
            }
        }
        [self announce];
        return;
    }
    if (mac != nil && ![self holdMac:mac]) {
        _matching = NO;
        _problems[mac.localizedName] = @"macOS did not report its settings, so nothing was changed.";
        [self announce];
        return;
    }
    _matching = YES;
    [self captureTables];
    for (NSScreen *screen in NSScreen.screens) {
        if (!is_mac(screen)) {
            [self readMonitor:screen then:^{ [self matchRoomNow]; }];
        }
    }
    [self matchRoomNow];
    NSLog(@"found %lu screens, room %.0f lux", NSScreen.screens.count, _lux);
    [self announce];
}

- (BOOL)followsRoom {
    return self.autoOn || self.best;
}

- (void)matchRoomNow {
    [self changeNits:self.followsRoom && _lux >= 0 ? [self nitsForRoom:_lux] : self.nits];
}

// -- Room light

- (void)readRoom {
    BOOL lid_open = NO;
    for (NSScreen *screen in NSScreen.screens) {
        lid_open = lid_open || is_mac(screen);
    }
    // The sensor sits in the lid, so a closed lid would read as night.
    double lux = _pretendLux >= 0 ? _pretendLux : lid_open ? read_lux() : -1;
    if ((lux < 0) != (_lux < 0)) {
        NSLog(lux < 0 ? @"no light reading, lid %@" : @"light reading, lid %@", lid_open ? @"open" : @"closed");
    }
    if (lux < 0) {
        _readings.count = 0;
        _lux = -1;
        return;
    }
    _lux = steady(&_readings, lux);
}

- (void)sampleRoom {
    double now = NSProcessInfo.processInfo.systemUptime;
    // macOS may delay background timers, so count real time, but never a whole sleep.
    double seconds = clamp(now - _lastSample, 0, 3 * SAMPLE_SECONDS);
    _lastSample = now;
    if (self.asleep) {
        return;
    }
    [self readRoom];
    if (_matching) {
        [self keepColors];
    }
    [self keepMacAutoOff];
    [self followBrightnessKeys];
    if (++_samples % RETRY_SAMPLES == 0) {
        [self retryMonitors];
    }
    if (!_matching || !self.followsRoom || _lux < 0 || self.fading) {
        _watch = (RoomWatch){0, 0};
    } else {
        double wanted = [self reachable:[self nitsForRoom:_lux]];
        if (room_changed(&_watch, self.nits, wanted, seconds / self.pace)) {
            [self fadeTo:wanted];
        }
    }
    [self announce];
}

- (void)retryMonitors {
    for (NSScreen *screen in NSScreen.screens) {
        NSString *name = screen.localizedName;
        // Asking again after a refusal could bring up the monitor's own message each time, so only silence is retried.
        BOOL silent = _problems[name] != nil && _confirmed[name] == nil && _wanted[name] == nil && !is_mac(screen);
        if (_matching && silent) {
            [self readMonitor:screen then:^{ [self applyScreen:screen]; }];
        } else if (self.mode == DMModeDefault && silent) {
            [self releaseMonitor:screen];
        }
    }
}

- (NSScreen *)macScreen {
    for (NSScreen *screen in NSScreen.screens) {
        if (is_mac(screen)) {
            return screen;
        }
    }
    return nil;
}

// If macOS auto-brightness is switched on while matching, both would steer the Mac.
- (void)keepMacAutoOff {
    NSScreen *mac = [self macScreen];
    bool automatic = false;
    if (!_matching || mac == nil || get_auto(screen_id(mac), &automatic) != 0 || !automatic) {
        return;
    }
    NSLog(@"macOS auto-brightness was switched on, off again while matching");
    [self holdMac:mac];
    [self applyScreen:mac];
}

// Mac light when something other than this app changed it, else 0.
- (float)macChangedOutside {
    float linear = 0;
    NSScreen *mac = [self macScreen];
    if (!_matching || _macSet <= 0 || mac == nil || get_linear(screen_id(mac), &linear) != 0 || linear < MAC_BLACK) {
        return 0;
    }
    return fabs(log2(linear / _macSet)) > 0.03 ? linear : 0;
}

// Brightness keys reach only the Mac, so matched screens get the same change.
- (void)followBrightnessKeys {
    float linear = [self macChangedOutside];
    BOOL settled = linear > 0 && fabsf(linear - _macMoved) < 0.001f;
    _macMoved = linear;
    // macOS also dims an idle Mac; only a change made while someone is at the keyboard counts.
    double idle = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
    if (!settled || idle > 5 * SAMPLE_SECONDS) {
        return;
    }
    NSScreen *mac = [self macScreen];
    double wanted = linear * MAC_NITS;
    if (self.best) {
        NSLog(@"brightness keys: Mac at %.0f nits", wanted);
        [self setNits:wanted forScreen:mac.localizedName];
        return;
    }
    double hand = log2([self nitsFor:[self entryFor:mac.localizedName]] / self.nits);
    NSLog(@"brightness keys: Mac at %.0f nits, the other screens follow", wanted);
    [self setAllNits:wanted / exp2(hand)];
    // Past what the weakest screen reaches, the Mac goes on alone.
    [self setNits:wanted forScreen:mac.localizedName];
}

- (BOOL)waiting {
    return _watch.direction != 0;
}

- (BOOL)fading {
    return _fadeTimer != nil;
}

- (void)stopFade {
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    if (_fadeActivity != nil) {
        [NSProcessInfo.processInfo endActivity:_fadeActivity];
        _fadeActivity = nil;
    }
}

- (void)fadeTo:(double)nits {
    [self stopFade];
    NSLog(@"room %.0f lux: %.0f to %.0f nits", _lux, self.nits, nits);
    _fadeTarget = nits;
    // Without this, macOS slows timers of background apps and the fade turns into steps.
    _fadeActivity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep reason:@"Fading screen brightness"];
    _fadeTimer = [NSTimer scheduledTimerWithTimeInterval:FADE_TICK repeats:YES block:^(NSTimer *t) {
        (void)t;
        if ([self macChangedOutside] > 0) {
            [self stopFade];
            return;
        }
        // A monitor can show its limit during the fade, and a target out of reach would never end it.
        double target = [self reachable:self->_fadeTarget];
        double left = log2(target / self.nits);
        double step = FADE_TICK / FADE_SECONDS_PER_DOUBLING / self.pace;
        if (fabs(left) <= step) {
            [self stopFade];
            [self changeNits:target];
            return;
        }
        [self changeNits:self.nits * exp2(clamp(left, -step, step))];
    }];
}

- (void)setAutoOn:(BOOL)on {
    _state[@"auto"] = @(on);
    [self save];
    [self stopFade];
    _watch = (RoomWatch){0, 0};
    if (on && _matching && _lux >= 0) {
        [self fadeTo:[self reachable:[self nitsForRoom:_lux]]];
    }
    NSLog(@"auto %@", on ? @"on" : @"off");
    [self announce];
}

- (void)setMode:(DMMode)mode {
    if (mode == self.mode) {
        return;
    }
    _state[@"mode"] = @(mode);
    _bestNits = 0;
    [self save];
    NSLog(@"mode: %@", @[@"matched", @"every screen at its best", @"default, every screen as it was"][mode]);
    [self findScreens];
}

- (void)pretendLux:(double)lux {
    _pretendLux = lux;
    NSLog(lux >= 0 ? @"pretending %.0f lux" : @"back to the real sensor", lux);
}

// -- Changes by hand

- (void)setAllNits:(double)nits {
    [self stopFade];
    _watch = (RoomWatch){0, 0};
    double wanted = [self reachable:nits];
    // With Auto on, this teaches the night or day brightness, whichever is nearer to the room now.
    if (self.autoOn && _lux >= 0) {
        double night = log2([_state[@"night"] doubleValue]);
        double day = log2([_state[@"day"] doubleValue]);
        solve_ends(&night, &day, room_level(_lux), log2(wanted), log2(LOWEST_NITS), log2(MAC_NITS));
        // A dark room never gets more light than a lit one.
        if (night > day) {
            night = log2(wanted);
            day = night;
        }
        _state[@"night"] = @(exp2(night));
        _state[@"day"] = @(exp2(day));
    }
    [self changeNits:wanted];
}

- (void)setNits:(double)nits forScreen:(NSString *)name {
    NSMutableDictionary *entry = [self entryFor:name];
    NSString *kind = entry[@"kind"];
    if (entry == nil) {
        return;
    }
    double most = [entry[@"most"] doubleValue];
    double wanted = clamp(nits, light_of(kind, most, lowest_value(kind)), [self mostNitsOf:name]);
    if (self.best) {
        entry[@"bestHand"] = @(log2(wanted / best_nits(most, self.nits)));
    } else {
        double night = [entry[@"night"] doubleValue];
        double day = [entry[@"day"] doubleValue];
        solve_ends(&night, &day, hand_level(self.nits), log2(wanted / self.nits), -4, 4);
        entry[@"night"] = @(night);
        entry[@"day"] = @(day);
    }
    [self finishChange:name];
    if (_wanted[name] != nil) {
        [_byHand addObject:name];
    }
}

- (void)setPercent:(double)percent forScreen:(NSString *)name {
    NSDictionary *entry = [self entryFor:name];
    NSString *kind = entry[@"kind"];
    double value = percent / 100;
    if ([kind isEqualToString:@"ddc"]) {
        value = percent;
    } else if ([kind isEqualToString:@"mac"]) {
        value = pow(percent / 100, SCREEN_GAMMA);
    }
    [self setNits:light_of(kind, [entry[@"most"] doubleValue], value) forScreen:name];
}

- (void)setWarmth:(NSInteger)warmth forScreen:(NSString *)name {
    [self entryFor:name][self.best ? @"bestWarmth" : @"warmth"] = @((int)clamp(warmth, -15, 15));
    [self finishChange:name];
}

- (BOOL)moveScreen:(CGDirectDisplayID)display by:(NSSize)distance {
    // The screen with the menu bar comes first. macOS counts from its top left corner, with y down.
    NSRect main = NSScreen.screens.firstObject.frame;
    NSMutableArray *others = [NSMutableArray array];
    NSScreen *moving = nil;
    for (NSScreen *screen in NSScreen.screens) {
        if (screen_id(screen) == display) {
            moving = screen;
        } else {
            [others addObject:[NSValue valueWithRect:screen.frame]];
        }
    }
    NSRect target = docked(NSOffsetRect(moving.frame, distance.width, distance.height), others);
    if (moving == nil || others.count == 0 || NSEqualRects(target, moving.frame)) {
        return YES;
    }
    if (moving == NSScreen.screens.firstObject) {
        main = target;
    }
    CGDisplayConfigRef change = NULL;
    BOOL ok = CGBeginDisplayConfiguration(&change) == kCGErrorSuccess;
    for (NSScreen *screen in NSScreen.screens) {
        NSRect place = screen == moving ? target : screen.frame;
        int x = (int)lround(NSMinX(place) - NSMinX(main));
        int y = (int)lround(NSMaxY(main) - NSMaxY(place));
        ok = ok && CGConfigureDisplayOrigin(change, screen_id(screen), x, y) == kCGErrorSuccess;
    }
    if (ok) {
        ok = CGCompleteDisplayConfiguration(change, kCGConfigurePermanently) == kCGErrorSuccess;
    } else {
        CGCancelDisplayConfiguration(change);
    }
    NSLog(@"%@%@ to %@", ok ? @"moved " : @"FAILED: cannot move ", moving.localizedName, NSStringFromPoint(target.origin));
    return ok;
}

- (void)setTrueTone:(BOOL)on {
    [self entryFor:[self macScreen].localizedName][self.best ? @"bestTrueTone" : @"trueTone"] = @(on);
    set_true_tone(on);
    [self saveSoon];
    [self announce];
}

// What is recommended for the room now, in the mode that is on: forgets what was learned and what was set by hand.
- (void)setAllAutomatically {
    [self stopFade];
    _watch = (RoomWatch){0, 0};
    _state[@"pace"] = @1;
    if (!self.best) {
        [_state addEntriesFromDictionary:@{@"auto": @YES, @"night": @(NIGHT_NITS), @"day": @(DAY_NITS)}];
    }
    for (NSScreen *screen in NSScreen.screens) {
        [self setAutomatically:screen.localizedName];
    }
    [self matchRoomNow];
}

- (void)setAutomatically:(NSString *)name {
    NSMutableDictionary *entry = [self entryFor:name];
    NSScreen *screen = [self screenNamed:name];
    if (!_matching || screen == nil) {
        return;
    }
    NSLog(@"auto set: %@", name);
    if (self.best) {
        [entry removeObjectsForKeys:@[@"bestHand", @"bestWarmth", @"bestTrueTone"]];
    } else {
        entry[@"night"] = @0.0;
        entry[@"day"] = @0.0;
        entry[@"warmth"] = entry[@"autoWarmth"];
        entry[@"trueTone"] = @NO;
    }
    [_applied removeObjectForKey:@(screen_id(screen))];
    [_problems removeObjectForKey:name];
    [_limits removeObjectForKey:name];
    [self undoOptions:name];
    if (is_mac(screen)) {
        [self holdMac:screen];
        [self finishChange:name];
    } else {
        [self readMonitor:screen then:^{ [self finishChange:name]; }];
        [self announce];
    }
}

- (void)finishChange:(NSString *)name {
    NSScreen *screen = [self screenNamed:name];
    if (screen != nil) {
        [self applyScreen:screen];
    }
    [self saveSoon];
    [self announce];
}

// -- Life cycle

- (void)start {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        (void)note;
        // Also sent for changes that leave the screens as they are, such as a moved Dock.
        NSArray *places = [NSScreen.screens valueForKey:@"frame"];
        if (![self.layout isEqualToString:self->_layout]) {
            [self findScreensAfter:3];
        } else if (![places isEqual:self->_places] && self->_matching) {
            [self keepColors];
        }
        self->_places = places;
        [self announce];
    }];
    // macOS drops custom color tables while screens sleep.
    for (NSNotificationName name in @[NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification]) {
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            (void)note;
            [self findScreensAfter:2];
        }];
    }
    [self findScreens];
    NSTimer *sampler = [NSTimer scheduledTimerWithTimeInterval:SAMPLE_SECONDS repeats:YES block:^(NSTimer *t) { (void)t; [self sampleRoom]; }];
    sampler.tolerance = 0.5;
}

// Screens blink off and on while plugging or waking, so let them settle first.
- (void)findScreensAfter:(double)seconds {
    [_settleTimer invalidate];
    _settleTimer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *t) { (void)t; [self findScreens]; }];
}

- (void)stop:(void (^)(void))done {
    [self stopFade];
    [_settleTimer invalidate];
    _matching = NO;
    CGDisplayRestoreColorSyncSettings();
    [self releaseMac];
    for (NSScreen *screen in NSScreen.screens) {
        [self sendBefore:screen];
    }
    [self waitForMonitors:50 then:done];
}

// Waits up to 5 s for the monitors to confirm, then marks the confirmed ones as given back.
- (void)waitForMonitors:(int)tries then:(void (^)(void))done {
    if (_wanted.count > 0 && tries > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{ [self waitForMonitors:tries - 1 then:done]; });
        return;
    }
    for (NSScreen *screen in NSScreen.screens) {
        NSMutableDictionary *entry = [self entryFor:screen.localizedName];
        // The wait can outlast the choice, and then the screens are taken over again.
        BOOL waiting = !_matching && _wanted[screen.localizedName] == nil && [entry[@"held"] boolValue];
        if (waiting && [entry[@"kind"] isEqualToString:@"ddc"] && [_confirmed[screen.localizedName] isEqual:entry[@"before"]]) {
            entry[@"held"] = @NO;
            NSLog(@"%@ back to %@%%", screen.localizedName, entry[@"before"]);
        }
    }
    [self save];
    done();
}

// -- Self-check

+ (int)selfcheck {
    __block int failed = 0;
#define CHECK(condition) if (!(condition)) { fprintf(stderr, "FAILED: %s (line %d)\n", #condition, __LINE__); failed++; }
    // Every macOS interface the app needs is there.
    CHECK(load_apis());
    CHECK(fabs(nits_for_room(0, 50, 140) - 50) < 0.01);
    CHECK(fabs(nits_for_room(DARK_LUX, 50, 140) - 50) < 0.01);
    CHECK(fabs(nits_for_room(LIT_LUX, 50, 140) - 140) < 0.01);
    CHECK(nits_for_room(100, 50, 140) > nits_for_room(50, 50, 140));
    CHECK(nits_for_room(1000, 50, 140) > 140);
    CHECK(fabs(best_nits(600, NIGHT_NITS) - BEST_NIGHT_NITS) < 0.01 && fabs(best_nits(600, DAY_NITS) - 600) < 0.01);
    CHECK(best_nits(600, 100) > best_nits(155, 100) && best_nits(60, NIGHT_NITS) == 60);

    for (NSString *kind in @[@"mac", @"ddc", @"software"]) {
        double most = 350;
        double least = light_of(kind, most, lowest_value(kind));
        CHECK(fabs(light_of(kind, most, highest_value(kind)) - most) < 0.01);
        for (double nits = least; nits <= most; nits += 5) {
            CHECK(fabs(light_of(kind, most, value_for(kind, most, nits)) - nits) < 0.01);
        }
        CHECK(value_for(kind, most, 5000) == highest_value(kind));
        CHECK(value_for(kind, most, 0.001) == lowest_value(kind));
    }

    double levels[] = {0, 0.2, 0.5, 0.6, 0.9, 1, 1.4};
    for (int i = 0; i < 7; i++) {
        for (double wanted = 20; wanted <= 80; wanted += 5) {
            double low = 40, high = 60;
            solve_ends(&low, &high, levels[i], wanted, 0, 100);
            CHECK(fabs(between(low, high, levels[i]) - wanted) < 0.001);
        }
    }

    double nits = DAY_NITS;
    CHECK(changes_for(^(double s) { return 255 + 25 * sin(s); }, 3600, &nits) == 0);
    CHECK(changes_for(^(double s) { return s >= 60 && s < 66 ? 5.0 : 255.0; }, 600, &nits) == 0);
    CHECK(changes_for(^(double s) { return fmod(s, 8) < 4 ? 15.0 : 255.0; }, 600, &nits) == 0);
    CHECK(changes_for(^(double s) { return fmod(s, 90) < 45 ? 255.0 : 170.0; }, 3600, &nits) == 0);
    CHECK(changes_for(^(double s) { return s < 60 ? 255.0 : 15.0; }, 72, &nits) == 1);
    CHECK(fabs(nits - nits_for_room(15, NIGHT_NITS, DAY_NITS)) < 0.01);
    nits = DAY_NITS;
    int dusk = changes_for(^(double s) { return 255 * pow(10.0 / 255, s / 7200); }, 7200, &nits);
    CHECK(dusk >= 3 && dusk <= 12);

    NSDictionary *offers = offers_in(@"(prot(monitor)type(LCD)vcp(02 10 14(01 05 0B) 60(1B 11 ) DC(00 03 ) DF)mccs_ver(2.1))");
    CHECK(offers.count == 6);
    CHECK([offers[@"14"] isEqual:(@[@1, @5, @11])]);
    CHECK([offers[@"DC"] isEqual:(@[@0, @3])]);
    CHECK([offers[@"10"] isEqual:@[]]);
    CHECK(offers_in(@"no list").count == 0 && offers_in(nil).count == 0);
    CHECK(number_after(@"max=", @"current=30 max=100") == 100 && number_after(@"max=", nil) == -1);

    NSSize none = NSZeroSize, hd = {1360, 768}, full_hd = {1920, 1080}, uhd = {3840, 2160}, retina = {5120, 2880}, uhd8 = {7680, 4320};
    CHECK(NSEqualSizes(panel_size(uhd, uhd, retina), uhd));
    CHECK(NSEqualSizes(panel_size(full_hd, hd, hd), hd));
    CHECK(NSEqualSizes(panel_size(uhd8, uhd, uhd), uhd8));
    CHECK(NSEqualSizes(panel_size(uhd, full_hd, uhd), uhd));
    CHECK(NSEqualSizes(panel_size(none, hd, none), hd) && NSEqualSizes(panel_size(uhd, none, hd), uhd));
    CHECK([named_size(uhd) isEqualToString:@"4K (3840 × 2160)"] && [named_size(NSMakeSize(2160, 3840)) hasPrefix:@"4K"]);
    // A monitor of 1920 x 1080 with a small one on its left and a laptop on its right, bottoms in line.
    NSRect big = {{0, 0}, {1920, 1080}}, small = {{-1360, 0}, {1360, 768}}, laptop = {{1920, 0}, {1512, 982}};
    NSArray *around_small = @[[NSValue valueWithRect:big], [NSValue valueWithRect:laptop]], *around_laptop = @[[NSValue valueWithRect:big], [NSValue valueWithRect:small]];
    CHECK(NSEqualRects(docked(small, around_small), small));
    CHECK(NSEqualRects(docked(NSOffsetRect(small, 4900, 30), around_small), NSMakeRect(1920 + 1512, 0, 1360, 768)));
    CHECK(NSEqualRects(docked(NSOffsetRect(small, 90, 290), around_small), NSMakeRect(-1360, 1080 - 768, 1360, 768)));
    CHECK(NSEqualRects(docked(NSOffsetRect(small, -500, 120), around_small), NSMakeRect(-1360, 156, 1360, 768)));
    CHECK(NSEqualRects(docked(NSMakeRect(230, -900, 1512, 982), around_laptop), NSMakeRect(204, -982, 1512, 982)));
    CHECK(NSEqualRects(docked(NSOffsetRect(small, 0, 3000), around_small), NSMakeRect(-1260, 1080, 1360, 768)));
    CHECK(!NSIntersectsRect(docked(NSOffsetRect(small, 1700, 100), around_small), big) && !NSIntersectsRect(docked(NSOffsetRect(small, 1700, 100), around_small), laptop));
    CHECK([named_size(uhd8) hasPrefix:@"8K"] && [named_size(retina) hasPrefix:@"5K"] && [named_size(hd) isEqualToString:@"1360 × 768"]);
#undef CHECK
    printf(failed ? "selfcheck: %d FAILED\n" : "selfcheck ok\n", failed);
    return failed ? 1 : 0;
}
@end
