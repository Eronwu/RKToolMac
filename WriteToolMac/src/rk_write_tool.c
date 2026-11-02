/*
 * Rockchip Vendor Storage Writer & Reader (rk_write_tool)
 * Version 2.0
 *
 * Copyright (c) 2025-2026 Eron (开博尔 / Kaiboer)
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
 * A simple command-line utility to read, write, and verify Serial Number (SN),
 * MAC addresses, and other vendor-specific data on the Rockchip vendor storage
 * partition (/dev/vendor_storage) directly from an Android device via ADB.
 *
 * Updates in v2.0:
 * 1. Automatic write-then-readback verification (VENDOR_READ_IO) to guard against
 *    silent kernel driver write failures.
 * 2. Full read / query support (read specific types or dump all items).
 * 3. Raw mode output option (--raw) for easy shell scripting integration.
 * 4. Safety warning when changing SN prefix, which alters U-Boot DTB selection.
 * 5. Clean hex formatting for binary data items.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <stdint.h>
#include <ctype.h>
#include <errno.h>

#define TOOL_VERSION        "2.0"

/* Rockchip Vendor Storage Definitions */
#define VENDOR_REQ_TAG      0x56524551
#define VENDOR_READ_IO      _IOW('v', 0x01, uint32_t)
#define VENDOR_WRITE_IO     _IOW('v', 0x02, uint32_t)

/* Standard Rockchip Vendor IDs */
#define SN_ID               1
#define WIFI_MAC_ID         2
#define LAN_MAC_ID          3
#define BT_MAC_ID           4
#define HDCP_14_HDMI_ID     5
#define HDCP_2X_ID          7

#define MAX_DATA_LEN        1024

typedef struct {
    uint32_t tag;
    uint16_t id;
    uint16_t len;
    uint8_t  data[MAX_DATA_LEN];
} RK_VENDOR_REQ;

/* Convert hex character to int */
static int hex2int(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
}

/* Convert hex string "AABBCC..." or "AA:BB:CC..." to binary bytes */
static int hex_string_to_bytes(const char *hex, uint8_t *buf, int max_len) {
    char clean_hex[2048];
    int clean_idx = 0;
    for (int i = 0; hex[i] != '\0'; i++) {
        if (isxdigit((unsigned char)hex[i])) {
            if (clean_idx < (int)sizeof(clean_hex) - 1) {
                clean_hex[clean_idx++] = hex[i];
            }
        } else if (hex[i] != ':' && hex[i] != '-' && hex[i] != ' ' && hex[i] != '.') {
            return -1; /* invalid delimiter or character */
        }
    }
    clean_hex[clean_idx] = '\0';

    int len = clean_idx;
    if (len % 2 != 0) return -1; /* Must be even length */

    int byte_len = len / 2;
    if (byte_len > max_len) return -1;

    for (int i = 0; i < byte_len; i++) {
        int high = hex2int(clean_hex[i * 2]);
        int low  = hex2int(clean_hex[i * 2 + 1]);
        if (high < 0 || low < 0) return -1;
        buf[i] = (uint8_t)((high << 4) | low);
    }
    return byte_len;
}

/* Format binary MAC bytes into "XX:XX:XX:XX:XX:XX" string */
static void format_mac_string(const uint8_t *bytes, int len, char *out, size_t out_len) {
    if (len <= 0) {
        if (out_len > 0) out[0] = '\0';
        return;
    }
    int pos = 0;
    for (int i = 0; i < len; i++) {
        int written = snprintf(out + pos, out_len > (size_t)pos ? out_len - pos : 0,
                               (i == 0) ? "%02X" : ":%02X", bytes[i]);
        if (written < 0 || (size_t)(pos + written) >= out_len) break;
        pos += written;
    }
}

/* Check if buffer contains only printable ASCII characters */
static int is_printable_string(const uint8_t *buf, int len) {
    if (len <= 0) return 0;
    for (int i = 0; i < len; i++) {
        if (!isprint(buf[i]) && buf[i] != '\0' && buf[i] != '\n' && buf[i] != '\r' && buf[i] != '\t') {
            return 0;
        }
    }
    return 1;
}

