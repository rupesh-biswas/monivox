// Monivox: volume keys for monitor speakers on Apple Silicon Macs.
// macOS gives DisplayPort and HDMI audio no volume control; Monivox sets the monitor's own
// speaker volume over DDC/CI (VCP 0x62) instead.
// Usage: monivox | monivox 40 | monivox +5 | monivox -5 | monivox --keys | monivox --hud 40

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hidsystem/ev_keymap.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ponytail: private Apple Silicon API (same one m1ddc and MonitorControl use); a macOS update can break it.
typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *buffer, uint32_t size);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t dataAddress, void *buffer, uint32_t size);

#define DDC_CHIP 0x37
#define DDC_HOST 0x51
#define EDID_CHIP 0x50
#define EDID_LENGTH 128
#define VCP_VOLUME 0x62
#define READ_ATTEMPTS 4
#define WRITE_REPEATS 2
#define WRITE_WAIT_US 10000
#define READ_WAIT_US 50000
#define NAME_SIZE 64

#define KEY_STEP 6
#define UNMUTE_FALLBACK 20

// -- Which monitor: the one macOS is sending sound to

// Writes the default output's name and returns 1 when that output is a DisplayPort or HDMI monitor.
static int monitor_output_name(char *name, size_t name_size) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectID device = 0;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device) != noErr) {
        return 0;
    }
    UInt32 transport = 0;
    address.mSelector = kAudioDevicePropertyTransportType;
    size = sizeof(transport);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &transport) != noErr) {
        return 0;
    }
    if (transport != kAudioDeviceTransportTypeDisplayPort && transport != kAudioDeviceTransportTypeHDMI) {
        return 0;
    }
    CFStringRef device_name = NULL;
    address.mSelector = kAudioObjectPropertyName;
    size = sizeof(device_name);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &device_name) != noErr || device_name == NULL) {
        return 0;
    }
    Boolean converted = CFStringGetCString(device_name, name, (CFIndex)name_size, kCFStringEncodingUTF8);
    CFRelease(device_name);
    return converted ? 1 : 0;
}

// EDID descriptor 0xFC holds the product name, LF-terminated and space-padded.
static void edid_product_name(const UInt8 *edid, char *out, size_t out_size) {
    out[0] = '\0';
    for (int d = 54; d <= 108; d += 18) {
        int is_name = edid[d] == 0 && edid[d + 1] == 0 && edid[d + 2] == 0 && edid[d + 3] == 0xFC;
        if (!is_name) {
            continue;
        }
        size_t len = 0;
        for (int k = 5; k < 18 && edid[d + k] != 0x0A && len + 1 < out_size; k++) {
            out[len] = (char)edid[d + k];
            len++;
        }
        while (len > 0 && out[len - 1] == ' ') {
            len--;
        }
        out[len] = '\0';
        return;
    }
}

static int is_external(io_service_t proxy) {
    CFTypeRef location = IORegistryEntryCreateCFProperty(proxy, CFSTR("Location"), kCFAllocatorDefault, 0);
    if (location == NULL) {
        return 0;
    }
    int external = CFGetTypeID(location) == CFStringGetTypeID() &&
                   CFStringCompare(location, CFSTR("External"), 0) == kCFCompareEqualTo;
    CFRelease(location);
    return external;
}

// Matches by EDID name, so a second monitor never gets the command.
static IOAVServiceRef find_display(const char *wanted_name) {
    io_iterator_t iter = MACH_PORT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) != KERN_SUCCESS) {
        return NULL;
    }
    IOAVServiceRef found = NULL;
    io_service_t proxy;
    while (found == NULL && (proxy = IOIteratorNext(iter)) != MACH_PORT_NULL) {
        if (is_external(proxy)) {
            IOAVServiceRef service = IOAVServiceCreateWithService(kCFAllocatorDefault, proxy);
            if (service != NULL) {
                UInt8 edid[EDID_LENGTH] = {0};
                char name[NAME_SIZE];
                IOReturn err = IOAVServiceReadI2C(service, EDID_CHIP, 0x00, edid, EDID_LENGTH);
                edid_product_name(edid, name, sizeof(name));
                if (err == kIOReturnSuccess && strcmp(name, wanted_name) == 0) {
                    found = service;
                } else {
                    CFRelease(service);
                }
            }
        }
        IOObjectRelease(proxy);
    }
    IOObjectRelease(iter);
    return found;
}

// -- DDC/CI volume

static int write_packet(IOAVServiceRef service, UInt8 *packet, uint32_t length) {
    for (int i = 0; i < WRITE_REPEATS; i++) {
        usleep(WRITE_WAIT_US);
        if (IOAVServiceWriteI2C(service, DDC_CHIP, DDC_HOST, packet, length) != kIOReturnSuccess) {
            return 0;
        }
    }
    return 1;
}

