// A Logitech MX Master 3S: its thumb button, and the settings it keeps itself.
// Speaks Logitech's HID++ 2.0 over Bluetooth. Needs Input Monitoring, only switching desktops needs Accessibility.
// Usage: mouse --thumb [--desktops] [--ask] | mouse --read [--ask] | mouse --set NAME VALUE | mouse --selfcheck
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#include <dlfcn.h>
#include <unistd.h>

#define NO_PERMISSION 75
#define NO_MOUSE 76

enum { VENDOR = 0x046D, PRODUCT = 0xB034, REPORT_ID = 0x11, BODY = 19, REPLY = BODY - 3 };
enum { DEVICE_ITSELF = 0xFF, THUMB = 0x00C3 };
// 0x01/0x02 = presses go to us, 0x10/0x20 = movement goes to us while held (pointer stands still)
enum { DIVERT_ON = 0x33, DIVERT_OFF = 0x22 };
// What the mouse can do, each a "feature" with its own number.
enum { FIRMWARE = 0x0003, BATTERY = 0x1004, COMPUTERS = 0x1814, BUTTONS_FEATURE = 0x1B04, WHEEL_MODE = 0x2110, WHEEL = 0x2121, THUMB_WHEEL = 0x2150, SPEED = 0x2201 };
enum { WHEEL_FREE = 1, WHEEL_CLICKS = 2, NEVER_FREE = 0xFF, WHEEL_TO_US = 0x01, WHEEL_REVERSED = 0x04 };

typedef enum { NOT_OURS, ANSWER, REFUSED, BUTTONS } Kind;
typedef enum { NOTHING, LEFT, RIGHT, UP, DOWN, CLICK } Gesture;

// Tells our answers from those for another program.
static uint8_t software_id = 0x0A;

// -- Reading what the mouse says, covered by --selfcheck

static void make_request(uint8_t *body, uint8_t feature, uint8_t function, const uint8_t *params, int count) {
    memset(body, 0, BODY);
    body[0] = DEVICE_ITSELF;
    body[1] = feature;
    body[2] = (uint8_t)(function << 4 | software_id);
    memcpy(body + 3, params, (size_t)count);
}

static Kind kind_of(const uint8_t *body, CFIndex length, uint8_t feature, uint8_t function) {
    if (length < 5) {
        return NOT_OURS;
    }
    uint8_t wanted = (uint8_t)(function << 4 | software_id);
    if (body[1] == 0xFF && body[2] == feature && body[3] == wanted) {
        return REFUSED;
    }
    if (body[1] == feature && body[2] == wanted) {
        return ANSWER;
    }
    return NOT_OURS;
}

// A button notice lists every diverted button held now, up to four, zero = none.
static Kind buttons_in(const uint8_t *body, CFIndex length, uint8_t feature, bool *thumb_down) {
    if (length < 11 || feature == 0 || body[1] != feature || body[2] != 0x00) {
        return NOT_OURS;
    }
    *thumb_down = false;
    for (int i = 0; i < 4; i++) {
        int button = body[3 + 2 * i] << 8 | body[4 + 2 * i];
        if (button == THUMB) {
            *thumb_down = true;
        }
    }
    return BUTTONS;
}

static bool movement_in(const uint8_t *body, CFIndex length, uint8_t feature, int *dx, int *dy) {
    if (length < 7 || feature == 0 || body[1] != feature || body[2] != 0x10) {
        return false;
    }
    *dx = (int16_t)(body[3] << 8 | body[4]);
    *dy = (int16_t)(body[5] << 8 | body[6]);
    return true;
}

// A stroke is movement without a pause. Each stroke gives one swipe at most, so moving back does not undo it.
// ponytail: moving back after a pause counts as a swipe; add a direction lock if that annoys.
static const double PAUSE = 0.09;
static const int SWIPE = 120;
typedef struct { int x, y; double last; bool stroke_done, any; } Hold;

static Gesture moved(Hold *hold, int dx, int dy, double now) {
    if (now - hold->last > PAUSE) {
        hold->x = 0;
        hold->y = 0;
        hold->stroke_done = false;
    }
    hold->last = now;
    hold->x += dx;
    hold->y += dy;
    int across = abs(hold->x);
    int along = abs(hold->y);
    if (hold->stroke_done || (across < SWIPE && along < SWIPE)) {
        return NOTHING;
    }
    bool sideways = across >= 2 * along;
    bool upright = along >= 2 * across;
    if (!sideways && !upright) {
        return NOTHING;
    }
    hold->stroke_done = true;
    hold->any = true;
    if (sideways) {
        return hold->x > 0 ? RIGHT : LEFT;
    }
    return hold->y > 0 ? DOWN : UP;
}

