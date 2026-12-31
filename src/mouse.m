// A Logitech MX Master 3S: what its buttons do, and the settings it keeps itself.
// Speaks Logitech's HID++ 2.0 over Bluetooth. Needs Input Monitoring. Only actions that press keys need Accessibility.
// Usage: mouse --listen [--ask] BUTTON=ACTION... | mouse --read [--ask] | mouse --set NAME VALUE | mouse --selfcheck
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#include <IOKit/hidsystem/ev_keymap.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <unistd.h>

#define NO_PERMISSION 75
#define NO_MOUSE 76

enum { VENDOR = 0x046D, PRODUCT = 0xB034, REPORT_ID = 0x11, BODY = 19, REPLY = BODY - 3 };
enum { DEVICE_ITSELF = 0xFF, THUMB = 0x00C3 };
enum { PRESSED_AT_ONCE = 4 };
// 0x01/0x02 = presses go to us, 0x10/0x20 = movement goes to us while held (pointer stands still)
enum { PRESSES_TO_US = 0x03, ALL_TO_US = 0x33, GIVE_BACK = 0x22 };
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

// A button notice lists every shared button held now, up to four, zero = none.
static Kind buttons_in(const uint8_t *body, CFIndex length, uint8_t feature, int held[PRESSED_AT_ONCE]) {
    if (length < 11 || feature == 0 || body[1] != feature || body[2] != 0x00) {
        return NOT_OURS;
    }
    for (int i = 0; i < PRESSED_AT_ONCE; i++) {
        held[i] = body[3 + 2 * i] << 8 | body[4 + 2 * i];
    }
    return BUTTONS;
}

static bool is_in(int button, const int held[PRESSED_AT_ONCE]) {
    for (int i = 0; i < PRESSED_AT_ONCE; i++) {
        if (held[i] == button) {
            return true;
        }
    }
    return false;
}

static bool movement_in(const uint8_t *body, CFIndex length, uint8_t feature, int *dx, int *dy) {
    if (length < 7 || feature == 0 || body[1] != feature || body[2] != 0x10) {
        return false;
    }
    *dx = (int16_t)(body[3] << 8 | body[4]);
    *dy = (int16_t)(body[5] << 8 | body[6]);
    return true;
}

// A stroke is movement without a pause, and gives one gesture at most.
// While the button stays down, further strokes count only if they go left or right like the first.
static const double PAUSE = 0.09;
// About 3 mm at any pointer speed.
static int swipe_distance = 120;
typedef struct { int x, y; double last; bool started, stroke_done; Gesture first; } Hold;

static Gesture moved(Hold *hold, int dx, int dy, double now) {
    // The first report of a hold also carries how the pointer moved before it.
    if (!hold->started) {
        hold->started = true;
        hold->last = now;
        return NOTHING;
    }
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
    if (hold->stroke_done || (across < swipe_distance && along < swipe_distance)) {
        return NOTHING;
    }
    hold->stroke_done = true;
    Gesture gesture;
    if (across > along) {
        gesture = hold->x > 0 ? RIGHT : LEFT;
    } else {
        gesture = hold->y > 0 ? DOWN : UP;
    }
    if (hold->first == NOTHING) {
        hold->first = gesture;
        return gesture;
    }
    bool sideways = gesture == LEFT || gesture == RIGHT;
    return sideways && gesture == hold->first ? gesture : NOTHING;
}

static Gesture released(const Hold *hold) {
    return hold->first == NOTHING ? CLICK : NOTHING;
}

// -- Changing desktop, following the hand like a trackpad does

// The hand moves this far for a whole desktop: one inch at any pointer speed.
static int desktop_distance = 1000;
// travel and speed are in desktops, and desktops per second. One hold moves one desktop at most.
typedef struct { bool on; int direction; double travel, speed, last; } Slide;

static void slide_moved(Slide *slide, int dx, double now) {
    double step = (double)dx * slide->direction / desktop_distance;
    double seconds = fmax(now - slide->last, 0.004);
    slide->speed = 0.6 * step / seconds + 0.4 * slide->speed;
    slide->travel = fmin(fmax(slide->travel + step, -1), 1);
    slide->last = now;
}