// Returns 1 with values, 0 when no valid reply came back, -1 when the monitor says VCP 0x62 is unsupported.
static int read_volume(IOAVServiceRef service, int *current, int *maximum) {
    UInt8 request[4] = {0x82, 0x01, VCP_VOLUME, 0};
    request[3] = 0x6E ^ DDC_HOST ^ request[0] ^ request[1] ^ request[2];
    for (int attempt = 0; attempt < READ_ATTEMPTS; attempt++) {
        if (!write_packet(service, request, sizeof(request))) {
            continue;
        }
        usleep(READ_WAIT_US);
        UInt8 reply[12] = {0};
        if (IOAVServiceReadI2C(service, DDC_CHIP, DDC_HOST, reply, sizeof(reply)) != kIOReturnSuccess) {
            continue;
        }
        // reply: 6E 88 02 result vcp type maxHi maxLo curHi curLo checksum
        int header_ok = reply[0] == 0x6E && (reply[1] == 0x88 || reply[1] == DDC_HOST) && reply[2] == 0x02 && reply[4] == VCP_VOLUME;
        UInt8 checksum = 0x50 ^ 0x6E ^ 0x88;
        for (int i = 2; i < 10; i++) {
            checksum ^= reply[i];
        }
        if (!header_ok || checksum != reply[10]) {
            continue;
        }
        if (reply[3] == 0x01) {
            return -1;
        }
        if (reply[3] != 0x00) {
            continue;
        }
        *maximum = (reply[6] << 8) | reply[7];
        *current = (reply[8] << 8) | reply[9];
        return 1;
    }
    return 0;
}

static int write_volume(IOAVServiceRef service, int value) {
    UInt8 command[6] = {0x84, 0x03, VCP_VOLUME, (UInt8)(value >> 8), (UInt8)(value & 0xFF), 0};
    command[5] = 0x6E ^ DDC_HOST ^ command[0] ^ command[1] ^ command[2] ^ command[3] ^ command[4];
    return write_packet(service, command, sizeof(command));
}

// A write can return OK without landing, so every change is read back.
static int set_and_confirm(IOAVServiceRef service, int target, int *confirmed) {
    int maximum = 0;
    *confirmed = -1;
    if (!write_volume(service, target)) {
        return 0;
    }
    if (read_volume(service, confirmed, &maximum) != 1) {
        return 0;
    }
    return *confirmed == target;
}

static int clamp(int value, int maximum) {
    if (value < 0) {
        return 0;
    }
    if (value > maximum) {
        return maximum;
    }
    return value;
}


// -- On-screen level indicator, styled like the macOS 26+ system volume indicator:
//    a glass capsule under the menu bar, top right, speaker symbol plus a 16-segment bar. Never takes focus.

#define HUD_WIDTH 305
#define HUD_HEIGHT 58
#define HUD_RIGHT_INSET 30
#define HUD_TOP_GAP 8
#define HUD_SEGMENTS 16
#define HUD_PERCENT_WIDTH 44

@interface MonivoxLevelBar : NSView
@property (nonatomic) double fraction;
@end

@implementation MonivoxLevelBar
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGFloat gap = 2;
    CGFloat height = 5;
    NSRect bar = NSMakeRect(0, NSMidY(self.bounds) - height / 2, NSWidth(self.bounds), height);
    [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:height / 2 yRadius:height / 2] addClip];
    CGFloat segment_width = (NSWidth(bar) - gap * (HUD_SEGMENTS - 1)) / HUD_SEGMENTS;
    double filled = self.fraction * HUD_SEGMENTS;
    for (int i = 0; i < HUD_SEGMENTS; i++) {
        NSRect segment = NSMakeRect(i * (segment_width + gap), NSMinY(bar), segment_width, height);
        [NSColor.tertiaryLabelColor setFill];
        NSRectFillUsingOperation(segment, NSCompositingOperationSourceOver);
        double part = filled - i;
        if (part > 0) {
            NSRect lit = segment;
            lit.size.width = segment_width * (part < 1 ? part : 1);
            [NSColor.labelColor setFill];
            NSRectFillUsingOperation(lit, NSCompositingOperationSourceOver);
        }
    }
}
@end

static NSPanel *hud_panel = nil;
static NSImageView *hud_icon = nil;
static MonivoxLevelBar *hud_bar = nil;
static NSTextField *hud_error = nil;
static NSTextField *hud_percent = nil;
static NSTimer *hud_timer = nil;