static Gesture released(const Hold *hold) {
    return hold->any ? NOTHING : CLICK;
}

// Feeds equal steps 8 ms apart, returns the last gesture seen and counts them.
static Gesture stroke(Hold *hold, double *now, int steps, int dx, int dy, int *count) {
    Gesture seen = NOTHING;
    for (int i = 0; i < steps; i++) {
        *now += 0.008;
        Gesture g = moved(hold, dx, dy, *now);
        if (g != NOTHING) {
            seen = g;
            (*count)++;
        }
    }
    return seen;
}

static int selfcheck(void) {
    int failures = 0;
#define CHECK(what) do { if (!(what)) { failures++; printf("FAILED %s\n", #what); } } while (0)
    uint8_t body[BODY];
    make_request(body, 9, 3, (uint8_t[]){0x00, 0xC3, 0x03}, 3);
    CHECK(body[0] == 0xFF && body[1] == 9 && body[2] == 0x3A);
    CHECK(body[3] == 0x00 && body[4] == 0xC3 && body[5] == 0x03 && body[6] == 0);
    CHECK(kind_of(body, BODY, 9, 3) == ANSWER);
    CHECK(kind_of(body, BODY, 9, 2) == NOT_OURS);
    CHECK(kind_of(body, 4, 9, 3) == NOT_OURS);
    uint8_t refused[BODY] = {0xFF, 0xFF, 9, 0x3A, 2};
    CHECK(kind_of(refused, BODY, 9, 3) == REFUSED);
    // another program's answer: same feature, other software ID
    uint8_t other[BODY] = {0xFF, 9, 0x31};
    CHECK(kind_of(other, BODY, 9, 3) == NOT_OURS);

    bool down = false;
    uint8_t press[BODY] = {0xFF, 9, 0x00, 0x00, 0xC3};
    CHECK(buttons_in(press, BODY, 9, &down) == BUTTONS && down);
    uint8_t release[BODY] = {0xFF, 9, 0x00};
    CHECK(buttons_in(release, BODY, 9, &down) == BUTTONS && !down);
    uint8_t second[BODY] = {0xFF, 9, 0x00, 0x00, 0xC4, 0x00, 0xC3};
    CHECK(buttons_in(second, BODY, 9, &down) == BUTTONS && down);
    uint8_t wheel_button[BODY] = {0xFF, 9, 0x00, 0x00, 0xC4};
    CHECK(buttons_in(wheel_button, BODY, 9, &down) == BUTTONS && !down);
    uint8_t movement[BODY] = {0xFF, 9, 0x10, 0x00, 0xC3};
    CHECK(buttons_in(movement, BODY, 9, &down) == NOT_OURS);
    uint8_t battery[BODY] = {0xFF, 8, 0x00, 0x00, 0xC3};
    CHECK(buttons_in(battery, BODY, 9, &down) == NOT_OURS);

    int dx = 0, dy = 0;
    uint8_t raw[BODY] = {0xFF, 9, 0x10, 0xFF, 0xF8, 0x00, 0x01};
    CHECK(movement_in(raw, BODY, 9, &dx, &dy) && dx == -8 && dy == 1);
    CHECK(!movement_in(press, BODY, 9, &dx, &dy));

    double now = 100;
    int count = 0;
    Hold h = {0};
    CHECK(stroke(&h, &now, 20, 10, 1, &count) == RIGHT && count == 1 && released(&h) == NOTHING);
    h = (Hold){0}; count = 0;
    CHECK(stroke(&h, &now, 20, -10, 1, &count) == LEFT && count == 1);
    h = (Hold){0}; count = 0;
    CHECK(stroke(&h, &now, 20, 1, -10, &count) == UP && count == 1);
    h = (Hold){0}; count = 0;
    CHECK(stroke(&h, &now, 20, 1, 10, &count) == DOWN && count == 1);
    // shaky click
    h = (Hold){0}; count = 0;
    stroke(&h, &now, 5, 6, -4, &count);
    CHECK(count == 0 && released(&h) == CLICK);
    // diagonal: unclear, so no swipe
    h = (Hold){0}; count = 0;
    stroke(&h, &now, 40, 10, 10, &count);
    CHECK(count == 0);
    // straight back without a pause: still one swipe
    h = (Hold){0}; count = 0;
    stroke(&h, &now, 20, 10, 0, &count);
    stroke(&h, &now, 60, -10, 0, &count);
    CHECK(count == 1);
    // two flicks in one hold
    h = (Hold){0}; count = 0;
    stroke(&h, &now, 20, 10, 0, &count);
    now += 0.2;
    stroke(&h, &now, 20, 10, 0, &count);
    CHECK(count == 2);
    // hand creeping while holding
    h = (Hold){0}; count = 0;
    for (int i = 0; i < 60; i++) {
        now += 0.1;
        count += moved(&h, 5, 0, now) != NOTHING;
    }
    CHECK(count == 0);
    printf("%s\n", failures ? "mouse: FAILED" : "mouse: all passed");
    return failures ? 1 : 0;
}

