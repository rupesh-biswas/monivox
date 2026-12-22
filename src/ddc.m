// ddc: reads or sets one monitor setting (VCP code) over DDC/CI, or lists what a monitor offers.
#include "ddc.h"
#include <stdlib.h>

#define PIECE_SIZE 32
#define LIST_SIZE 4096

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
    UInt8 vcp = (UInt8)code;
    int current = -1;
    int maximum = -1;
    int result = read_value(service, vcp, &current, &maximum);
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
    int ok = current == target || set_and_confirm(service, vcp, (int)target, &confirmed);
    printf("set %ld, read back %d\n", target, confirmed);
    return ok ? 0 : 1;
}