// The speed to end with: its sign tells the Dock to go on or to go back. A quick flick goes on.
static double slide_released(const Slide *slide, double now) {
    double side = slide->travel < 0 ? -1 : 1;
    double onward = now - slide->last > PAUSE ? 0 : slide->speed * side;
    bool go_on = onward > 0.5 || (onward > -0.5 && fabs(slide->travel) > 0.4);
    return side * (go_on ? fmax(onward, 2) : fmin(onward, -2));
}

typedef enum { BEGAN = 1, CHANGED = 2, ENDED = 4, TAKEN_BACK = 8 } Phase;

// What a trackpad swipe carries on macOS 27. Layout from WhichSpace (MIT, github.com/gechr/WhichSpace).
typedef struct { uint32_t size, type, options; uint8_t depth, unused[3]; } Part;
typedef struct __attribute__((packed)) {
    uint64_t time, sender;
    uint32_t options, extra, parts;
    Part swipe;
    int32_t x, y, z;
    uint32_t mask;
    uint16_t motion, flavor;
    int32_t progress;
    Part velocity;
    int32_t speed_x, speed_y, speed_z;
} Swipe;
enum { SWIPE_PART = 23, VELOCITY_PART = 9, SIDEWAYS = 1, FOR_DOCK = 3, SWIPE_FIELD = 4205, DOCK_EVENT = 30 };

static int32_t fixed(double value) {
    return (int32_t)(fmin(fmax(value, -32000), 32000) * 65536);
}