// -- Talking to the mouse

static IOHIDManagerRef manager;
static IOHIDDeviceRef mouse;
static IOHIDElementRef output;
static uint8_t input[64];
static uint8_t thumb_feature;
static bool thumb_was_down;
static bool desktops_wanted;
static Hold hold;
static CFStringRef const WAITING = CFSTR("waiting for the mouse");
static struct { bool open, done, refused; uint8_t feature, function, reply[REPLY]; } question;

static void act(Gesture gesture);

static bool send_once(uint8_t feature, uint8_t function, const uint8_t *params, int count) {
    uint8_t body[BODY];
    make_request(body, feature, function, params, count);
    IOHIDValueRef value = IOHIDValueCreateWithBytes(NULL, output, 0, body, BODY);
    if (value == NULL) {
        return false;
    }
    // Over Bluetooth IOHIDDeviceSetReport reports success and sends nothing.
    IOReturn result = IOHIDDeviceSetValue(mouse, output, value);
    CFRelease(value);
    return result == kIOReturnSuccess;
}

// Waits for the answer, at most three times 0.7 s, because one can get lost.
static bool ask(uint8_t feature, uint8_t function, const uint8_t *params, int count, uint8_t reply[REPLY]) {
    for (int attempt = 0; attempt < 3 && mouse != NULL; attempt++) {
        memset(&question, 0, sizeof(question));
        question.feature = feature;
        question.function = function;
        question.open = true;
        if (!send_once(feature, function, params, count)) {
            continue;
        }
        CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 0.7;
        while (!question.done && mouse != NULL && CFAbsoluteTimeGetCurrent() < end) {
            CFRunLoopRunInMode(WAITING, 0.05, true);
        }
        question.open = false;
        if (question.done) {
            if (reply != NULL) {
                memcpy(reply, question.reply, REPLY);
            }
            return !question.refused;
        }
    }
    return false;
}

// 0 when the mouse does not have it.
static uint8_t index_of(int feature) {
    uint8_t reply[REPLY];
    uint8_t params[] = {(uint8_t)(feature >> 8), (uint8_t)feature};
    return ask(0, 0, params, 2, reply) ? reply[0] : 0;
}

static void on_body(const uint8_t *body, CFIndex length) {
    if (question.open) {
        Kind kind = kind_of(body, length, question.feature, question.function);
        if (kind == ANSWER || kind == REFUSED) {
            question.refused = kind == REFUSED;
            CFIndex size = length - 3 < REPLY ? length - 3 : REPLY;
            memcpy(question.reply, body + 3, (size_t)size);
            question.done = true;
            return;
        }
    }
    bool down = false;
    int dx = 0;
    int dy = 0;
    if (movement_in(body, length, thumb_feature, &dx, &dy) && thumb_was_down) {
        act(moved(&hold, dx, dy, NSProcessInfo.processInfo.systemUptime));
    } else if (buttons_in(body, length, thumb_feature, &down) == BUTTONS) {
        if (down && !thumb_was_down) {
            hold = (Hold){0};
        } else if (!down && thumb_was_down) {
            act(released(&hold));
        }
        thumb_was_down = down;
    }
}

static void on_report(void *context, IOReturn result, void *sender, IOHIDReportType type, uint32_t report_id, uint8_t *report, CFIndex length) {
    (void)context; (void)result; (void)sender; (void)type;
    if (report_id == REPORT_ID && length > 1) {
        on_body(report + 1, length - 1);
    }
}