// macOS shows its indicator where the user is looking; the pointer's screen is the closest signal.
static NSScreen *screen_with_pointer(void) {
    NSPoint pointer = NSEvent.mouseLocation;
    for (NSScreen *screen in NSScreen.screens) {
        if (NSMouseInRect(pointer, screen.frame, NO)) {
            return screen;
        }
    }
    return NSScreen.mainScreen;
}

static NSTimeInterval fade_duration(NSTimeInterval normal) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? 0 : normal;
}

// Liquid Glass on macOS 26+, the HUD material before it; both follow Reduce Transparency on their own.
static NSView *make_background(NSRect frame, NSView **content) {
    if (@available(macOS 26.0, *)) {
        NSGlassEffectView *glass = [[NSGlassEffectView alloc] initWithFrame:frame];
        glass.cornerRadius = HUD_HEIGHT / 2.0;
        *content = [[NSView alloc] initWithFrame:frame];
        glass.contentView = *content;
        return glass;
    }
    NSVisualEffectView *blur = [[NSVisualEffectView alloc] initWithFrame:frame];
    blur.material = NSVisualEffectMaterialHUDWindow;
    blur.state = NSVisualEffectStateActive;
    blur.maskImage = [NSImage imageWithSize:frame.size flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:HUD_HEIGHT / 2.0 yRadius:HUD_HEIGHT / 2.0] fill];
        return YES;
    }];
    *content = blur;
    return blur;
}

static void build_hud(void) {
    NSRect frame = NSMakeRect(0, 0, HUD_WIDTH, HUD_HEIGHT);
    NSWindowStyleMask style = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    hud_panel = [[NSPanel alloc] initWithContentRect:frame styleMask:style backing:NSBackingStoreBuffered defer:NO];
    hud_panel.level = NSStatusWindowLevel;
    hud_panel.opaque = NO;
    hud_panel.backgroundColor = NSColor.clearColor;
    hud_panel.ignoresMouseEvents = YES;
    hud_panel.hasShadow = YES;
    hud_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                                   NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;

    NSView *content = nil;
    hud_panel.contentView = make_background(frame, &content);

    hud_icon = [[NSImageView alloc] initWithFrame:NSMakeRect(20, (HUD_HEIGHT - 30) / 2.0, 30, 30)];
    hud_icon.contentTintColor = NSColor.labelColor;
    hud_icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:20 weight:NSFontWeightMedium];
    [content addSubview:hud_icon];

    hud_bar = [[MonivoxLevelBar alloc] initWithFrame:NSMakeRect(61, 0, HUD_WIDTH - 61 - 30 - HUD_PERCENT_WIDTH, HUD_HEIGHT)];
    [content addSubview:hud_bar];

    // monospaced digits keep the bar still while the number changes width
    hud_percent = [NSTextField labelWithString:@""];
    hud_percent.frame = NSMakeRect(HUD_WIDTH - 24 - HUD_PERCENT_WIDTH, (HUD_HEIGHT - 18) / 2.0, HUD_PERCENT_WIDTH, 18);
    hud_percent.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    hud_percent.textColor = NSColor.labelColor;
    hud_percent.alignment = NSTextAlignmentRight;
    [content addSubview:hud_percent];

    hud_error = [NSTextField labelWithString:@""];
    hud_error.frame = NSMakeRect(61, (HUD_HEIGHT - 18) / 2.0, HUD_WIDTH - 61 - 20, 18);
    hud_error.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    hud_error.textColor = NSColor.secondaryLabelColor;
    hud_error.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:hud_error];
}

