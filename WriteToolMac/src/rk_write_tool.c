/*
 * Rockchip Vendor Storage Writer (rk_write_tool)
 *
 * Copyright (c) 2025 Eron (开博尔)
 *
 * Author: Eron <eron@kaiboer.com>
 * Organization: Kaiboer inc.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 *
 * Description:
 * A simple command-line utility to write Serial Number (SN), MAC addresses,
 * and other vendor-specific data to the Rockchip vendor storage partition
 * (/dev/vendor_storage) directly from an Android device via ADB.
 *
 * This tool was created by Eron from Kaiboer to help developers on macOS/Linux
 * who do not have access to the Windows-only RKDevInfoWriteTool.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <stdint.h>
#include <ctype.h>

/* Rockchip Vendor Storage Definitions */
#define VENDOR_REQ_TAG      0x56524551
#define VENDOR_READ_IO      _IOW('v', 0x01, uint32_t)
#define VENDOR_WRITE_IO     _IOW('v', 0x02, uint32_t)

/* Vendor ID Definitions (Standard Rockchip mapping) */
#define SN_ID               1
#define WIFI_MAC_ID         2
#define LAN_MAC_ID          3
#define BT_MAC_ID           4

typedef struct {
    uint32_t tag;
    uint16_t id;
    uint16_t len;
    uint8_t  data[1024];
} RK_VENDOR_REQ;

// Helper to convert hex char to int
int hex2int(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

// Convert hex string "AABBCC..." to binary bytes
// Handles optional delimiters like ':' or '-'
int hex_string_to_bytes(const char *hex, uint8_t *buf, int max_len) {
    // Skip delimiters like ':' or '-'
    char clean_hex[2048];
    int clean_idx = 0;
    for (int i = 0; hex[i] != '\0'; i++) {
        if (isxdigit(hex[i])) {
            if (clean_idx < sizeof(clean_hex) - 1) {
                clean_hex[clean_idx++] = hex[i];
            }
        }
    }
    clean_hex[clean_idx] = '\0';

    int len = clean_idx;
    if (len % 2 != 0) return -1; // Must be even length
    
    int byte_len = len / 2;
    if (byte_len > max_len) return -1; // Too long

    for (int i = 0; i < byte_len; i++) {
        int high = hex2int(clean_hex[i*2]);
        int low = hex2int(clean_hex[i*2+1]);
        if (high < 0 || low < 0) return -1; // Should not happen due to isxdigit check
        buf[i] = (high << 4) | low;
    }
    return byte_len;
}

void print_usage(const char *prog_name) {
    printf("Rockchip Vendor Storage Writer\n");
    printf("Developed by Eron. Kaiboer inc.\n\n");
    printf("Usage: %s <type> <value>\n", prog_name);
    printf("Supported Types:\n");
    printf("  sn       - Write Serial Number (String format)\n");
    printf("  wifi     - Write WIFI MAC Address (Hex format)\n");
    printf("  lan      - Write LAN MAC Address (Hex format)\n");
    printf("  bt       - Write Bluetooth MAC Address (Hex format)\n");
    printf("\nExample:\n");
    printf("  %s sn RK12345678\n", prog_name);
    printf("  %s lan AABBCCDDEEFF\n", prog_name);
}

int main(int argc, char *argv[]) {
    if (argc < 3) {
        print_usage(argv[0]);
        return 1;
    }

    char *type = argv[1];
    char *value = argv[2];
    int id = 0;
    int is_mac = 0;

    if (strcmp(type, "sn") == 0) {
        id = SN_ID;
        is_mac = 0;
    } else if (strcmp(type, "wifi") == 0) {
        id = WIFI_MAC_ID;
        is_mac = 1;
    } else if (strcmp(type, "lan") == 0) {
        id = LAN_MAC_ID;
        is_mac = 1;
    } else if (strcmp(type, "bt") == 0) {
        id = BT_MAC_ID;
        is_mac = 1;
    } else {
        printf("Error: Unknown type '%s'\n", type);
        print_usage(argv[0]);
        return 1;
    }

    int fd = open("/dev/vendor_storage", O_RDWR);
    if (fd < 0) {
        perror("Error: Failed to open /dev/vendor_storage (Root permission required?)");
        return 1;
    }

    RK_VENDOR_REQ req;
    memset(&req, 0, sizeof(req));
    req.tag = VENDOR_REQ_TAG;
    req.id = id;

    if (is_mac) {
        int bin_len = hex_string_to_bytes(value, req.data, sizeof(req.data));
        if (bin_len < 0) {
            printf("Error: Invalid MAC hex string format.\n");
            close(fd);
            return 1;
        }
        req.len = bin_len;
        printf("Preparing to write MAC (Binary, %d bytes)...\n", bin_len);
    } else {
        // Handle SN: Write as String
        req.len = strlen(value);
        if (req.len > sizeof(req.data)) {
            printf("Error: Data too long (max %lu bytes)\n", sizeof(req.data));
            close(fd);
            return 1;
        }
        memcpy(req.data, value, req.len);
        printf("Preparing to write SN (String, %d bytes)...\n", req.len);
    }

    int ret = ioctl(fd, VENDOR_WRITE_IO, &req);
    if (ret < 0) {
        perror("Error: ioctl failed");
        close(fd);
        return 1;
    }

    printf("Success: Wrote '%s' to ID %d\n", value, id);

    close(fd);
    return 0;
}