static IOHIDElementRef find_output(IOHIDDeviceRef device) {
    NSArray *elements = CFBridgingRelease(IOHIDDeviceCopyMatchingElements(device, NULL, kIOHIDOptionsTypeNone));
    for (id item in elements) {
        IOHIDElementRef element = (__bridge IOHIDElementRef)item;
        bool vendor_page = IOHIDElementGetUsagePage(element) >= 0xFF00;
        bool is_output = IOHIDElementGetType(element) == kIOHIDElementTypeOutput;
        if (vendor_page && is_output && IOHIDElementGetReportCount(element) == BODY) {
            return (IOHIDElementRef)CFRetain(element);
        }
    }
    return NULL;
}

// Not while a question is open, because its answer would get lost.
static void call_when_free(void (*ready)(void)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), dispatch_get_main_queue(), ^{
        if (question.open) {
            call_when_free(ready);
        } else {
            ready();
        }
    });
}

static void on_arrival(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)result; (void)sender;
    if (mouse != NULL) {
        return;
    }
    output = find_output(device);
    if (output == NULL) {
        NSLog(@"FAILED: the mouse has no Logitech channel");
        return;
    }
    mouse = (IOHIDDeviceRef)CFRetain(device);
    IOHIDDeviceRegisterInputReportCallback(mouse, input, sizeof(input), on_report, NULL);
    void (*ready)(void) = (void (*)(void))context;
    if (ready != NULL) {
        call_when_free(ready);
    }
}

static void on_removal(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)context; (void)result; (void)sender;
    if (device != mouse) {
        return;
    }
    CFRelease(output);
    CFRelease(mouse);
    output = NULL;
    mouse = NULL;
    thumb_was_down = false;
}

// Calls ready each time the mouse appears, also after it slept.
static bool open_manager(void (*ready)(void)) {
    manager = IOHIDManagerCreate(NULL, kIOHIDOptionsTypeNone);
    NSDictionary *wanted = @{@kIOHIDVendorIDKey: @(VENDOR), @kIOHIDProductIDKey: @(PRODUCT)};
    IOHIDManagerSetDeviceMatching(manager, (__bridge CFDictionaryRef)wanted);
    IOHIDManagerRegisterDeviceMatchingCallback(manager, on_arrival, (void *)ready);
    IOHIDManagerRegisterDeviceRemovalCallback(manager, on_removal, NULL);
    // macOS ends a program that schedules it twice, so the waiting becomes one of the common modes.
    CFRunLoopAddCommonMode(CFRunLoopGetMain(), WAITING);
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    IOReturn result = IOHIDManagerOpen(manager, kIOHIDOptionsTypeNone);
    if (result != kIOReturnSuccess) {
        NSLog(@"FAILED: macOS refused access to the mouse, error 0x%08x", result);
    }
    return result == kIOReturnSuccess;
}

// -- Its settings

static int word(const uint8_t *bytes) {
    return bytes[0] << 8 | bytes[1];
}

// What the mouse does not answer stays out, so nobody takes a gap for a zero.
static NSDictionary *read_all(void) {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    uint8_t r[REPLY];
    all[@"name"] = (__bridge id)IOHIDDeviceGetProperty(mouse, CFSTR(kIOHIDProductKey));
    uint8_t f = index_of(BATTERY);
    if (f != 0 && ask(f, 1, NULL, 0, r)) {
        all[@"battery"] = @(r[0]);
        all[@"charging"] = (r[2] == 1 || r[2] == 2) ? @YES : @NO;
    }
    f = index_of(COMPUTERS);
    if (f != 0 && ask(f, 0, NULL, 0, r)) {
        all[@"computers"] = @(r[0]);
        all[@"computer"] = @(r[1] + 1);
    }
    f = index_of(FIRMWARE);
    int parts = f != 0 && ask(f, 0, NULL, 0, r) ? r[0] : 0;
    for (uint8_t part = 0; part < parts; part++) {
        // Type 0 is the program that runs, the others are its loader and the hardware.
        if (ask(f, 1, &part, 1, r) && r[0] == 0) {
            all[@"firmware"] = [NSString stringWithFormat:@"%.3s%02X.%02X_%02X%02X", (char *)r + 1, r[4], r[5], r[6], r[7]];
            break;
        }
    }
    uint8_t sensor = 0;
    f = index_of(SPEED);
    if (f != 0 && ask(f, 2, &sensor, 1, r)) {
        all[@"speed"] = @(word(r + 1));
        all[@"speedDefault"] = @(word(r + 3));
    }
    // Lowest, step with the top three bits set, highest.
    if (f != 0 && ask(f, 1, &sensor, 1, r) && (word(r + 3) & 0xE000) == 0xE000) {
        all[@"speedLowest"] = @(word(r + 1));
        all[@"speedStep"] = @(word(r + 3) & 0x1FFF);
        all[@"speedHighest"] = @(word(r + 5));
    }
    f = index_of(WHEEL_MODE);
    if (f != 0 && ask(f, 0, NULL, 0, r)) {
        all[@"wheel"] = r[0] == WHEEL_FREE ? @"free" : r[1] == NEVER_FREE ? @"clicks" : @"automatic";
    }
    f = index_of(WHEEL);
    if (f != 0 && ask(f, 1, NULL, 0, r)) {
        all[@"wheelReversed"] = (r[0] & WHEEL_REVERSED) != 0 ? @YES : @NO;
    }
    f = index_of(THUMB_WHEEL);
    if (f != 0 && ask(f, 1, NULL, 0, r)) {
        all[@"thumbWheelReversed"] = r[1] != 0 ? @YES : @NO;
    }
    return all;
}

