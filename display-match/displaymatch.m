// displaymatch: matched Mac screen settings while an external screen is connected, normal ones otherwise.
// Usage: displaymatch watch | status | matched | normal | brightness 0.50 (matched-mode Mac brightness)
//        displaymatch tune (buttons on every screen) | press "<screen name>" Warmer (needs tune open)
#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <objc/message.h>

// ponytail: private Apple APIs, a macOS update can break them; failures are logged.
static int (*get_brightness)(CGDirectDisplayID, float *);
static int (*set_brightness)(CGDirectDisplayID, float);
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
    set_brightness = dlsym(h, "DisplayServicesSetBrightness");
    get_auto = dlsym(h, "DisplayServicesAmbientLightCompensationEnabled");
    set_auto = dlsym(h, "DisplayServicesEnableAmbientLightCompensation");
    true_tone = [[NSClassFromString(@"CBTrueToneClient") alloc] init];
    return get_brightness && set_brightness && get_auto && set_auto && true_tone;
}

static BOOL get_true_tone(void) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(true_tone, NSSelectorFromString(@"enabled"));
}

static void set_true_tone(BOOL on) {
    ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(true_tone, NSSelectorFromString(@"setEnabled:"), on);
}

static NSString *state_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/displaymatch/state.plist"];
}

static NSMutableDictionary *load_state(void) {
    NSMutableDictionary *state = [NSMutableDictionary dictionaryWithContentsOfFile:state_path()];
    return state ?: [@{@"mode": @"normal"} mutableCopy];
}

static BOOL save_state(NSDictionary *state) {
    NSString *folder = state_path().stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return [state writeToFile:state_path() atomically:YES];
}

static void find_screens(CGDirectDisplayID *builtin, BOOL *external) {
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    *builtin = 0;
    *external = NO;
    CGGetOnlineDisplayList(16, ids, &count);
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayIsBuiltin(ids[i])) {
            *builtin = ids[i];
        } else {
            *external = YES;
        }
    }
}

static NSDictionary *read_settings(CGDirectDisplayID screen) {
    float brightness = 0;
    bool automatic = false;
    if (get_brightness(screen, &brightness) != 0 || get_auto(screen, &automatic) != 0) {
        return nil;
    }
    return @{@"brightness": @(brightness), @"auto": @(automatic), @"trueTone": @(get_true_tone())};
}

static BOOL write_settings(CGDirectDisplayID screen, NSDictionary *settings) {
    int auto_error = set_auto(screen, [settings[@"auto"] boolValue]);
    set_true_tone([settings[@"trueTone"] boolValue]);
    int brightness_error = 0;
    if (settings[@"brightness"] != nil) {
        brightness_error = set_brightness(screen, [settings[@"brightness"] floatValue]);
    }
    return auto_error == 0 && brightness_error == 0;
}

static BOOL apply(NSString *mode) {
    CGDirectDisplayID builtin;
    BOOL external;
    find_screens(&builtin, &external);
    if (builtin == 0) {
        NSLog(@"%@: Mac screen is off (lid closed), nothing to set", mode);
        return YES;
    }
    NSMutableDictionary *state = load_state();
    if ([mode isEqualToString:@"matched"]) {
        // Save only when leaving normal, else a restart would store the matched values as normal.
        if ([state[@"mode"] isEqualToString:@"normal"]) {
            NSDictionary *current = read_settings(builtin);
            if (current == nil) {
                NSLog(@"FAILED: cannot read current settings, changing nothing");
                return NO;
            }
            state[@"normal"] = current;
        }
    } else if ([state[@"mode"] isEqualToString:@"normal"]) {
        return YES;
    }
    NSMutableDictionary *target = [@{@"auto": @NO, @"trueTone": @NO} mutableCopy];
    if ([mode isEqualToString:@"matched"]) {
        target[@"brightness"] = state[@"matchedBrightness"];
    } else {
        target = state[@"normal"];
    }
    state[@"mode"] = mode;
    if (!save_state(state)) {
        NSLog(@"FAILED: cannot save state, changing nothing");
        return NO;
    }
    BOOL ok = write_settings(builtin, target);
    NSLog(@"%@: %@", mode, ok ? @"applied" : @"FAILED to apply");
    return ok;
}