static CGEventRef create_swipe(Phase phase, double travel, double speed) {
    CGEventRef plain = CGEventCreate(NULL);
    CGEventSetIntegerValueField(plain, 55, DOCK_EVENT);
    CGEventSetIntegerValueField(plain, 110, SWIPE_PART);
    CGEventSetIntegerValueField(plain, 123, SIDEWAYS);
    CGEventSetDoubleValueField(plain, 124, travel);
    CGEventSetDoubleValueField(plain, 125, 0.1);
    CGEventSetDoubleValueField(plain, 129, speed);
    CGEventSetIntegerValueField(plain, 132, phase);
    CGEventSetIntegerValueField(plain, 134, phase);
    CGEventSetDoubleValueField(plain, 138, FOR_DOCK);
    uint64_t now = mach_absolute_time();
    CGEventSetDoubleValueField(plain, 169, (double)now);
    NSMutableData *data = [CFBridgingRelease(CGEventCreateData(NULL, plain)) mutableCopy];
    CFRelease(plain);
    Swipe swipe = {
        .time = now, .parts = 2,
        .swipe = {.size = 40, .type = SWIPE_PART, .options = (uint32_t)phase << 24},
        .x = fixed(0.1), .motion = SIDEWAYS, .flavor = FOR_DOCK, .progress = fixed(-travel),
        .velocity = {.size = 28, .type = VELOCITY_PART, .depth = 1},
        .speed_x = fixed(-speed),
    };
    uint16_t head[] = {htons(sizeof(swipe)), htons(SWIPE_FIELD)};
    [data appendBytes:head length:sizeof(head)];
    [data appendBytes:&swipe length:sizeof(swipe)];
    return CGEventCreateFromData(NULL, (__bridge CFDataRef)data);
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

// -- What a button can do

typedef enum { TELL_DOCK, OPEN_APPS, TURN_WHEEL, PRESS_KEY, PRESS_MEDIA_KEY } How;
typedef struct { const char *name; How how; const char *dock; int key; CGEventFlags with; } Action;

enum { COMMAND = kCGEventFlagMaskCommand, CONTROL = kCGEventFlagMaskControl, SHIFT = kCGEventFlagMaskShift };
enum { ARROW = kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad };

// The names are stored in people's settings, so they never change. Key numbers are places on a US keyboard.
static const Action actions[] = {
    {"nothing", TELL_DOCK, NULL, 0, 0},
    {"missionControl", TELL_DOCK, "com.apple.expose.awake", 0, 0},
    {"appExpose", TELL_DOCK, "com.apple.expose.front.awake", 0, 0},
    {"showDesktop", TELL_DOCK, "com.apple.showdesktop.awake", 0, 0},
    {"apps", OPEN_APPS, NULL, 0, 0},
    {"wheel", TURN_WHEEL, NULL, 0, 0},
    {"desktopLeft", PRESS_KEY, NULL, 123, CONTROL | ARROW},
    {"desktopRight", PRESS_KEY, NULL, 124, CONTROL | ARROW},
    {"nextApp", PRESS_KEY, NULL, 48, COMMAND},
    {"pageBack", PRESS_KEY, NULL, 33, COMMAND},
    {"pageForward", PRESS_KEY, NULL, 30, COMMAND},
    {"tabLeft", PRESS_KEY, NULL, 48, CONTROL | SHIFT},
    {"tabRight", PRESS_KEY, NULL, 48, CONTROL},
    {"copy", PRESS_KEY, NULL, 8, COMMAND},
    {"paste", PRESS_KEY, NULL, 9, COMMAND},
    {"cut", PRESS_KEY, NULL, 7, COMMAND},
    {"undo", PRESS_KEY, NULL, 6, COMMAND},
    {"redo", PRESS_KEY, NULL, 6, COMMAND | SHIFT},
    {"zoomIn", PRESS_KEY, NULL, 24, COMMAND},
    {"zoomOut", PRESS_KEY, NULL, 27, COMMAND},
    {"screenshot", PRESS_KEY, NULL, 21, COMMAND | CONTROL | SHIFT},
    {"playPause", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_PLAY, 0},
    {"nextTrack", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_NEXT, 0},
    {"previousTrack", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_PREVIOUS, 0},
    {"volumeUp", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_SOUND_UP, 0},
    {"volumeDown", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_SOUND_DOWN, 0},
    {"mute", PRESS_MEDIA_KEY, NULL, NX_KEYTYPE_MUTE, 0},
};

// A button without an action keeps doing what it does without this app.
typedef struct { const char *name; int number; Gesture gesture; const Action *action; bool down; } Button;
static Button buttons[] = {
    {"thumbClick", THUMB, CLICK, NULL, false},
    {"thumbUp", THUMB, UP, NULL, false},
    {"thumbDown", THUMB, DOWN, NULL, false},
    {"thumbLeft", THUMB, LEFT, NULL, false},
    {"thumbRight", THUMB, RIGHT, NULL, false},
    {"back", 0x0053, NOTHING, NULL, false},
    {"forward", 0x0056, NOTHING, NULL, false},
    {"middle", 0x0052, NOTHING, NULL, false},
    {"wheelButton", 0x00C4, NOTHING, NULL, false},
};
enum { BUTTON_COUNT = sizeof(buttons) / sizeof(buttons[0]) };

static const Action *action_named(const char *name) {
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        if (strcmp(actions[i].name, name) == 0) {
            return &actions[i];
        }
    }
    return NULL;
}

static Button *button_named(const char *name) {
    for (int i = 0; i < BUTTON_COUNT; i++) {
        if (strcmp(buttons[i].name, name) == 0) {
            return &buttons[i];
        }
    }
    return NULL;
}

// Takes "back=copy".
static bool choose(const char *choice) {
    char name[32];
    const char *equals = strchr(choice, '=');
    if (equals == NULL || (size_t)(equals - choice) >= sizeof(name)) {
        return false;
    }
    strlcpy(name, choice, (size_t)(equals - choice) + 1);
    Button *button = button_named(name);
    const Action *action = action_named(equals + 1);
    if (button == NULL || action == NULL) {
        return false;
    }
    button->action = action;
    return true;
}

