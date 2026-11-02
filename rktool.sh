#!/bin/bash
#
# rktool.sh - Unified Rockchip SN/MAC Writer for macOS
# Version 2.0
#
# Auto-detects device mode and routes to the appropriate writer:
#
#   Burn mode (Maskrom/Loader):  Uses upgrade_tool + gen_vendor_storage.py
#     - Writes SN + MAC to eMMC vendor_storage (LBA 7168) in one pass
#     - No Android boot required; ideal for production line & unbricking
#
#   ADB mode (Android booted):   Pushes rk_write_tool to device and executes
#     - Writes SN + MAC via /dev/vendor_storage ioctl
#     - Automatically verifies write by reading back via VENDOR_READ_IO
#     - Reads both hardware vendor storage and running OS boot properties
#     - Requires root (adb root or su)
#
# Usage:
#   ./rktool.sh --sn 02000001                                    # Write SN only
#   ./rktool.sh --sn 02000001 --wifi AA:BB:CC:DD:EE:01            # SN + WiFi MAC
#   ./rktool.sh --wifi ... --lan ... --bt ...                     # MAC only
#   ./rktool.sh --sn 02000001 --wifi ... --verify                 # Write + verify
#   ./rktool.sh --read                                           # Read & display current values
#   ./rktool.sh --backup                                         # Backup vendor storage
#   ./rktool.sh --sn 02000001 --reboot                           # Write + reboot
#   ./rktool.sh --sn 02000001 --flash update.img                  # Write + flash firmware
#   ./rktool.sh --sn 02000001 --dry-run                           # Preview only
#
# Options:
#   --sn <serial>          Write serial number
#   --wifi <MAC>           Write WiFi MAC address
#   --lan <MAC>            Write LAN (Ethernet) MAC address
#   --bt <MAC>             Write Bluetooth MAC address
#   --read                 Read and display current vendor_storage contents
#   --backup               Backup vendor storage to backups/ directory
#   --verify               Read back after writing to verify
#   --no-verify            Skip verification after write
#   --reboot               Reboot device after writing
#   --flash <update.img>   Flash firmware image after writing (burn mode only)
#   --noreset              Don't reset device after flash
#   --dry-run              Show commands without executing
#   -h, --help             Show this help
#
# Vendor storage IDs:
#   ID=1: SN (serial number, ASCII)
#   ID=2: WiFi MAC (6 bytes binary)
#   ID=3: LAN MAC (6 bytes binary)
#   ID=4: BT MAC  (6 bytes binary)
#

set -euo pipefail

# --- Paths ---
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
BURN_DIR="${REPO_DIR}/BurnToolMac"
ADB_DIR="${REPO_DIR}/WriteToolMac"
UPGRADE_TOOL="${BURN_DIR}/bin/upgrade_tool"
LOADER="${BURN_DIR}/bin/MiniLoaderAll.bin"
GEN_VS="${BURN_DIR}/lib/gen_vendor_storage.py"
ADB_TOOL_SRC="${ADB_DIR}/bin/rk_write_tool"
ADB_TOOL_REMOTE="/data/local/tmp/rk_write_tool"
BACKUP_DIR="${REPO_DIR}/backups"
PYTHON3="${PYTHON3:-python3}"

# vendor_storage eMMC location (from kernel sdmmc_vendor_storage.c)
VENDOR_LBA=7168
VENDOR_SECTORS_PER_COPY=128
VENDOR_COPIES=4
VENDOR_TOTAL_SECTORS=$((VENDOR_SECTORS_PER_COPY * VENDOR_COPIES))

# --- Color output ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
step()  { echo -e "${CYAN}[STEP]${NC} $*"; }

# --- Temp files ---
TMP_DIR=""
cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# --- Arguments ---
SN=""
WIFI_MAC=""
LAN_MAC=""
BT_MAC=""
DO_READ=0
DO_BACKUP=0
VERIFY=0
NO_VERIFY=0
REBOOT=0
FLASH_IMAGE=""
NORESET=0
DRY_RUN=0