// -- Per-screen picture: warmth and dimming through the gamma table; lives only while the watcher runs.

static NSString *const REQUEST = @"io.github.rupesh-biswas.displaymatch.request";

static CGDirectDisplayID screen_id(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

static NSDictionary *picture_for(NSDictionary *state, NSString *name) {
    return state[@"picture"][name] ?: @{@"level": @1.0, @"warmth": @0};
}

static void apply_picture(void) {
    CGDisplayRestoreColorSyncSettings();
    NSDictionary *state = load_state();
    if (![state[@"mode"] isEqualToString:@"matched"]) {
        return;
    }
    for (NSScreen *screen in NSScreen.screens) {
        NSDictionary *picture = picture_for(state, screen.localizedName);
        float level = [picture[@"level"] floatValue];
        int warmth = [picture[@"warmth"] intValue];
        if (level == 1.0f && warmth == 0) {
            continue;
        }
        float red = level, green = level, blue = level;
        if (warmth > 0) {
            green *= 1 - 0.010f * warmth;
            blue *= 1 - 0.025f * warmth;
        } else {
            red *= 1 + 0.020f * warmth;
            green *= 1 + 0.006f * warmth;
        }
        CGGammaValue r[1024], g[1024], b[1024];
        uint32_t count = 0;
        CGError error = CGGetDisplayTransferByTable(screen_id(screen), 1024, r, g, b, &count);
        for (uint32_t i = 0; i < count; i++) {
            r[i] *= red;
            g[i] *= green;
            b[i] *= blue;
        }
        if (error == kCGErrorSuccess) {
            error = CGSetDisplayTransferByTable(screen_id(screen), count, r, g, b);
        }
        NSLog(@"picture %@ level=%.2f warmth=%d %@", screen.localizedName, level, warmth, error == kCGErrorSuccess ? @"applied" : @"FAILED");
    }
}

// Runs the ddc helper; returns the monitor's brightness, or -1 when it does not answer.
static int monitor_brightness(NSString *name, int target) {
    NSTask *task = [[NSTask alloc] init];
    NSString *folder = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    task.executableURL = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"ddc"]];
    task.arguments = target < 0 ? @[name, @"10"] : @[name, @"10", @(target).stringValue];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    if (![task launchAndReturnError:nil]) {
        return -1;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
        return -1;
    }
    if (target >= 0) {
        return target;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSRange at = [text rangeOfString:@"current="];
    return at.location == NSNotFound ? -1 : [text substringFromIndex:NSMaxRange(at)].intValue;
}