// Hands the event to macOS and reads its sideways swipe back. NAN when macOS finds none in it.
static double swipe_seen_by_macos(Phase phase, double travel) {
    CFTypeRef (*inner)(CGEventRef) = (CFTypeRef (*)(CGEventRef))dlsym(RTLD_DEFAULT, "CGEventCopyIOHIDEvent");
    uint32_t (*type)(CFTypeRef) = (uint32_t (*)(CFTypeRef))dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
    double (*value)(CFTypeRef, uint32_t) = (double (*)(CFTypeRef, uint32_t))dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    CGEventRef event = create_swipe(phase, travel, 0);
    CFTypeRef found = event != NULL && inner != NULL ? inner(event) : NULL;
    double progress = found != NULL && type(found) == SWIPE_PART ? value(found, SWIPE_PART << 16 | 2) : NAN;
    if (found != NULL) {
        CFRelease(found);
    }
    if (event != NULL) {
        CFRelease(event);
    }
    return progress;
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

    int held[PRESSED_AT_ONCE];
    uint8_t press[BODY] = {0xFF, 9, 0x00, 0x00, 0xC3};
    CHECK(buttons_in(press, BODY, 9, held) == BUTTONS && is_in(THUMB, held) && !is_in(0xC4, held));
    uint8_t release[BODY] = {0xFF, 9, 0x00};
    CHECK(buttons_in(release, BODY, 9, held) == BUTTONS && !is_in(THUMB, held));
    uint8_t second[BODY] = {0xFF, 9, 0x00, 0x00, 0x53, 0x00, 0xC3};
    CHECK(buttons_in(second, BODY, 9, held) == BUTTONS && is_in(THUMB, held) && is_in(0x53, held));
    uint8_t movement[BODY] = {0xFF, 9, 0x10, 0x00, 0xC3};
    CHECK(buttons_in(movement, BODY, 9, held) == NOT_OURS);
    uint8_t battery[BODY] = {0xFF, 8, 0x00, 0x00, 0xC3};
    CHECK(buttons_in(battery, BODY, 9, held) == NOT_OURS);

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
    // a hold starts with old movement: -3463 before a swipe to the right, 81 and 178 before a click
    h = (Hold){0}; count = 0;
    CHECK(moved(&h, -3463, 554, now += 0.008) == NOTHING);
    CHECK(stroke(&h, &now, 20, 18, 1, &count) == RIGHT && count == 1);
    h = (Hold){0}; count = 0;
    CHECK(moved(&h, 81, 178, now += 0.008) == NOTHING && moved(&h, 1, -9, now += 0.008) == NOTHING);
    CHECK(released(&h) == CLICK);
    // a slow drag past the middle goes on, a short one goes back
    Slide v = {.on = true, .direction = 1, .last = now};
    for (int i = 0; i < 50; i++) {
        slide_moved(&v, 10, now += 0.008);
    }
    CHECK(fabs(v.travel - 0.5) < 0.001 && slide_released(&v, now + 1) > 0);
    v.travel = 0.2;
    CHECK(slide_released(&v, now + 1) < 0);
    // a quick flick goes on although it is short, and pulling back goes back
    v = (Slide){.on = true, .direction = 1, .last = now};
    slide_moved(&v, 60, now += 0.008);
    slide_moved(&v, 60, now += 0.008);
    CHECK(v.travel < 0.2 && slide_released(&v, now) > 0);
    v.travel = 0.8;
    slide_moved(&v, -60, now += 0.008);
    slide_moved(&v, -60, now += 0.008);
    CHECK(v.travel > 0.6 && slide_released(&v, now) < 0);
    // the other way round, and never more than one desktop
    v = (Slide){.on = true, .direction = 1, .last = now};
    slide_moved(&v, -5568, now += 0.008);
    CHECK(v.travel == -1 && slide_released(&v, now) < 0);
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27) {
        CHECK(fabs(swipe_seen_by_macos(CHANGED, 0.25) + 0.25) < 0.001);
        CHECK(fabs(swipe_seen_by_macos(BEGAN, -0.5) - 0.5) < 0.001);
    }
    // slanted, as real hands do it: the longer way counts, and it is no click
    h = (Hold){0}; count = 0;
    CHECK(stroke(&h, &now, 40, 14, 10, &count) == RIGHT && count == 1 && released(&h) == NOTHING);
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
    // the hand goes back after a pause
    now += 0.2;
    stroke(&h, &now, 20, -10, 0, &count);
    CHECK(count == 2);
    // up twice in one hold would open and shut Mission Control
    h = (Hold){0}; count = 0;
    stroke(&h, &now, 20, 0, -10, &count);
    now += 0.2;
    stroke(&h, &now, 20, 0, -10, &count);
    CHECK(count == 1);
    // hand creeping while holding
    h = (Hold){0}; count = 0;
    for (int i = 0; i < 60; i++) {
        now += 0.1;
        count += moved(&h, 5, 0, now) != NOTHING;
    }
    CHECK(count == 0);
    for (size_t i = 0; i < sizeof(actions) / sizeof(actions[0]); i++) {
        CHECK(action_named(actions[i].name) == &actions[i]);
    }
    CHECK(action_named("nonsense") == NULL && button_named("nonsense") == NULL);
    CHECK(choose("back=copy") && button_named("back")->action == action_named("copy"));
    CHECK(!choose("back=nonsense") && !choose("nonsense=copy") && !choose("back"));
    printf("%s\n", failures ? "mouse: FAILED" : "mouse: all passed");
    return failures ? 1 : 0;
}