# --- MAC validation ---
validate_mac() {
    local mac="$1"
    local clean="${mac//:/}"
    clean="${clean//-/}"
    clean="${clean// /}"
    if [[ ${#clean} -ne 12 ]]; then
        error "Invalid MAC: $mac (expected 12 hex digits, got ${#clean})"
        exit 1
    fi
    if [[ ! "$clean" =~ ^[0-9A-Fa-f]{12}$ ]]; then
        error "Invalid MAC: $mac (non-hex characters)"
        exit 1
    fi
    if [[ "$clean" == "000000000000" ]]; then
        error "MAC is all zeros: $mac"
        exit 1
    fi
    # Normalize to XX:XX:XX:XX:XX:XX uppercase
    echo "$(echo "$clean" | sed 's/../&:/g; s/:$//')" | tr 'a-f' 'A-F'
}

# --- Parse arguments ---
while [[ $# -gt 0 ]]; do
    case $1 in
        --sn)        SN="$2";          shift 2 ;;
        --wifi)      WIFI_MAC="$2";    shift 2 ;;
        --lan)       LAN_MAC="$2";     shift 2 ;;
        --bt)        BT_MAC="$2";      shift 2 ;;
        --read)      DO_READ=1;        shift   ;;
        --backup)    DO_BACKUP=1;      shift   ;;
        --verify)    VERIFY=1;         shift   ;;
        --no-verify) NO_VERIFY=1;      shift   ;;
        --reboot)    REBOOT=1;         shift   ;;
        --flash)     FLASH_IMAGE="$2"; shift 2 ;;
        --noreset)   NORESET=1;        shift   ;;
        --dry-run)   DRY_RUN=1;        shift   ;;
        -h|--help)   head -48 "$0" | tail -n +2; exit 0 ;;
        *)           error "Unknown option: $1"; exit 1 ;;
    esac
done

# --- Validate args ---
if [[ $DO_READ -eq 0 && $DO_BACKUP -eq 0 && -z "$SN" && -z "$WIFI_MAC" && -z "$LAN_MAC" && -z "$BT_MAC" && -z "$FLASH_IMAGE" ]]; then
    echo -e "${BOLD}rktool.sh${NC} — Unified Rockchip SN/MAC Writer v2.0"
    echo ""
    echo "Usage: $0 [options]"
    echo ""
    echo "Write:"
    echo "  --sn <serial>          Serial number"
    echo "  --wifi <MAC>           WiFi MAC (XX:XX:XX:XX:XX:XX)"
    echo "  --lan <MAC>            LAN MAC"
    echo "  --bt <MAC>             BT MAC"
    echo ""
    echo "Actions:"
    echo "  --read                 Read & display current values"
    echo "  --backup               Backup vendor storage"
    echo "  --verify               Read back after write to verify"
    echo "  --no-verify            Skip verification after write"
    echo "  --reboot               Reboot device after write"
    echo "  --flash <update.img>   Flash firmware after write (burn mode)"
    echo ""
    echo "Other:"
    echo "  --noreset              Don't reset after flash"
    echo "  --dry-run              Preview without executing"
    echo "  -h, --help             This help"
    echo ""
    echo "Examples:"
    echo "  $0 --sn 02000001 --wifi AA:BB:CC:DD:EE:01 --verify"
    echo "  $0 --read"
    echo "  $0 --backup"
    echo "  $0 --sn 02000001 --flash update.img --reboot"
    exit 1
fi

# Normalize MACs
if [[ -n "$WIFI_MAC" ]]; then WIFI_MAC=$(validate_mac "$WIFI_MAC") || exit 1; fi
if [[ -n "$LAN_MAC" ]];  then LAN_MAC=$(validate_mac "$LAN_MAC")  || exit 1; fi
if [[ -n "$BT_MAC" ]];   then BT_MAC=$(validate_mac "$BT_MAC")   || exit 1; fi

# ================================================================
# Device detection
# ================================================================
detect_mode() {
    # Try burn mode first (upgrade_tool)
    if [[ -x "$UPGRADE_TOOL" ]]; then
        local result
        result=$("$UPGRADE_TOOL" ld 2>&1) || true
        if echo "$result" | grep -qiE "Mode=(Maskrom|Loader)"; then
            if echo "$result" | grep -qi "Maskrom"; then
                DEVICE_MODE="Maskrom"
            else
                DEVICE_MODE="Loader"
            fi
            DEVICE_INFO="$result"
            return 0
        fi
    fi

    # Try ADB mode
    if command -v adb &>/dev/null; then
        local adb_result
        adb_result=$(adb devices 2>&1) || true
        if echo "$adb_result" | grep -qE "^\S+\s+device\s*$"; then
            DEVICE_MODE="ADB"
            DEVICE_INFO="$adb_result"
            return 0
        fi
    fi

    DEVICE_MODE="NONE"
    return 1
}