// Changes one screen by one step and returns a line describing it.
static NSString *adjust(NSScreen *screen, NSString *action) {
    NSString *name = screen.localizedName;
    NSMutableDictionary *state = load_state();
    if (![state[@"mode"] isEqualToString:@"matched"]) {
        return @"only works with an external screen connected";
    }
    NSMutableDictionary *picture = [picture_for(state, name) mutableCopy];
    int direction = [action isEqualToString:@"Brighter"] ? 1 : [action isEqualToString:@"Dimmer"] ? -1 : 0;
    int warmer = [action isEqualToString:@"Warmer"] ? 1 : [action isEqualToString:@"Cooler"] ? -1 : 0;
    int warmth = MAX(-15, MIN(15, [picture[@"warmth"] intValue] + warmer));
    picture[@"warmth"] = @(warmth);
    NSString *light = nil;
    if (CGDisplayIsBuiltin(screen_id(screen))) {
        float now = 0;
        if (get_brightness(screen_id(screen), &now) != 0) {
            return @"FAILED to read Mac brightness";
        }
        float wanted = MAX(0.05f, MIN(1.0f, now + 0.03f * direction));
        if (direction != 0 && set_brightness(screen_id(screen), wanted) != 0) {
            return @"FAILED to set Mac brightness";
        }
        state[@"matchedBrightness"] = @(wanted);
        light = [NSString stringWithFormat:@"brightness %.0f%%", wanted * 100];
    } else {
        int now = monitor_brightness(name, -1);
        if (now >= 0) {
            int wanted = MAX(0, MIN(100, now + 3 * direction));
            if (direction != 0 && monitor_brightness(name, wanted) < 0) {
                return @"FAILED to set monitor brightness";
            }
            light = [NSString stringWithFormat:@"brightness %d", wanted];
        } else {
            float wanted = MAX(0.4f, MIN(1.0f, [picture[@"level"] floatValue] + 0.03f * direction));
            picture[@"level"] = @(wanted);
            light = [NSString stringWithFormat:@"software level %.0f%%%@", wanted * 100, wanted >= 1 ? @" (maximum)" : @""];
        }
    }
    NSMutableDictionary *all = [state[@"picture"] mutableCopy] ?: [NSMutableDictionary dictionary];
    all[name] = picture;
    state[@"picture"] = all;
    if (!save_state(state)) {
        return @"FAILED to save";
    }
    apply_picture();
    return [NSString stringWithFormat:@"%@, warmth %+d", light, warmth];
}

@interface TuneButton : NSButton
@end
@implementation TuneButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
@end

@interface TuneCard : NSView
@property NSScreen *screen;
@property NSTextField *status;
@end

static NSMutableArray<NSPanel *> *cards;

static void close_cards(void) {
    for (NSPanel *panel in cards) {
        [panel orderOut:nil];
    }
    [cards removeAllObjects];
}

@implementation TuneCard
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [[NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:1] set];
    NSRectFill(self.bounds);
    CGFloat grays[] = {0.0, 0.1, 0.25, 0.5, 0.75, 0.9};
    CGFloat width = self.bounds.size.width / 6;
    for (int i = 0; i < 6; i++) {
        [[NSColor colorWithSRGBRed:grays[i] green:grays[i] blue:grays[i] alpha:1] set];
        NSRectFill(NSMakeRect(i * width, 0, width + 1, 70));
    }
}
- (void)press:(NSButton *)button {
    if ([button.title isEqualToString:@"Done"]) {
        close_cards();
        return;
    }
    self.status.stringValue = [NSString stringWithFormat:@"%@: %@", self.screen.localizedName, adjust(self.screen, button.title)];
}
@end

static void show_cards(void) {
    close_cards();
    cards = cards ?: [NSMutableArray array];
    for (NSScreen *screen in NSScreen.screens) {
        NSRect area = screen.visibleFrame;
        NSRect frame = NSMakeRect(NSMidX(area) - 270, NSMidY(area) - 190, 540, 380);
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
        panel.releasedWhenClosed = NO;
        panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        TuneCard *card = [[TuneCard alloc] initWithFrame:NSMakeRect(0, 0, 540, 380)];
        card.screen = screen;
        card.status = [NSTextField labelWithString:[NSString stringWithFormat:@"%@: %@", screen.localizedName, adjust(screen, @"Show")]];
        card.status.frame = NSMakeRect(16, 344, 508, 22);
        card.status.textColor = NSColor.blackColor;
        [card addSubview:card.status];
        NSArray *titles = @[@"Dimmer", @"Brighter", @"Warmer", @"Cooler", @"Done"];
        for (NSUInteger i = 0; i < titles.count; i++) {
            TuneButton *button = [TuneButton buttonWithTitle:titles[i] target:card action:@selector(press:)];
            button.frame = NSMakeRect(12 + 104 * (CGFloat)i, 84, 100, 32);
            [card addSubview:button];
        }
        panel.contentView = card;
        panel.level = NSFloatingWindowLevel;
        panel.hidesOnDeactivate = NO;
        [panel orderFrontRegardless];
        [cards addObject:panel];
        NSLog(@"card shown on %@", card.status.stringValue);
    }
}