// -- Talking to the mouse

static IOHIDManagerRef manager;
static IOHIDDeviceRef mouse;
static IOHIDElementRef output;
static uint8_t input[64];
static uint8_t button_feature;
static Hold hold;
static CFStringRef const WAITING = CFSTR("waiting for the mouse");
static struct { bool open, done, refused; uint8_t feature, function, reply[REPLY]; } question;

static void act(const Action *action);
static void act_on_thumb(Gesture gesture);
static void on_thumb_movement(int dx, int dy);
static void end_slide(void);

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
    int held[PRESSED_AT_ONCE];
    int dx = 0;
    int dy = 0;
    if (movement_in(body, length, button_feature, &dx, &dy)) {
        on_thumb_movement(dx, dy);
    } else if (buttons_in(body, length, button_feature, held) == BUTTONS) {
        static bool thumb_was_down;
        bool thumb_down = is_in(THUMB, held);
        if (thumb_down && !thumb_was_down) {
            hold = (Hold){0};
        } else if (!thumb_down && thumb_was_down) {
            end_slide();
            act_on_thumb(released(&hold));
        }
        thumb_was_down = thumb_down;
        for (int i = 0; i < BUTTON_COUNT; i++) {
            Button *button = &buttons[i];
            if (button->number == THUMB) {
                continue;
            }
            bool down = is_in(button->number, held);
            if (down && !button->down) {
                act(button->action);
            }
            button->down = down;
        }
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
    end_slide();
    CFRelease(output);
    CFRelease(mouse);
    output = NULL;
    mouse = NULL;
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

// -- Doing it

// A private call. Opening Mission Control.app instead reports success and sometimes shows nothing.
static void tell_dock(const char *what) {
    int (*notify)(CFStringRef, int) = dlsym(RTLD_DEFAULT, "CoreDockSendNotification");
    if (notify == NULL || notify((__bridge CFStringRef)@(what), 0) != 0) {
        NSLog(@"FAILED: the Dock did not take %s", what);
    }
}

static void send_key(int key, bool down, CGEventFlags flags) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)key, down);
    CGEventSetFlags(event, flags);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

// Command, Control and Shift go down and up as real keys, or macOS would think they stay down.
static void press_key(int key, CGEventFlags with) {
    static const struct { int key; CGEventFlags flag; } helpers[] = {{55, COMMAND}, {59, CONTROL}, {56, SHIFT}};
    CGEventFlags flags = 0;
    for (int i = 0; i < 3; i++) {
        if (with & helpers[i].flag) {
            flags |= helpers[i].flag;
            send_key(helpers[i].key, true, flags);
        }
    }
    send_key(key, true, with);
    send_key(key, false, with);
    for (int i = 2; i >= 0; i--) {
        if (with & helpers[i].flag) {
            flags &= ~helpers[i].flag;
            send_key(helpers[i].key, false, flags);
        }
    }
}