# ================================================================
# BURN MODE: read-merge-write via upgrade_tool wl
# ================================================================
burn_read() {
    step "Reading vendor_storage from eMMC (LBA $VENDOR_LBA)..."
    local vs_file="${TMP_DIR}/vs_read.bin"

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_SECTORS_PER_COPY $vs_file"
        echo "[DRY-RUN] $PYTHON3 $GEN_VS --dump $vs_file"
        return
    fi

    if ! "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$vs_file" 2>&1; then
        error "Failed to read vendor_storage"
        return 1
    fi

    if [[ -f "$vs_file" ]]; then
        "$PYTHON3" "$GEN_VS" --dump "$vs_file"
    else
        warn "No readback file produced."
    fi
}

burn_backup() {
    mkdir -p "$BACKUP_DIR"
    local ts
    ts=$(date +"%Y%m%d_%H%M%S")
    local backup_file="${BACKUP_DIR}/vendor_storage_burn_${ts}.bin"
    step "Backing up vendor_storage (512 sectors = 256KB) to $backup_file..."

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_TOTAL_SECTORS $backup_file"
        return
    fi

    if "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_TOTAL_SECTORS" "$backup_file" 2>&1; then
        local sz
        sz=$(wc -c < "$backup_file" | tr -d ' ')
        info "Backup saved: $backup_file ($sz bytes)"
        "$PYTHON3" "$GEN_VS" --dump "$backup_file" 2>/dev/null || true
    else
        error "Failed to create vendor_storage backup via upgrade_tool"
        return 1
    fi
}