/* Map string type or numeric ID to ID and attributes */
static int parse_type_str(const char *type, int *id, int *is_mac, const char **name) {
    if (strcasecmp(type, "sn") == 0) {
        *id = SN_ID;
        *is_mac = 0;
        *name = "SN";
        return 0;
    } else if (strcasecmp(type, "wifi") == 0 || strcasecmp(type, "wifi_mac") == 0 || strcasecmp(type, "wlan") == 0) {
        *id = WIFI_MAC_ID;
        *is_mac = 1;
        *name = "WIFI_MAC";
        return 0;
    } else if (strcasecmp(type, "lan") == 0 || strcasecmp(type, "lan_mac") == 0 || strcasecmp(type, "eth") == 0) {
        *id = LAN_MAC_ID;
        *is_mac = 1;
        *name = "LAN_MAC";
        return 0;
    } else if (strcasecmp(type, "bt") == 0 || strcasecmp(type, "bt_mac") == 0 || strcasecmp(type, "bluetooth") == 0) {
        *id = BT_MAC_ID;
        *is_mac = 1;
        *name = "BT_MAC";
        return 0;
    }

    /* Check if numeric ID */
    char *endptr = NULL;
    long num = strtol(type, &endptr, 10);
    if (endptr && *endptr == '\0' && num > 0 && num <= 126) {
        *id = (int)num;
        *is_mac = (*id >= 2 && *id <= 4) ? 1 : 0;
        *name = "CUSTOM_ID";
        return 0;
    }

    return -1;
}

/* Open /dev/vendor_storage with detailed error logging */
static int open_vendor_storage(int flags) {
    int fd = open("/dev/vendor_storage", flags);
    if (fd < 0) {
        if (errno == ENOENT) {
            fprintf(stderr, "Error: /dev/vendor_storage does not exist.\n"
                            "       Is the Rockchip vendor_storage kernel module loaded?\n");
        } else if (errno == EACCES || errno == EPERM) {
            fprintf(stderr, "Error: Permission denied opening /dev/vendor_storage.\n"
                            "       Root privileges required (run as root via 'su' or 'adb root').\n");
        } else {
            fprintf(stderr, "Error: Failed to open /dev/vendor_storage (%s).\n", strerror(errno));
        }
    }
    return fd;
}

/* Read item by ID from /dev/vendor_storage via ioctl */
static int vendor_storage_read(int fd, int id, uint8_t *buf, int max_len) {
    RK_VENDOR_REQ req;
    memset(&req, 0, sizeof(req));
    req.tag = VENDOR_REQ_TAG;
    req.id = (uint16_t)id;
    req.len = (uint16_t)max_len;

    int ret = ioctl(fd, VENDOR_READ_IO, &req);
    if (ret < 0) {
        return -1;
    }

    int actual_len = req.len;
    if (actual_len > max_len) {
        actual_len = max_len;
    }
    memcpy(buf, req.data, actual_len);
    return actual_len;
}

/* Write item by ID to /dev/vendor_storage via ioctl */
static int vendor_storage_write(int fd, int id, const uint8_t *data, int len) {
    if (len > MAX_DATA_LEN) {
        fprintf(stderr, "Error: Data size %d exceeds maximum %d bytes\n", len, MAX_DATA_LEN);
        return -1;
    }

    RK_VENDOR_REQ req;
    memset(&req, 0, sizeof(req));
    req.tag = VENDOR_REQ_TAG;
    req.id = (uint16_t)id;
    req.len = (uint16_t)len;
    memcpy(req.data, data, len);

    int ret = ioctl(fd, VENDOR_WRITE_IO, &req);
    if (ret < 0) {
        fprintf(stderr, "Error: ioctl(VENDOR_WRITE_IO) failed (%s)\n", strerror(errno));
        return -1;
    }
    return 0;
}

/* Read single item and print in formatted or raw format */
static int do_read_one(int fd, int id, const char *name, int is_mac, int raw) {
    uint8_t buf[MAX_DATA_LEN];
    memset(buf, 0, sizeof(buf));
    int len = vendor_storage_read(fd, id, buf, sizeof(buf) - 1);

    if (len < 0) {
        if (!raw) {
            printf("  [%-8s] ID=%-2d : <Not set / Empty>\n", name, id);
        }
        return -1;
    }

    if (raw) {
        if (is_mac && len == 6) {
            char mac_str[32];
            format_mac_string(buf, len, mac_str, sizeof(mac_str));
            printf("%s\n", mac_str);
        } else if (is_printable_string(buf, len)) {
            buf[len] = '\0';
            printf("%s\n", (char *)buf);
        } else {
            for (int i = 0; i < len; i++) printf("%02X", buf[i]);
            printf("\n");
        }
        return 0;
    }

    if (is_mac && len == 6) {
        char mac_str[32];
        format_mac_string(buf, len, mac_str, sizeof(mac_str));
        printf("  [%-8s] ID=%-2d : %s (Raw: %02X%02X%02X%02X%02X%02X)\n",
               name, id, mac_str,
               buf[0], buf[1], buf[2], buf[3], buf[4], buf[5]);
    } else if (is_printable_string(buf, len)) {
        buf[len] = '\0';
        printf("  [%-8s] ID=%-2d : \"%s\" (%d bytes)\n", name, id, (char *)buf, len);
    } else {
        printf("  [%-8s] ID=%-2d : Hex(", name, id);
        for (int i = 0; i < len; i++) {
            printf("%02X%s", buf[i], (i == len - 1) ? "" : ":");
        }
        printf(") (%d bytes)\n", len);
    }
    return 0;
}

