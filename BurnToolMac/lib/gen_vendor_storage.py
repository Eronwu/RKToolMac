#!/usr/bin/env python3
"""
gen_vendor_storage.py - Generate Rockchip vendor_storage binary image for burn-mode SN/MAC writing.

On RK3568 eMMC, vendor_storage is at LBA 7168 (0x1C00), with 4 redundant copies
of 128 sectors (64KB) each. The kernel driver (sdmmc_vendor_storage.c) reads all
4 copies and picks the one with the highest version.

This tool generates a vendor_storage image containing SN and/or MAC addresses,
suitable for writing via:
    upgrade_tool wl 7168 vendor_storage.img

It can also dump the contents of an existing vendor_storage image:
    python3 gen_vendor_storage.py --dump vendor_storage.img

And merge with existing data (preserving items not explicitly set):
    python3 gen_vendor_storage.py --wifi-mac AA:BB:CC:DD:EE:01 --merge-from existing.bin -o new.img

Vendor storage layout (struct vendor_info, 65536 bytes = 128 sectors):
  offset 0:    tag        (u32) = 0x524B5644 ("RKVD")
  offset 4:    version    (u32) = 1
  offset 8:    next_index (u16)
  offset 10:   item_num   (u16)
  offset 12:   free_offset(u16)
  offset 14:   free_size  (u16)
  offset 16:   item[126]  (126 * 8 = 1008 bytes)
  offset 1024: data[]     (64504 bytes)
  offset 65528: hash      (u32) - not checked by kernel, set to 0
  offset 65532: version2  (u32) = version

Each vendor_item:
  id      (u16)  - VENDOR_SN_ID=1, WIFI_MAC=2, LAN_MAC=3, BT_MAC=4
  offset  (u16)  - offset within data[]
  size    (u16)  - actual data size
  flag    (u16)  - 0

Usage:
  # Generate with SN only
  python3 gen_vendor_storage.py --sn 02000001 -o vendor_storage.img

  # Generate with SN + MAC addresses
  python3 gen_vendor_storage.py --sn 02000001 --wifi-mac AABBCCDDEE11 -o vendor_storage.img

  # MAC only (preserve existing SN via merge)
  python3 gen_vendor_storage.py --wifi-mac AA:BB:CC:DD:EE:01 --merge-from existing.bin -o new.img

  # Dump contents of an existing image
  python3 gen_vendor_storage.py --dump vendor_storage.img
"""

import argparse
import struct
import sys
import os

# Constants from kernel-4.19/drivers/soc/rockchip/sdmmc_vendor_storage.c
EMMC_VENDOR_PART_START = 1024 * 7   # 7168 sectors
EMMC_VENDOR_PART_SIZE  = 128         # 128 sectors = 64KB per copy
EMMC_VENDOR_PART_NUM   = 4
EMMC_VENDOR_TAG        = 0x524B5644  # "RKVD"

# Vendor item IDs from hardware/rockchip/drmservice/drmservice.c
VENDOR_SN_ID       = 1
VENDOR_WIFI_MAC_ID = 2
VENDOR_LAN_MAC_ID  = 3
VENDOR_BT_MAC_ID   = 4

# Struct sizes
VENDOR_INFO_SIZE = EMMC_VENDOR_PART_SIZE * 512  # 65536 bytes
HEADER_SIZE = 16                                 # tag + version + next_index + item_num + free_offset + free_size
ITEM_SIZE = 8                                    # id + offset + size + flag
MAX_ITEMS = 126
DATA_OFFSET = HEADER_SIZE + MAX_ITEMS * ITEM_SIZE  # 16 + 1008 = 1024
DATA_SIZE = VENDOR_INFO_SIZE - DATA_OFFSET - 8     # 65536 - 1024 - 8 = 64504
ALIGN_SIZE = 0x40  # 64-byte alignment for data items


def parse_vendor_info(data: bytes) -> dict:
    """Parse a vendor_info struct and return {id: data_bytes} dict."""
    if len(data) < VENDOR_INFO_SIZE:
        raise ValueError(f"Data too short: {len(data)} < {VENDOR_INFO_SIZE}")
    tag, version, next_index, item_num, free_offset, free_size = \
        struct.unpack_from('<IIHHHH', data, 0)
    if tag != EMMC_VENDOR_TAG:
        return {}  # not a valid vendor_storage, treat as empty
    items = {}
    for i in range(item_num):
        off = HEADER_SIZE + i * ITEM_SIZE
        vid, voff, vsize, vflag = struct.unpack_from('<HHHH', data, off)
        if vid == 0:
            break
        item_data = data[DATA_OFFSET + voff : DATA_OFFSET + voff + vsize]
        items[vid] = item_data
    return items