burn_write() {
    mkdir -p "$BACKUP_DIR"

    # If Maskrom, download boot first to enter Loader mode
    if [[ "$DEVICE_MODE" == "Maskrom" ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] $UPGRADE_TOOL db $LOADER"
        else
            if [[ ! -f "$LOADER" ]]; then
                error "MiniLoaderAll.bin not found: $LOADER"
                exit 1
            fi
            step "Downloading boot (db) to enter Loader mode..."
            "$UPGRADE_TOOL" db "$LOADER"
            sleep 2
            # Re-detect
            local recheck
            recheck=$("$UPGRADE_TOOL" ld 2>&1) || true
            echo "$recheck"
            if echo "$recheck" | grep -qi "Loader"; then
                info "Device now in Loader mode."
            else
                warn "Device not in Loader mode after db. Proceeding anyway..."
            fi
        fi
    fi

    local vs_existing="${TMP_DIR}/vs_existing.bin"
    local vs_new="${TMP_DIR}/vs_new.img"

    # Build gen_vendor_storage.py args
    local gen_args=()
    [[ -n "$SN" ]]       && gen_args+=(--sn "$SN")
    [[ -n "$WIFI_MAC" ]] && gen_args+=(--wifi-mac "$WIFI_MAC")
    [[ -n "$LAN_MAC" ]]  && gen_args+=(--lan-mac "$LAN_MAC")
    [[ -n "$BT_MAC" ]]   && gen_args+=(--bt-mac "$BT_MAC")

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_SECTORS_PER_COPY $vs_existing"
        echo "[DRY-RUN] $PYTHON3 $GEN_VS ${gen_args[*]} --merge-from $vs_existing -o $vs_new --copies $VENDOR_COPIES"
        echo "[DRY-RUN] $UPGRADE_TOOL wl $VENDOR_LBA $vs_new"
        return
    fi

    # Step 1: Read existing vendor_storage & backup
    step "Reading existing vendor_storage from LBA $VENDOR_LBA..."
    if "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$vs_existing" 2>&1; then
        info "Read existing vendor_storage OK"
        "$PYTHON3" "$GEN_VS" --dump "$vs_existing" 2>/dev/null || warn "(no valid existing data, starting fresh)"
        # Auto-backup
        local ts
        ts=$(date +"%Y%m%d_%H%M%S")
        cp "$vs_existing" "${BACKUP_DIR}/vendor_before_write_${ts}.bin"
        info "Auto-saved backup to ${BACKUP_DIR}/vendor_before_write_${ts}.bin"
    else
        warn "Failed to read existing — will write fresh (no merge)"
        touch "$vs_existing"
    fi
    echo ""

    # Step 2: Generate merged image
    step "Generating vendor_storage image..."
    "$PYTHON3" "$GEN_VS" "${gen_args[@]}" \
        --merge-from "$vs_existing" \
        -o "$vs_new" --copies "$VENDOR_COPIES"
    info "Image: $(wc -c < "$vs_new") bytes"
    echo ""

    # Step 3: Write to eMMC
    step "Writing vendor_storage to LBA $VENDOR_LBA ($VENDOR_TOTAL_SECTORS sectors, $VENDOR_COPIES copies)..."
    if ! "$UPGRADE_TOOL" wl "$VENDOR_LBA" "$vs_new"; then
        error "Failed to write vendor_storage"
        exit 1
    fi
    info "vendor_storage written successfully!"
    echo ""

    # Step 4: Verify
    if [[ $VERIFY -eq 1 ]]; then
        step "Verifying by reading back..."
        local vs_rb="${TMP_DIR}/vs_readback.bin"
        "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$vs_rb" 2>&1 || true
        if [[ -f "$vs_rb" ]]; then
            "$PYTHON3" "$GEN_VS" --dump "$vs_rb"
        else
            warn "Could not read back for verification."
        fi
    fi
}

# ================================================================
# ADB MODE: push rk_write_tool and execute on device
# ================================================================
adb_push_tool() {
    if [[ ! -f "$ADB_TOOL_SRC" ]]; then
        error "rk_write_tool not found: $ADB_TOOL_SRC"
        exit 1
    fi

    # Check if tool on device matches local hash
    local need_push=1
    local local_hash remote_hash
    local_hash=$(shasum -a 256 "$ADB_TOOL_SRC" 2>/dev/null | awk '{print $1}')
    remote_hash=$(adb shell "sha256sum $ADB_TOOL_REMOTE 2>/dev/null" | awk '{print $1}')

    if [[ -n "$local_hash" && "$local_hash" == "$remote_hash" ]]; then
        need_push=0
    fi

    if [[ $need_push -eq 0 ]]; then
        info "rk_write_tool on device is up to date."
        return 0
    fi

    step "Pushing rk_write_tool (v2.0) to device..."
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] adb push $ADB_TOOL_SRC $ADB_TOOL_REMOTE"
        echo "[DRY-RUN] adb shell chmod +x $ADB_TOOL_REMOTE"
        return
    fi

    adb push "$ADB_TOOL_SRC" "$ADB_TOOL_REMOTE" 2>&1
    adb shell "chmod +x $ADB_TOOL_REMOTE" 2>&1
    info "rk_write_tool pushed successfully."
}

adb_get_root() {
    # Try adb root first (userdebug builds)
    local r
    r=$(adb root 2>&1) || true
    if echo "$r" | grep -qiE "restarting|already running"; then
        info "adb root: OK"
        sleep 2
        adb wait-for-device 2>/dev/null || true
        return 0
    fi
    # Try su
    r=$(adb shell "su -c id" 2>&1) || true
    if echo "$r" | grep -q "uid=0"; then
        info "Root via su: OK"
        return 0
    fi
    warn "Could not get root. Write may fail."
    return 1
}