/* Dump all primary vendor storage items */
static void do_dump_all(int fd) {
    printf("================ Rockchip Vendor Storage (/dev/vendor_storage) ================\n");
    do_read_one(fd, SN_ID,       "SN",       0, 0);
    do_read_one(fd, WIFI_MAC_ID, "WIFI_MAC", 1, 0);
    do_read_one(fd, LAN_MAC_ID,  "LAN_MAC",  1, 0);
    do_read_one(fd, BT_MAC_ID,   "BT_MAC",   1, 0);
    printf("===============================================================================\n");
}

/* Write item and optionally verify via readback */
static int do_write_item(int fd, int id, const char *name, const char *value, int is_mac, int verify) {
    uint8_t bin_buf[MAX_DATA_LEN];
    int data_len = 0;

    if (is_mac) {
        int converted = hex_string_to_bytes(value, bin_buf, sizeof(bin_buf));
        if (converted < 0) {
            fprintf(stderr, "Error: Invalid MAC hex address format: '%s'\n", value);
            return 1;
        }
        if (converted != 6) {
            fprintf(stderr, "Warning: MAC addresses are typically 6 bytes, but got %d bytes.\n", converted);
        }
        data_len = converted;

        char formatted[32];
        format_mac_string(bin_buf, data_len, formatted, sizeof(formatted));
        printf("[WRITE] Target: %s (ID %d) -> %s (Binary %d bytes)\n", name, id, formatted, data_len);
    } else {
        data_len = (int)strlen(value);
        if (data_len <= 0) {
            fprintf(stderr, "Error: Value cannot be empty\n");
            return 1;
        }
        if (data_len > MAX_DATA_LEN) {
            fprintf(stderr, "Error: Value exceeds max allowed length (%d)\n", MAX_DATA_LEN);
            return 1;
        }
        memcpy(bin_buf, value, data_len);
        printf("[WRITE] Target: %s (ID %d) -> \"%s\" (String %d bytes)\n", name, id, value, data_len);

        /* Warning for SN prefix change affecting DTB selection */
        if (id == SN_ID && data_len >= 4) {
            printf("[NOTE] SN Prefix: '%.4s'. Reminder: Rockchip U-Boot selects DTB based on SN prefix.\n", value);
        }
    }

    if (vendor_storage_write(fd, id, bin_buf, data_len) != 0) {
        fprintf(stderr, "[WRITE] FAILED: ioctl write returned error.\n");
        return 1;
    }
    printf("[WRITE] SUCCESS: ioctl write completed.\n");

    if (verify) {
        printf("[VERIFY] Reading back from /dev/vendor_storage to verify...\n");
        uint8_t readback[MAX_DATA_LEN];
        memset(readback, 0, sizeof(readback));
        int rb_len = vendor_storage_read(fd, id, readback, sizeof(readback));

        if (rb_len < 0) {
            fprintf(stderr, "[VERIFY] FAILED: Readback failed (item not found in vendor storage)!\n");
            return 2;
        }

        if (rb_len != data_len || memcmp(bin_buf, readback, data_len) != 0) {
            fprintf(stderr, "[VERIFY] FAILED: Readback data mismatch!\n");
            fprintf(stderr, "  Expected (%d bytes): ", data_len);
            for (int i = 0; i < data_len; i++) fprintf(stderr, "%02X ", bin_buf[i]);
            fprintf(stderr, "\n  Readback (%d bytes): ", rb_len);
            for (int i = 0; i < rb_len; i++) fprintf(stderr, "%02X ", readback[i]);
            fprintf(stderr, "\n");
            return 3;
        }

        printf("[VERIFY] SUCCESS: Readback verified (%d bytes match exactly).\n", data_len);
    }

    return 0;
}