// request: "tune" or "<screen name>|<Dimmer|Brighter|Warmer|Cooler>"
static void handle_request(NSString *request) {
    if ([request isEqualToString:@"tune"]) {
        show_cards();
        return;
    }
    NSArray<NSString *> *parts = [request componentsSeparatedByString:@"|"];
    for (NSPanel *panel in cards) {
        TuneCard *card = (TuneCard *)panel.contentView;
        if (parts.count == 2 && [card.screen.localizedName isEqualToString:parts[0]]) {
            for (NSView *view in card.subviews) {
                if ([view isKindOfClass:TuneButton.class] && [((TuneButton *)view).title isEqualToString:parts[1]]) {
                    [(TuneButton *)view performClick:nil];
                    NSLog(@"pressed %@ -> %@", parts[1], card.status.stringValue);
                    return;
                }
            }
        }
    }
    NSLog(@"request not matched: %@", request);
}

static void check_screens(void) {
    static int last = -1;
    CGDirectDisplayID builtin;
    BOOL external;
    find_screens(&builtin, &external);
    int now = (external ? 2 : 0) + (builtin ? 1 : 0);
    // Act only when screens change, so manual brightness changes stay.
    if (now == last) {
        return;
    }
    if (apply(external ? @"matched" : @"normal")) {
        last = now;
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *command = argc > 1 ? @(argv[1]) : @"status";
        if (!load_apis()) {
            NSLog(@"FAILED: macOS display APIs not available");
            return 1;
        }
        if ([command isEqualToString:@"matched"] || [command isEqualToString:@"normal"]) {
            return apply(command) ? 0 : 1;
        }
        if ([command isEqualToString:@"brightness"] && argc > 2) {
            float value = strtof(argv[2], NULL);
            if (value < 0.05f || value > 1.0f) {
                NSLog(@"brightness must be 0.05 to 1.0");
                return 2;
            }
            NSMutableDictionary *state = load_state();
            state[@"matchedBrightness"] = @(value);
            save_state(state);
            return [state[@"mode"] isEqualToString:@"matched"] && !apply(@"matched");
        }
        if ([command isEqualToString:@"tune"] || ([command isEqualToString:@"press"] && argc > 3)) {
            NSString *request = argc > 3 ? [NSString stringWithFormat:@"%s|%s", argv[2], argv[3]] : @"tune";
            [NSDistributedNotificationCenter.defaultCenter postNotificationName:REQUEST object:request userInfo:nil deliverImmediately:YES];
            return 0;
        }
        if ([command isEqualToString:@"watch"]) {
            [NSApplication sharedApplication];
            NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
            __block NSTimer *pending = nil;
            // Screens blink off and on during wake, so wait 3 s for them to settle.
            [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                (void)note;
                [pending invalidate];
                pending = [NSTimer scheduledTimerWithTimeInterval:3 repeats:NO block:^(NSTimer *t) {
                    (void)t;
                    close_cards();
                    check_screens();
                    apply_picture();
                }];
            }];
            [NSDistributedNotificationCenter.defaultCenter addObserverForName:REQUEST object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                handle_request(note.object);
            }];
            // macOS drops custom gamma on wake.
            [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                (void)note;
                [NSTimer scheduledTimerWithTimeInterval:5 repeats:NO block:^(NSTimer *t) { (void)t; apply_picture(); }];
            }];
            check_screens();
            apply_picture();
            [NSApp run];
            return 0;
        }
        CGDirectDisplayID builtin;
        BOOL external;
        find_screens(&builtin, &external);
        printf("external=%d saved=%s\nnow=%s\n", external, load_state().description.UTF8String, builtin ? read_settings(builtin).description.UTF8String : "Mac screen off");
    }
    return 0;
}