adb_read() {
    step "Reading hardware vendor storage (/dev/vendor_storage)..."
    adb_push_tool
    local has_su=""
    local r
    r=$(adb root 2>&1) || true
    if echo "$r" | grep -qiE "restarting|already running"; then
        sleep 2
        adb wait-for-device 2>/dev/null || true
    else
        r=$(adb shell "su -c id" 2>&1) || true
        if echo "$r" | grep -q "uid=0"; then
            has_su="su -c"
        fi
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE read all"
        echo "[DRY-RUN] adb shell getprop ro.serialno"
        return
    fi

    # 1. Read directly from NV-storage hardware driver
    if [[ -n "$has_su" ]]; then
        adb shell "su -c '$ADB_TOOL_REMOTE read all'" 2>&1 || true
    else
        adb shell "$ADB_TOOL_REMOTE read all" 2>&1 || true
    fi

    echo ""
    step "Current Android OS Boot Properties (Active in memory):"
    local sn_val boot_sn wifi_val lan_val bt_val
    sn_val=$(adb shell getprop ro.serialno 2>/dev/null | tr -d '\r\n') || true
    boot_sn=$(adb shell getprop ro.boot.serialno 2>/dev/null | tr -d '\r\n') || true
    wifi_val=$(adb shell "cat /sys/class/net/wlan0/address 2>/dev/null || cat /sys/class/net/wifi0/address 2>/dev/null" 2>/dev/null | tr -d '\r\n') || true
    lan_val=$(adb shell "cat /sys/class/net/eth0/address 2>/dev/null" 2>/dev/null | tr -d '\r\n') || true
    bt_val=$(adb shell "settings get secure bluetooth_address 2>/dev/null" 2>/dev/null | tr -d '\r\n') || true

    echo -e "  ${BOLD}ro.serialno${NC}       ${sn_val:-<empty>}"
    [[ -n "$boot_sn" ]] && echo -e "  ${BOLD}ro.boot.serialno${NC}  ${boot_sn}"
    echo -e "  ${BOLD}WiFi (wlan0)${NC}      ${wifi_val:-<not found>}"
    echo -e "  ${BOLD}LAN (eth0)${NC}        ${lan_val:-<not found>}"
    echo -e "  ${BOLD}BT (settings)${NC}     ${bt_val:-<not found>}"

    if [[ $VERIFY -eq 1 ]]; then
        echo ""
        info "Tip: Hardware vendor storage is updated! Android OS boot properties (ro.serialno) take effect upon reboot."
    fi
}

adb_backup() {
    mkdir -p "$BACKUP_DIR"
    local ts
    ts=$(date +"%Y%m%d_%H%M%S")
    local backup_file="${BACKUP_DIR}/vendor_storage_adb_${ts}.txt"
    step "Backing up vendor_storage to $backup_file..."

    adb_push_tool
    local has_su=""
    local r
    r=$(adb root 2>&1) || true
    if echo "$r" | grep -qiE "restarting|already running"; then
        sleep 2
        adb wait-for-device 2>/dev/null || true
    else
        r=$(adb shell "su -c id" 2>&1) || true
        if echo "$r" | grep -q "uid=0"; then
            has_su="su -c"
        fi
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE read all > $backup_file"
        return
    fi

    if [[ -n "$has_su" ]]; then
        adb shell "su -c '$ADB_TOOL_REMOTE read all'" > "$backup_file" 2>&1
    else
        adb shell "$ADB_TOOL_REMOTE read all" > "$backup_file" 2>&1
    fi

    info "Backup saved: $backup_file"
    cat "$backup_file"
}

