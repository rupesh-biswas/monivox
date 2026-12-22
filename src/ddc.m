// ddc: reads or sets one monitor setting (VCP code) over DDC/CI, or lists what a monitor offers. DDC code shared with volume-keys.m.
#import <Foundation/Foundation.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static UInt8 vcp = 0x10;
// ponytail: private Apple Silicon API (same one m1ddc and MonitorControl use); a macOS update can break it.
typedef CFTypeRef IOAVServiceRef;
extern IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
extern IOReturn IOAVServiceReadI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset, void *buffer, uint32_t size);
extern IOReturn IOAVServiceWriteI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t dataAddress, void *buffer, uint32_t size);

#define DDC_CHIP 0x37
#define DDC_HOST 0x51
#define EDID_CHIP 0x50
#define EDID_LENGTH 128
#define READ_ATTEMPTS 4
#define WRITE_REPEATS 2
#define WRITE_WAIT_US 10000
#define READ_WAIT_US 50000
#define NAME_SIZE 64
#define PIECE_SIZE 32
#define LIST_SIZE 4096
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

static int write_packet(IOAVServiceRef service, UInt8 *packet, uint32_t length) {
    for (int i = 0; i < WRITE_REPEATS; i++) {
        usleep(WRITE_WAIT_US);
        if (IOAVServiceWriteI2C(service, DDC_CHIP, DDC_HOST, packet, length) != kIOReturnSuccess) {
            return 0;
        }
    }
    return 1;
}

// Returns 1 with values, 0 when no valid reply came back, -1 when the monitor says the code is unsupported.
static int read_value(IOAVServiceRef service, int *current, int *maximum) {
    UInt8 request[4] = {0x82, 0x01, vcp, 0};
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
        int header_ok = reply[0] == 0x6E && (reply[1] == 0x88 || reply[1] == DDC_HOST) && reply[2] == 0x02 && reply[4] == vcp;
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

// Copies one piece of the monitor's list of settings. Returns its length, 0 after the last one, -1 when no valid reply came back.
static int read_piece(IOAVServiceRef service, int offset, char *out) {
    UInt8 request[5] = {0x83, 0xF3, (UInt8)(offset >> 8), (UInt8)(offset & 0xFF), 0};
    request[4] = 0x6E ^ DDC_HOST ^ request[0] ^ request[1] ^ request[2] ^ request[3];
    for (int attempt = 0; attempt < READ_ATTEMPTS; attempt++) {
        if (!write_packet(service, request, sizeof(request))) {
            continue;
        }
        usleep(READ_WAIT_US);
        UInt8 reply[PIECE_SIZE + 8] = {0};
        if (IOAVServiceReadI2C(service, DDC_CHIP, DDC_HOST, reply, sizeof(reply)) != kIOReturnSuccess) {
            continue;
        }
        // reply: 6E length E3 offsetHi offsetLo text checksum
        int length = (reply[1] & 0x7F) - 3;
        int header_ok = reply[0] == 0x6E && reply[2] == 0xE3 && ((reply[3] << 8) | reply[4]) == offset;
        if (!header_ok || length < 0 || length > PIECE_SIZE) {
            continue;
        }
        UInt8 checksum = 0x50;
        for (int i = 0; i < length + 5; i++) {
            checksum ^= reply[i];
        }
        if (checksum != reply[length + 5]) {
            continue;
        }
        memcpy(out, reply + 5, length);
        return length;
    }
    return -1;
}

static int print_list(IOAVServiceRef service) {
    char text[LIST_SIZE] = {0};
    int length = 0;
    int piece = 0;
    do {
        piece = read_piece(service, length, text + length);
        length += piece;
    } while (piece > 0 && length + PIECE_SIZE < LIST_SIZE);
    if (piece < 0) {
        printf("no list\n");
        return 1;
    }
    printf("%s\n", text);
    return 0;
}

static int write_value(IOAVServiceRef service, int value) {
    UInt8 command[6] = {0x84, 0x03, vcp, (UInt8)(value >> 8), (UInt8)(value & 0xFF), 0};
    command[5] = 0x6E ^ DDC_HOST ^ command[0] ^ command[1] ^ command[2] ^ command[3] ^ command[4];
    return write_packet(service, command, sizeof(command));
}

// A write can return OK without landing, so every change is read back.
static int set_and_confirm(IOAVServiceRef service, int target, int *confirmed) {
    int maximum = 0;
    *confirmed = -1;
    if (!write_value(service, target)) {
        return 0;
    }
    if (read_value(service, confirmed, &maximum) != 1) {
        return 0;
    }
    return *confirmed == target;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: ddc <monitor name> list\n       ddc <monitor name> <hex VCP code> [value]\n");
        return 2;
    }
    IOAVServiceRef service = find_display(argv[1]);
    if (service == NULL) {
        printf("%s: no DDC connection\n", argv[1]);
        return 1;
    }
    if (strcmp(argv[2], "list") == 0) {
        return print_list(service);
    }
    char *end = NULL;
    long code = strtol(argv[2], &end, 16);
    if (*end != '\0' || code < 0 || code > 0xFF) {
        fprintf(stderr, "bad VCP code: %s\n", argv[2]);
        return 2;
    }
    vcp = (UInt8)code;
    int current = -1;
    int maximum = -1;
    int result = read_value(service, &current, &maximum);
    if (result != 1) {
        printf("%s vcp %02X: %s\n", argv[1], vcp, result == -1 ? "unsupported" : "no reply");
        return 1;
    }
    printf("%s vcp %02X: current=%d max=%d\n", argv[1], vcp, current, maximum);
    if (argc < 4) {
        return 0;
    }
    long target = strtol(argv[3], &end, 10);
    if (end == argv[3] || *end != '\0' || target < 0 || target > maximum) {
        fprintf(stderr, "value must be 0 to %d\n", maximum);
        return 2;
    }
    // Some monitors switch to another color mode on any write, even of the value they already have.
    int confirmed = current;
    int ok = current == target || set_and_confirm(service, (int)target, &confirmed);
    printf("set %ld, read back %d\n", target, confirmed);
    return ok ? 0 : 1;
}