static bool set_speed(int speed) {
    uint8_t f = index_of(SPEED);
    return f != 0 && ask(f, 3, (uint8_t[]){0, (uint8_t)(speed >> 8), (uint8_t)speed}, 3, NULL);
}

static bool set_wheel(NSString *mode) {
    uint8_t r[REPLY];
    uint8_t f = index_of(WHEEL_MODE);
    // The third byte is the speed from which it normally spins freely.
    if (f == 0 || !ask(f, 0, NULL, 0, r)) {
        return false;
    }
    uint8_t threshold = r[2];
    if ([mode isEqual:@"free"]) {
        return ask(f, 1, (uint8_t[]){WHEEL_FREE, 0}, 2, NULL);
    }
    if ([mode isEqual:@"clicks"]) {
        threshold = NEVER_FREE;
    } else if (![mode isEqual:@"automatic"]) {
        return false;
    }
    return ask(f, 1, (uint8_t[]){WHEEL_CLICKS, threshold}, 2, NULL);
}

static bool set_wheel_reversed(bool reversed) {
    uint8_t r[REPLY];
    uint8_t f = index_of(WHEEL);
    if (f == 0 || !ask(f, 1, NULL, 0, r)) {
        return false;
    }
    // With WHEEL_TO_US the wheel would stop scrolling.
    uint8_t mode = r[0] & (uint8_t)~(WHEEL_TO_US | WHEEL_REVERSED);
    if (reversed) {
        mode |= WHEEL_REVERSED;
    }
    return ask(f, 2, &mode, 1, NULL);
}

static bool set_thumb_wheel_reversed(bool reversed) {
    uint8_t f = index_of(THUMB_WHEEL);
    // The first 0 leaves the scrolling to macOS.
    return f != 0 && ask(f, 2, (uint8_t[]){0, reversed}, 2, NULL);
}

static bool set_one(NSString *name, NSString *value) {
    if ([name isEqual:@"speed"]) {
        return value.intValue >= 200 && value.intValue <= 8000 && set_speed(value.intValue);
    }
    if ([name isEqual:@"wheel"]) {
        return set_wheel(value);
    }
    if ([name isEqual:@"wheelReversed"]) {
        return set_wheel_reversed(value.boolValue);
    }
    if ([name isEqual:@"thumbWheelReversed"]) {
        return set_thumb_wheel_reversed(value.boolValue);
    }
    return false;
}

// Changes one setting if asked to, then prints them all as the mouse reports them.
static int run_settings(NSString *name, NSString *value) {
    software_id = 0x0B;
    if (!open_manager(NULL)) {
        return 1;
    }
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 1;
    while (mouse == NULL && CFAbsoluteTimeGetCurrent() < end) {
        CFRunLoopRunInMode(WAITING, 0.05, true);
    }
    if (mouse == NULL) {
        return NO_MOUSE;
    }
    bool ok = name == nil || set_one(name, value);
    NSData *json = [NSJSONSerialization dataWithJSONObject:read_all() options:NSJSONWritingSortedKeys error:nil];
    printf("%.*s\n", (int)json.length, (const char *)json.bytes);
    return ok ? 0 : 1;
}

// -- What the gestures do

static void open_mission_control(void) {
    NSURL *app = [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"];
    NSWorkspaceOpenConfiguration *how = [NSWorkspaceOpenConfiguration configuration];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:how completionHandler:^(NSRunningApplication *running, NSError *error) {
        (void)running;
        if (error != nil) {
            NSLog(@"FAILED: Mission Control: %@", error.localizedDescription);
        }
    }];
}