static void press_media_key(int key) {
    for (int state = 0x0A; state <= 0x0B; state++) {
        NSEvent *event = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint modifierFlags:(NSEventModifierFlags)(state << 8)
            timestamp:0 windowNumber:0 context:nil subtype:8 data1:(key << 16) | (state << 8) data2:-1];
        CGEventPost(kCGHIDEventTap, event.CGEvent);
    }
}

// Later, because a question to the mouse cannot start while one of its reports is handled.
static void turn_wheel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        uint8_t r[REPLY];
        uint8_t f = index_of(WHEEL_MODE);
        if (f != 0 && ask(f, 0, NULL, 0, r)) {
            set_wheel(r[0] == WHEEL_FREE ? @"automatic" : @"free");
        }
    });
}

static Slide slide;

static void send_swipe(Phase phase, double speed) {
    // The Dock turns these around when Natural scrolling is off.
    NSNumber *natural = [NSUserDefaults.standardUserDefaults objectForKey:@"com.apple.swipescrolldirection"];
    int way = natural == nil || natural.boolValue ? 1 : -1;
    CGEventRef event = create_swipe(phase, slide.travel * way, speed * way);
    if (event == NULL) {
        NSLog(@"FAILED: macOS did not accept the swipe");
        return;
    }
    CGEventPost(kCGSessionEventTap, event);
    CFRelease(event);
}

static void end_slide(void) {
    if (!slide.on) {
        return;
    }
    slide.on = false;
    double speed = slide_released(&slide, NSProcessInfo.processInfo.systemUptime);
    bool goes_on = speed * slide.travel > 0;
    send_swipe(goes_on ? ENDED : TAKEN_BACK, speed);
    if (getenv("MONIVOX_TALK") != NULL) {
        NSLog(@"slide %s, travel %.2f, speed %.1f", goes_on ? "goes on" : "goes back", slide.travel, slide.speed);
    }
}

static bool needs_keys(const Action *action) {
    return action != NULL && (action->how == PRESS_KEY || action->how == PRESS_MEDIA_KEY);
}

static void act(const Action *action) {
    if (action == NULL) {
        return;
    }
    // For looking into a report.
    if (getenv("MONIVOX_TALK") != NULL) {
        NSLog(@"%s, x %d, y %d", action->name, hold.x, hold.y);
    }
    if (needs_keys(action) && !CGPreflightPostEventAccess()) {
        NSLog(@"%s waits for the Accessibility permission", action->name);
        return;
    }
    switch (action->how) {
        case TELL_DOCK:
            if (action->dock != NULL) {
                tell_dock(action->dock);
            }
            break;
        case OPEN_APPS: [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:@"/System/Applications/Apps.app"]]; break;
        case TURN_WHEEL: turn_wheel(); break;
        case PRESS_KEY: press_key(action->key, action->with); break;
        case PRESS_MEDIA_KEY: press_media_key(action->key); break;
    }
}

static void act_on_thumb(Gesture gesture) {
    for (int i = 0; i < BUTTON_COUNT; i++) {
        if (gesture != NOTHING && buttons[i].gesture == gesture) {
            act(buttons[i].action);
        }
    }
}

static int desktop_direction(const Action *action) {
    if (action == action_named("desktopLeft")) {
        return -1;
    }
    return action != NULL && action == action_named("desktopRight") ? 1 : 0;
}

// False when this gesture is no change of desktop, or when only the keys can do it.
static bool begin_slide(Gesture gesture, double now) {
    int direction = 0;
    for (int i = 0; i < BUTTON_COUNT; i++) {
        if ((gesture == LEFT || gesture == RIGHT) && buttons[i].gesture == gesture) {
            direction = desktop_direction(buttons[i].action);
        }
    }
    if (direction == 0 || NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 || !CGPreflightPostEventAccess()) {
        return false;
    }
    slide = (Slide){.on = true, .direction = gesture == LEFT ? -direction : direction, .last = now};
    send_swipe(BEGAN, 0);
    return true;
}