// error != nil shows the failure text instead of a level, so a dead DDC link never looks like a value.
static void show_hud(NSString *display, int volume, int maximum, NSString *error) {
    if (hud_panel == nil) {
        build_hud();
    }
    double fraction = maximum > 0 ? (double)volume / maximum : 0;
    NSString *announcement;
    if (error != nil) {
        hud_icon.image = [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill" accessibilityDescription:@"Error"];
        hud_error.stringValue = error;
        announcement = error;
    } else if (volume == 0) {
        hud_icon.image = [NSImage imageWithSystemSymbolName:@"speaker.slash.fill" accessibilityDescription:@"Muted"];
        announcement = [NSString stringWithFormat:@"%@ muted", display];
    } else {
        hud_icon.image = [NSImage imageWithSystemSymbolName:@"speaker.wave.3.fill" variableValue:fraction accessibilityDescription:@"Volume"];
        announcement = [NSString stringWithFormat:@"%@ volume %d percent", display, (int)lround(fraction * 100)];
    }
    hud_error.hidden = error == nil;
    hud_bar.hidden = error != nil;
    hud_percent.hidden = error != nil;
    hud_percent.stringValue = [NSString stringWithFormat:@"%d%%", (int)lround(fraction * 100)];
    hud_bar.fraction = fraction;
    hud_bar.needsDisplay = YES;

    NSRect visible = screen_with_pointer().visibleFrame;
    NSPoint origin = NSMakePoint(NSMaxX(visible) - HUD_WIDTH - HUD_RIGHT_INSET, NSMaxY(visible) - HUD_HEIGHT - HUD_TOP_GAP);
    [hud_panel setFrameOrigin:origin];
    if (!hud_panel.visible) {
        hud_panel.alphaValue = 0;
        [hud_panel orderFrontRegardless];
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = fade_duration(0.12);
        hud_panel.animator.alphaValue = 1;
    }];
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification, @{
        NSAccessibilityAnnouncementKey: announcement,
        NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium),
    });

    [hud_timer invalidate];
    hud_timer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:NO block:^(NSTimer *timer) {
        (void)timer;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = fade_duration(0.35);
            hud_panel.animator.alphaValue = 0;
        } completionHandler:^{
            if (hud_panel.alphaValue == 0) {
                [hud_panel orderOut:nil];
            }
        }];
    }];
}

static void show_hud_async(NSString *display, int volume, int maximum, NSString *error) {
    dispatch_async(dispatch_get_main_queue(), ^{
        show_hud(display, volume, maximum, error);
    });
}

// -- Volume-key listener: acts only while a monitor is the sound output; otherwise keys behave as usual

static CFMachPortRef event_tap = NULL;
static dispatch_queue_t ddc_queue;
static atomic_int pending_steps = 0;
static atomic_int pending_mutes = 0;
static int volume_before_mute = 0;

// Drains every key press queued so far in one DDC round trip, so holding a key does not lag.
static void apply_pending_keys(NSString *display) {
    int steps = atomic_exchange(&pending_steps, 0);
    int mutes = atomic_exchange(&pending_mutes, 0);
    if (steps == 0 && mutes == 0) {
        return;
    }
    IOAVServiceRef service = find_display(display.UTF8String);
    if (service == NULL) {
        NSLog(@"key ignored: no DDC connection to %@", display);
        show_hud_async(display, 0, 0, [NSString stringWithFormat:@"%@: no DDC connection", display]);
        return;
    }
    int current = 0;
    int maximum = 0;
    if (read_volume(service, &current, &maximum) != 1) {
        NSLog(@"key ignored: %@ gave no valid DDC reply", display);
        show_hud_async(display, 0, 0, [NSString stringWithFormat:@"%@: no DDC reply", display]);
        CFRelease(service);
        return;
    }
    int target = current;
    if (mutes % 2 == 1) {
        if (current > 0) {
            volume_before_mute = current;
            target = 0;
        } else {
            target = volume_before_mute > 0 ? volume_before_mute : UNMUTE_FALLBACK;
        }
    }
    target = clamp(target + steps * KEY_STEP, maximum);
    if (target == current) {
        show_hud_async(display, current, maximum, nil);
        CFRelease(service);
        return;
    }
    int confirmed = -1;
    if (set_and_confirm(service, target, &confirmed)) {
        NSLog(@"%@ volume %d -> %d", display, current, confirmed);
        show_hud_async(display, confirmed, maximum, nil);
    } else {
        NSLog(@"%@ volume write failed: wanted %d, monitor reads %d", display, target, confirmed);
        show_hud_async(display, 0, 0, [NSString stringWithFormat:@"%@: volume change failed", display]);
    }
    CFRelease(service);
}

static CGEventRef on_event(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(event_tap, true);
        return event;
    }
    if (type != (CGEventType)NSEventTypeSystemDefined) {
        return event;
    }
    NSEvent *ns_event = [NSEvent eventWithCGEvent:event];
    // subtype 8 = auxiliary control buttons (media keys)
    if (ns_event.subtype != 8) {
        return event;
    }
    long data1 = ns_event.data1;
    int key = (int)((data1 & 0xFFFF0000) >> 16);
    int is_down = ((data1 & 0xFF00) >> 8) == 0x0A;
    int is_volume_key = key == NX_KEYTYPE_SOUND_UP || key == NX_KEYTYPE_SOUND_DOWN || key == NX_KEYTYPE_MUTE;
    if (!is_volume_key) {
        return event;
    }
    char name[NAME_SIZE];
    if (!monitor_output_name(name, sizeof(name))) {
        return event;
    }
    if (is_down) {
        if (key == NX_KEYTYPE_SOUND_UP) {
            atomic_fetch_add(&pending_steps, 1);
        } else if (key == NX_KEYTYPE_SOUND_DOWN) {
            atomic_fetch_add(&pending_steps, -1);
        } else {
            atomic_fetch_add(&pending_mutes, 1);
        }
        NSString *display = @(name);
        dispatch_async(ddc_queue, ^{
            apply_pending_keys(display);
        });
    }
    // Swallow both down and up so macOS does not flash its "no volume" icon.
    return NULL;
}