static void print_usage(const char *prog) {
    printf("Rockchip Vendor Storage Tool (rk_write_tool) v%s\n", TOOL_VERSION);
    printf("Author: Eron (Kaiboer inc.)\n\n");
    printf("Usage:\n");
    printf("  Write item (with automatic verification):\n");
    printf("    %s <type> <value> [--no-verify]\n", prog);
    printf("    %s write <type> <value> [--no-verify]\n\n", prog);
    printf("  Read item:\n");
    printf("    %s read <type> [--raw]\n", prog);
    printf("    %s r <type> [--raw]\n\n", prog);
    printf("  Dump all items:\n");
    printf("    %s read all\n", prog);
    printf("    %s dump\n\n", prog);
    printf("Supported Types:\n");
    printf("  sn          - Serial Number (ID 1, ASCII string)\n");
    printf("  wifi        - WiFi MAC Address (ID 2, Hex: AA:BB:CC:DD:EE:FF or AABBCCDDEEFF)\n");
    printf("  lan         - LAN MAC Address (ID 3, Hex: AA:BB:CC:DD:EE:FF or AABBCCDDEEFF)\n");
    printf("  bt          - Bluetooth MAC Address (ID 4, Hex: AA:BB:CC:DD:EE:FF or AABBCCDDEEFF)\n");
    printf("  <number>    - Custom numeric ID (1-126)\n\n");
    printf("Options:\n");
    printf("  --no-verify - Skip automatic readback verification after write\n");
    printf("  --raw, -r   - Output raw value only (for shell scripts)\n");
    printf("  -h, --help  - Show this help message\n\n");
    printf("Examples:\n");
    printf("  %s sn 0301250011F10040\n", prog);
    printf("  %s wifi AA:BB:CC:DD:EE:01\n", prog);
    printf("  %s read sn\n", prog);
    printf("  %s read all\n", prog);
}

int main(int argc, char *argv[]) {
    if (argc < 2) {
        print_usage(argv[0]);
        return 1;
    }

    if (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "help") == 0) {
        print_usage(argv[0]);
        return 0;
    }

    /* Check for 'dump' */
    if (strcmp(argv[1], "dump") == 0) {
        int fd = open_vendor_storage(O_RDONLY);
        if (fd < 0) return 1;
        do_dump_all(fd);
        close(fd);
        return 0;
    }

    /* Check for 'read' or 'r' */
    if (strcmp(argv[1], "read") == 0 || strcmp(argv[1], "r") == 0) {
        if (argc == 2 || (argc >= 3 && strcasecmp(argv[2], "all") == 0)) {
            int fd = open_vendor_storage(O_RDONLY);
            if (fd < 0) return 1;
            do_dump_all(fd);
            close(fd);
            return 0;
        }

        const char *type = argv[2];
        int raw = 0;
        for (int i = 3; i < argc; i++) {
            if (strcmp(argv[i], "--raw") == 0 || strcmp(argv[i], "-r") == 0) {
                raw = 1;
            }
        }

        int id = 0, is_mac = 0;
        const char *name = NULL;
        if (parse_type_str(type, &id, &is_mac, &name) < 0) {
            fprintf(stderr, "Error: Unknown type '%s'\n", type);
            return 1;
        }

        int fd = open_vendor_storage(O_RDONLY);
        if (fd < 0) return 1;
        int ret = do_read_one(fd, id, name, is_mac, raw);
        close(fd);
        return (ret == 0) ? 0 : 1;
    }

    /* Write command */
    int arg_idx = 1;
    if (strcmp(argv[1], "write") == 0 || strcmp(argv[1], "w") == 0) {
        arg_idx = 2;
    }

    if (arg_idx + 1 >= argc) {
        fprintf(stderr, "Error: Missing type or value for write command\n\n");
        print_usage(argv[0]);
        return 1;
    }

    const char *type = argv[arg_idx];
    const char *value = argv[arg_idx + 1];
    int verify = 1;

    for (int i = arg_idx + 2; i < argc; i++) {
        if (strcmp(argv[i], "--no-verify") == 0 || strcmp(argv[i], "-n") == 0) {
            verify = 0;
        }
    }

    int id = 0, is_mac = 0;
    const char *name = NULL;
    if (parse_type_str(type, &id, &is_mac, &name) < 0) {
        fprintf(stderr, "Error: Unknown type '%s'\n", type);
        print_usage(argv[0]);
        return 1;
    }

    int fd = open_vendor_storage(O_RDWR);
    if (fd < 0) return 1;

    int ret = do_write_item(fd, id, name, value, is_mac, verify);
    close(fd);
    return ret;
}