// A private call to the Dock, because no app stands for App Expose.
static void open_app_expose(void) {
    int (*notify)(CFStringRef, int) = dlsym(RTLD_DEFAULT, "CoreDockSendNotification");
    if (notify == NULL || notify(CFSTR("com.apple.expose.front.awake"), 0) != 0) {
        NSLog(@"FAILED: App Expose");
    }
}

static void send_key(CGKeyCode key, bool down, CGEventFlags flags) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
    CGEventSetFlags(event, flags);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

// Control-arrow, the shortcut of macOS. Control is let go as a real key, or it would stay down.
static void switch_desktop(bool right) {
    if (!desktops_wanted) {
        return;
    }
    enum { CONTROL = 59, ARROW_LEFT = 123, ARROW_RIGHT = 124 };
    CGEventFlags arrow = kCGEventFlagMaskControl | kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
    CGKeyCode key = right ? ARROW_RIGHT : ARROW_LEFT;
    send_key(CONTROL, true, kCGEventFlagMaskControl);
    send_key(key, true, arrow);
    send_key(key, false, arrow);
    send_key(CONTROL, false, 0);
}

static void act(Gesture gesture) {
    switch (gesture) {
        case CLICK:
        case UP: open_mission_control(); break;
        case DOWN: open_app_expose(); break;
        case LEFT: switch_desktop(false); break;
        case RIGHT: switch_desktop(true); break;
        case NOTHING: break;
    }
}

// -- The thumb button

static void take_thumb_button(void) {
    if (mouse == NULL) {
        return;
    }
    thumb_feature = index_of(BUTTONS_FEATURE);
    bool ok = thumb_feature != 0 && ask(thumb_feature, 3, (uint8_t[]){THUMB >> 8, THUMB & 0xFF, DIVERT_ON}, 3, NULL);
    NSLog(@"%@", ok ? @"thumb button: ready" : @"FAILED: the mouse did not share its thumb button");
}

// Without this the button would stay dead until the mouse is switched off and on.
static void give_back_and_leave(void) {
    if (mouse != NULL && thumb_feature != 0) {
        send_once(thumb_feature, 3, (uint8_t[]){THUMB >> 8, THUMB & 0xFF, DIVERT_OFF}, 3);
    }
    exit(0);
}

static void leave_on(dispatch_source_type_t type, uintptr_t handle, unsigned long mask) {
    static NSMutableArray *kept;
    dispatch_source_t source = dispatch_source_create(type, handle, mask, dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{ give_back_and_leave(); });
    dispatch_resume(source);
    kept = kept ?: [NSMutableArray array];
    [kept addObject:source];
}

static int run_thumb_button(bool desktops, bool may_ask) {
    signal(SIGTERM, SIG_IGN);
    leave_on(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0);
    // Without the app nobody could switch this off.
    leave_on(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)getppid(), DISPATCH_PROC_EXIT);
    if (getppid() == 1) {
        return 0;
    }
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    desktops_wanted = desktops;
    if (desktops && !CGPreflightPostEventAccess()) {
        NSLog(@"switching desktops waits for the Accessibility permission");
        if (may_ask) {
            CGRequestPostEventAccess();
        }
    }
    if (!open_manager(take_thumb_button)) {
        return 1;
    }
    [NSApp run];
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSArray<NSString *> *words = [NSProcessInfo.processInfo.arguments subarrayWithRange:NSMakeRange(1, (NSUInteger)argc - 1)];
        (void)argv;
        if ([words.firstObject isEqual:@"--selfcheck"]) {
            return selfcheck();
        }
        // macOS keeps its first answer for the life of a process, so this one ends and the app starts the next.
        if (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted) {
            if ([words containsObject:@"--ask"]) {
                IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
                sleep(1);
            }
            return NO_PERMISSION;
        }
        if ([words.firstObject isEqual:@"--thumb"]) {
            return run_thumb_button([words containsObject:@"--desktops"], [words containsObject:@"--ask"]);
        }
        if ([words.firstObject isEqual:@"--read"]) {
            return run_settings(nil, nil);
        }
        if ([words.firstObject isEqual:@"--set"] && words.count == 3) {
            return run_settings(words[1], words[2]);
        }
        fprintf(stderr, "usage: mouse --thumb [--desktops] [--ask] | --read [--ask] | --set NAME VALUE | --selfcheck\n");
        return 2;
    }
}