// Accessory policy: no Dock icon, never activates, so the HUD cannot steal focus.
static void start_background_app(void) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}

static NSString *prompt_marker_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/io.github.rupesh-biswas.monivox.prompted"];
}

// AXIsProcessTrusted keeps its first answer for the life of a process, so while waiting the listener
// exits and launchd starts a fresh one. The system prompt shows once per install (install.sh clears the marker).
static int wait_for_permission(void) {
    NSString *marker = prompt_marker_path();
    if (![NSFileManager.defaultManager fileExistsAtPath:marker]) {
        NSDictionary *options = @{(__bridge id)kAXTrustedCheckOptionPrompt: @YES};
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
        [NSFileManager.defaultManager createFileAtPath:marker contents:nil attributes:nil];
    }
    NSLog(@"waiting for permission: System Settings > Privacy & Security > Accessibility > Monivox");
    sleep(10);
    return 75;
}

static int run_key_listener(void) {
    start_background_app();
    if (!AXIsProcessTrusted()) {
        return wait_for_permission();
    }
    ddc_queue = dispatch_queue_create("monivox.ddc", DISPATCH_QUEUE_SERIAL);
    event_tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                 CGEventMaskBit(NSEventTypeSystemDefined), on_event, NULL);
    if (event_tap == NULL) {
        NSLog(@"event tap creation failed (Accessibility granted: %d)", AXIsProcessTrusted());
        return 5;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, event_tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(event_tap, true);
    NSLog(@"listening for volume keys (acts only while a monitor is the sound output)");
    [NSApp run];
    return 0;
}

// Visual check of the HUD without key permissions: monivox --hud 40
static int run_hud_preview(int volume) {
    char name[NAME_SIZE];
    NSString *display = monitor_output_name(name, sizeof(name)) ? @(name) : @"Monitor";
    start_background_app();
    dispatch_async(dispatch_get_main_queue(), ^{
        show_hud(display, volume, 100, nil);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
    });
    [NSApp run];
    return 0;
}

// -- Command line

static int run_cli(int argc, char **argv) {
    char name[NAME_SIZE];
    if (!monitor_output_name(name, sizeof(name))) {
        fprintf(stderr, "monivox: sound output is not a DisplayPort or HDMI monitor\n");
        return 1;
    }
    IOAVServiceRef service = find_display(name);
    if (service == NULL) {
        fprintf(stderr, "monivox: no DDC connection to %s (Apple Silicon only; some built-in HDMI ports block DDC)\n", name);
        return 1;
    }
    int current = 0;
    int maximum = 0;
    int status = read_volume(service, &current, &maximum);
    if (status != 1) {
        const char *reason = status == -1 ? "reports speaker volume as unsupported" : "gave no valid DDC reply; is DDC/CI on in its menu?";
        fprintf(stderr, "monivox: %s %s\n", name, reason);
        CFRelease(service);
        return status == -1 ? 3 : 2;
    }
    if (argc < 2) {
        printf("%s volume %d/%d\n", name, current, maximum);
        CFRelease(service);
        return 0;
    }
    int requested = atoi(argv[1]);
    int is_relative = argv[1][0] == '+' || argv[1][0] == '-';
    int target = clamp(is_relative ? current + requested : requested, maximum);
    int confirmed = -1;
    int ok = set_and_confirm(service, target, &confirmed);
    CFRelease(service);
    if (!ok) {
        fprintf(stderr, "monivox: wrote %d but %s reads back %d\n", target, name, confirmed);
        return 4;
    }
    printf("%s volume %d/%d (was %d)\n", name, confirmed, maximum, current);
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--keys") == 0) {
        return run_key_listener();
    }
    if (argc > 2 && strcmp(argv[1], "--hud") == 0) {
        return run_hud_preview(atoi(argv[2]));
    }
    if (argc > 1 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
        printf("usage: monivox [VOLUME | +STEP | -STEP]   read or set the sound-output monitor's speaker volume\n"
               "       monivox --keys                    volume-key listener (installed as a login agent)\n"
               "       monivox --hud VOLUME              preview the on-screen level\n");
        return 0;
    }
    return run_cli(argc, argv);
}