def build_vendor_info(items: dict) -> bytes:
    """Build a single vendor_info struct (65536 bytes) from a dict of {id: data_bytes}."""
    buf = bytearray(VENDOR_INFO_SIZE)

    item_num = 0
    free_offset = 0
    item_entries = []

    for vid, data in items.items():
        if item_num >= MAX_ITEMS:
            raise ValueError(f"Too many items (max {MAX_ITEMS})")
        align_len = (len(data) + ALIGN_SIZE - 1) & ~(ALIGN_SIZE - 1)  # align to 64
        if free_offset + align_len > DATA_SIZE:
            raise ValueError(f"Data area overflow at item id={vid}")

        # Write item entry
        off = HEADER_SIZE + item_num * ITEM_SIZE
        struct.pack_into('<HHHH', buf, off, vid, free_offset, len(data), 0)

        # Write data
        buf[DATA_OFFSET + free_offset : DATA_OFFSET + free_offset + len(data)] = data

        item_entries.append((vid, free_offset, len(data)))
        free_offset += align_len
        item_num += 1

    # Write header
    struct.pack_into('<IIHHHH', buf, 0,
                     EMMC_VENDOR_TAG,  # tag
                     1,                # version
                     0,                # next_index (will be updated if multi-copy)
                     item_num,         # item_num
                     free_offset,      # free_offset
                     DATA_SIZE - free_offset)  # free_size

    # Write hash (not checked by kernel, set to 0) and version2
    struct.pack_into('<II', buf, VENDOR_INFO_SIZE - 8,
                     0,  # hash
                     1)  # version2

    return bytes(buf)


def build_multi_copy_image(items: dict, num_copies: int = EMMC_VENDOR_PART_NUM) -> bytes:
    """Build a multi-copy image for writing all redundant copies at once."""
    # For multi-copy, each copy has the same data but different version numbers
    # Actually, the kernel picks the highest version, so all copies should have
    # the same version. The next_index tells which slot to write next.
    # For initial programming, all copies get version=1.
    single = build_vendor_info(items)
    return single * num_copies


def parse_mac(mac_str: str) -> bytes:
    """Parse MAC address string (AA:BB:CC:DD:EE:FF or AABBCCDDEEFF) to 6 bytes."""
    clean = mac_str.replace(':', '').replace('-', '').replace(' ', '')
    if len(clean) != 12:
        raise ValueError(f"Invalid MAC address: {mac_str}")
    return bytes.fromhex(clean)