static void on_thumb_movement(int dx, int dy) {
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!slide.on) {
        Gesture gesture = moved(&hold, dx, dy, now);
        if (!begin_slide(gesture, now)) {
            act_on_thumb(gesture);
            return;
        }
    }
    slide_moved(&slide, dx, now);
    send_swipe(CHANGED, slide.speed);
}

// -- The buttons

static void share(int button, uint8_t how) {
    uint8_t params[] = {(uint8_t)(button >> 8), (uint8_t)button, how};
    if (!ask(button_feature, 3, params, 3, NULL)) {
        NSLog(@"FAILED: the mouse did not share button 0x%02x", button);
    }
}

static void take_buttons(void) {
    if (mouse == NULL) {
        return;
    }
    uint8_t reply[REPLY];
    uint8_t sensor = 0;
    uint8_t speed_feature = index_of(SPEED);
    if (speed_feature != 0 && ask(speed_feature, 2, &sensor, 1, reply)) {
        desktop_distance = word(reply + 1);
        swipe_distance = desktop_distance * 12 / 100;
    }
    button_feature = index_of(BUTTONS_FEATURE);
    if (button_feature == 0) {
        NSLog(@"FAILED: the mouse did not say how to share its buttons");
        return;
    }
    bool thumb = false;
    for (int i = 0; i < BUTTON_COUNT; i++) {
        if (buttons[i].action == NULL) {
            continue;
        }
        if (buttons[i].number != THUMB) {
            share(buttons[i].number, PRESSES_TO_US);
        } else if (!thumb) {
            share(THUMB, ALL_TO_US);
            thumb = true;
        }
    }
    NSLog(@"mouse buttons: ready");
}

// Without this the buttons would stay dead until the mouse is switched off and on.
static void give_back_and_leave(void) {
    end_slide();
    for (int i = 0; i < BUTTON_COUNT && mouse != NULL && button_feature != 0; i++) {
        if (buttons[i].action != NULL) {
            uint8_t params[] = {(uint8_t)(buttons[i].number >> 8), (uint8_t)buttons[i].number, GIVE_BACK};
            send_once(button_feature, 3, params, 3);
        }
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

static int listen_to_buttons(NSArray<NSString *> *choices, bool may_ask) {
    bool keys = false;
    for (NSString *choice in choices) {
        if (!choose(choice.UTF8String)) {
            NSLog(@"FAILED: unknown choice %@", choice);
        }
    }
    for (int i = 0; i < BUTTON_COUNT; i++) {
        keys = keys || needs_keys(buttons[i].action);
    }
    if (keys && may_ask && !CGPreflightPostEventAccess()) {
        CGRequestPostEventAccess();
    }
    signal(SIGTERM, SIG_IGN);
    leave_on(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0);
    // Without the app nobody could switch this off.
    leave_on(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)getppid(), DISPATCH_PROC_EXIT);
    if (getppid() == 1) {
        return 0;
    }
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    if (!open_manager(take_buttons)) {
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
        if ([words.firstObject isEqual:@"--listen"]) {
            NSPredicate *choice = [NSPredicate predicateWithFormat:@"SELF CONTAINS '='"];
            return listen_to_buttons([words filteredArrayUsingPredicate:choice], [words containsObject:@"--ask"]);
        }
        if ([words.firstObject isEqual:@"--read"]) {
            return run_settings(nil, nil);
        }
        if ([words.firstObject isEqual:@"--set"] && words.count == 3) {
            return run_settings(words[1], words[2]);
        }
        fprintf(stderr, "usage: mouse --listen [--ask] BUTTON=ACTION... | --read [--ask] | --set NAME VALUE | --selfcheck\n");
        return 2;
    }
}