adb_write() {
    adb_push_tool
    echo ""

    local has_su=""

    # Determine root access method
    if [[ $DRY_RUN -eq 0 ]]; then
        local r
        r=$(adb root 2>&1) || true
        if echo "$r" | grep -qiE "restarting|already running"; then
            info "adb root: OK"
            sleep 2
            adb wait-for-device 2>/dev/null || true
        else
            r=$(adb shell "su -c id" 2>&1) || true
            if echo "$r" | grep -q "uid=0"; then
                info "Root via su: OK"
                has_su="su -c"
            else
                warn "No root access. Write may fail."
            fi
        fi
    fi

    # Safety check on SN prefix change (affects U-Boot DTB selection)
    if [[ -n "$SN" && $DRY_RUN -eq 0 ]]; then
        local current_sn
        current_sn=$(adb shell getprop ro.serialno 2>/dev/null | tr -d '\r\n') || true
        if [[ -n "$current_sn" && ${#current_sn} -ge 4 && ${#SN} -ge 4 ]]; then
            local old_prefix="${current_sn:0:4}"
            local new_prefix="${SN:0:4}"
            if [[ "$old_prefix" != "$new_prefix" ]]; then
                warn "Notice: Serial number prefix is changing from '$old_prefix' to '$new_prefix'!"
                warn "Rockchip U-Boot selects device tree (DTB) based on the first 4 characters of the SN."
                warn "Please ensure your device's U-Boot image contains the mapping for '$new_prefix' to avoid boot failure."
            fi
        fi
    fi

    local verify_flag=""
    if [[ $NO_VERIFY -eq 1 ]]; then
        verify_flag="--no-verify"
    fi

    # Write each value
    if [[ -n "$SN" ]]; then
        step "Writing SN '$SN'..."
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE sn \"$SN\" $verify_flag"
        else
            if [[ -n "$has_su" ]]; then
                adb shell "su -c '$ADB_TOOL_REMOTE sn \"$SN\" $verify_flag'" 2>&1
            else
                adb shell "$ADB_TOOL_REMOTE sn \"$SN\" $verify_flag" 2>&1
            fi
            info "SN write command finished."
        fi
    fi

    if [[ -n "$WIFI_MAC" ]]; then
        step "Writing WiFi MAC '$WIFI_MAC'..."
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE wifi \"$WIFI_MAC\" $verify_flag"
        else
            if [[ -n "$has_su" ]]; then
                adb shell "su -c '$ADB_TOOL_REMOTE wifi \"$WIFI_MAC\" $verify_flag'" 2>&1
            else
                adb shell "$ADB_TOOL_REMOTE wifi \"$WIFI_MAC\" $verify_flag" 2>&1
            fi
            info "WiFi MAC write command finished."
        fi
    fi

    if [[ -n "$LAN_MAC" ]]; then
        step "Writing LAN MAC '$LAN_MAC'..."
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE lan \"$LAN_MAC\" $verify_flag"
        else
            if [[ -n "$has_su" ]]; then
                adb shell "su -c '$ADB_TOOL_REMOTE lan \"$LAN_MAC\" $verify_flag'" 2>&1
            else
                adb shell "$ADB_TOOL_REMOTE lan \"$LAN_MAC\" $verify_flag" 2>&1
            fi
            info "LAN MAC write command finished."
        fi
    fi

    if [[ -n "$BT_MAC" ]]; then
        step "Writing BT MAC '$BT_MAC'..."
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] adb shell $has_su $ADB_TOOL_REMOTE bt \"$BT_MAC\" $verify_flag"
        else
            if [[ -n "$has_su" ]]; then
                adb shell "su -c '$ADB_TOOL_REMOTE bt \"$BT_MAC\" $verify_flag'" 2>&1
            else
                adb shell "$ADB_TOOL_REMOTE bt \"$BT_MAC\" $verify_flag" 2>&1
            fi
            info "BT MAC write command finished."
        fi
    fi

    # Additional user verification display
    if [[ $VERIFY -eq 1 ]]; then
        echo ""
        step "Verifying (reading back all status)..."
        adb_read
    fi
}

# ================================================================
# Main
# ================================================================
TMP_DIR=$(mktemp -d /tmp/rktool.XXXXXX)

# --- Print summary ---
echo -e "${BOLD}========================================${NC}"
echo -e "${BOLD}  rktool v2.0 — Rockchip SN/MAC Writer${NC}"
echo -e "${BOLD}========================================${NC}"
if [[ $DO_READ -eq 0 && $DO_BACKUP -eq 0 ]]; then
    [[ -n "$SN" ]]       && echo "  SN:       $SN"
    [[ -n "$WIFI_MAC" ]] && echo "  WiFi MAC: $WIFI_MAC"
    [[ -n "$LAN_MAC" ]]  && echo "  LAN MAC:  $LAN_MAC"
    [[ -n "$BT_MAC" ]]   && echo "  BT MAC:   $BT_MAC"
    [[ $VERIFY -eq 1 ]]  && echo "  Verify:   yes"
    [[ $REBOOT -eq 1 ]]  && echo "  Reboot:   yes"
    [[ -n "$FLASH_IMAGE" ]] && echo "  Flash:    $FLASH_IMAGE"
fi
[[ $DRY_RUN -eq 1 ]] && echo "  Dry-run:  yes"
echo ""

# --- Detect device mode ---
step "Detecting device mode..."
DEVICE_MODE=""
DEVICE_INFO=""

if ! detect_mode; then
    error "No device detected."
    error "  Burn mode: connect device in Maskrom/Loader mode via USB"
    error "  ADB mode:  connect device with Android booted, USB debugging on"
    exit 1
fi

echo "$DEVICE_INFO"

case "$DEVICE_MODE" in
    Maskrom)
        echo -e "  ${BOLD}Mode: Burn (Maskrom)${NC} — will db then wl"
        ;;
    Loader)
        echo -e "  ${BOLD}Mode: Burn (Loader)${NC} — direct wl"
        ;;
    ADB)
        echo -e "  ${BOLD}Mode: ADB (Android booted)${NC} — push rk_write_tool"
        ;;