def main():
    parser = argparse.ArgumentParser(
        description='Generate Rockchip vendor_storage image for burn-mode SN/MAC writing')
    parser.add_argument('--sn', default=None,
                        help='Serial number (e.g. 02000001 for DMP-K7 #0001). '
                             'If omitted and merging, existing SN is preserved.')
    parser.add_argument('--dump', default=None,
                        help='Parse and display contents of an existing vendor_storage image file')
    parser.add_argument('--wifi-mac', default=None,
                        help='WiFi MAC address (e.g. AA:BB:CC:DD:EE:FF)')
    parser.add_argument('--lan-mac', default=None,
                        help='LAN MAC address')
    parser.add_argument('--bt-mac', default=None,
                        help='Bluetooth MAC address')
    parser.add_argument('--merge-from', default=None,
                        help='Read existing vendor_storage image file and preserve items not explicitly set')
    parser.add_argument('-o', '--output', default='vendor_storage.img',
                        help='Output file path (default: vendor_storage.img)')
    parser.add_argument('--copies', type=int, default=EMMC_VENDOR_PART_NUM,
                        choices=[1, 2, 3, 4],
                        help=f'Number of redundant copies (default: {EMMC_VENDOR_PART_NUM})')
    parser.add_argument('--lba', type=int, default=EMMC_VENDOR_PART_START,
                        help=f'Start LBA on eMMC (default: {EMMC_VENDOR_PART_START})')
    args = parser.parse_args()

    # --- Dump mode: parse and display existing image ---
    if args.dump:
        with open(args.dump, 'rb') as f:
            data = f.read()
        items = parse_vendor_info(data)
        if not items:
            print(f"[ERROR] No valid vendor_storage found in {args.dump}")
            sys.exit(1)
        names = {1:'SN', 2:'WiFi_MAC', 3:'LAN_MAC', 4:'BT_MAC'}
        print(f"=== vendor_storage dump: {args.dump} ===")
        print(f"  Size: {len(data)} bytes")
        for vid, vdata in sorted(items.items()):
            name = names.get(vid, f'ID_{vid}')
            if vid == 1:  # SN is ASCII
                print(f"  {name:12s} (id={vid:2d}): {vdata.decode('ascii', errors='replace').strip(chr(0))}")
            elif vid in (2, 3, 4):  # MAC is 6 bytes binary
                mac_str = ':'.join(f'{b:02X}' for b in vdata[:6])
                print(f"  {name:12s} (id={vid:2d}): {mac_str}")
            else:
                print(f"  {name:12s} (id={vid:2d}): {vdata.hex()}")
        print("=== end dump ===")
        return

    # Build items dict — start with existing items if merging
    items = {}
    if args.merge_from:
        try:
            with open(args.merge_from, 'rb') as f:
                existing_data = f.read()
            items = parse_vendor_info(existing_data)
            if items:
                print(f"[INFO] Merged {len(items)} existing items from {args.merge_from}")
                for vid, vdata in sorted(items.items()):
                    names = {1:'SN', 2:'WiFi_MAC', 3:'LAN_MAC', 4:'BT_MAC'}
                    name = names.get(vid, f'ID_{vid}')
                    if vid in (2, 3, 4):
                        mac_str = ':'.join(f'{b:02X}' for b in vdata[:6])
                        print(f"       {name} (id={vid}): {mac_str}")
                    else:
                        print(f"       {name} (id={vid}): {vdata.decode('ascii', errors='replace').strip()}")
            else:
                print(f"[INFO] No valid vendor_storage found in {args.merge_from}, starting fresh")
        except FileNotFoundError:
            print(f"[INFO] {args.merge_from} not found, starting fresh")

    # Override/add specified items
    if args.sn:
        sn_bytes = args.sn.encode('ascii')
        if len(sn_bytes) > 30:
            raise ValueError(f"SN too long (max 30 bytes): {args.sn}")
        items[VENDOR_SN_ID] = sn_bytes

    if args.wifi_mac:
        items[VENDOR_WIFI_MAC_ID] = parse_mac(args.wifi_mac)
    if args.lan_mac:
        items[VENDOR_LAN_MAC_ID] = parse_mac(args.lan_mac)
    if args.bt_mac:
        items[VENDOR_BT_MAC_ID] = parse_mac(args.bt_mac)

    # Generate image
    if args.copies == 1:
        image = build_vendor_info(items)
    else:
        image = build_multi_copy_image(items, args.copies)

    # Write output
    with open(args.output, 'wb') as f:
        f.write(image)

    print(f"[OK] vendor_storage image generated: {args.output}")
    if args.sn:
        print(f"     SN:          {args.sn}")
    else:
        print(f"     SN:          (preserved from merge source)")
    if args.wifi_mac:
        print(f"     WiFi MAC:    {args.wifi_mac}")
    if args.lan_mac:
        print(f"     LAN MAC:     {args.lan_mac}")
    if args.bt_mac:
        print(f"     BT MAC:      {args.bt_mac}")
    print(f"     Items:       {len(items)}")
    print(f"     Copies:      {args.copies}")
    print(f"     Image size:  {len(image)} bytes ({len(image)//1024} KB)")
    print(f"     eMMC LBA:    {args.lba} (0x{args.lba:X})")
    print()
    print("Burn command (in Maskrom/Loader mode):")
    print(f"  upgrade_tool db MiniLoaderAll.bin   # if in Maskrom")
    print(f"  upgrade_tool wl {args.lba} {args.output}")
    if args.copies > 1:
        print(f"  (writes {args.copies} copies at LBA {args.lba}-{args.lba + EMMC_VENDOR_PART_SIZE * args.copies - 1})")

    print()
    print("Verify command (after writing):")
    print(f"  upgrade_tool rl {args.lba} 128 /tmp/vs_readback.bin")
    print(f"  python3 {sys.argv[0]} --dump /tmp/vs_readback.bin")


if __name__ == '__main__':
    main()