esac
echo ""

# --- Route to appropriate handler ---
if [[ $DO_BACKUP -eq 1 ]]; then
    case "$DEVICE_MODE" in
        Maskrom|Loader)
            burn_backup
            ;;
        ADB)
            adb_backup
            ;;
    esac
    echo ""
    info "=== Backup complete ==="
    exit 0
fi

if [[ $DO_READ -eq 1 ]]; then
    case "$DEVICE_MODE" in
        Maskrom|Loader)
            burn_read
            ;;
        ADB)
            adb_read
            ;;
    esac
    echo ""
    info "=== Read complete ==="
    exit 0
fi

case "$DEVICE_MODE" in
    Maskrom|Loader)
        burn_write
        ;;
    ADB)
        adb_write
        ;;
esac

echo ""

# --- Flash firmware (burn mode only) ---
if [[ -n "$FLASH_IMAGE" ]]; then
    if [[ "$DEVICE_MODE" == "ADB" ]]; then
        warn "--flash is only available in burn mode. Skipping."
    else
        if [[ ! -f "$FLASH_IMAGE" ]]; then
            error "Firmware image not found: $FLASH_IMAGE"
            exit 1
        fi
        step "Flashing firmware: $FLASH_IMAGE"
        if [[ $DRY_RUN -eq 1 ]]; then
            if [[ $NORESET -eq 1 ]]; then
                echo "[DRY-RUN] $UPGRADE_TOOL uf $FLASH_IMAGE -noreset"
            else
                echo "[DRY-RUN] $UPGRADE_TOOL uf $FLASH_IMAGE"
            fi
        else
            if [[ $NORESET -eq 1 ]]; then
                "$UPGRADE_TOOL" uf "$FLASH_IMAGE" -noreset
            else
                "$UPGRADE_TOOL" uf "$FLASH_IMAGE"
            fi
        fi
        info "Firmware flash complete!"
    fi
fi

# --- Reboot ---
if [[ $REBOOT -eq 1 ]]; then
    step "Rebooting device..."
    if [[ $DRY_RUN -eq 1 ]]; then
        case "$DEVICE_MODE" in
            Maskrom|Loader) echo "[DRY-RUN] $UPGRADE_TOOL rd 0" ;;
            ADB)            echo "[DRY-RUN] adb reboot" ;;
        esac
    else
        case "$DEVICE_MODE" in
            Maskrom|Loader)
                "$UPGRADE_TOOL" rd 0 2>&1 || true
                ;;
            ADB)
                adb reboot 2>&1 || true
                ;;
        esac
    fi
    info "Device rebooting. SN/MAC will take effect after boot."
fi

echo ""
info "=== Done ==="
echo "  Mode:   $DEVICE_MODE"
if [[ "$DEVICE_MODE" == "ADB" ]]; then
    echo "  Method: rk_write_tool via /dev/vendor_storage ioctl"
else
    echo "  Method: read-merge-write via upgrade_tool wl $VENDOR_LBA"
fi
if [[ -n "$SN" ]];       then echo "  SN:     $SN"; fi
if [[ -n "$WIFI_MAC" ]]; then echo "  WiFi:   $WIFI_MAC"; fi
if [[ -n "$LAN_MAC" ]];  then echo "  LAN:    $LAN_MAC"; fi
if [[ -n "$BT_MAC" ]];   then echo "  BT:     $BT_MAC"; fi
if [[ $REBOOT -eq 1 ]]; then
    echo "  Reboot: yes (values take effect after reboot)"
else
    echo "  Reboot: no (run with --reboot or reboot manually)"
fi
