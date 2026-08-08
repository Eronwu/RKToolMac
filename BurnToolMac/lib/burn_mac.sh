#!/bin/bash
#
# burn_mac.sh - Rockchip RK3568 burn-mode MAC address writer
#
# Writes WiFi/LAN/BT MAC addresses to eMMC vendor_storage in burn mode
# (Maskrom or Loader mode, no Android boot required).
#
# Since upgrade_tool has NO native MAC commands (only SN/RSN), this script
# uses the read-merge-write approach for both modes:
#
#   1. Read existing vendor_storage from eMMC LBA 7168 (preserve SN + other items)
#   2. Merge new MAC values (gen_vendor_storage.py --merge-from)
#   3. Write back 4 copies via upgrade_tool wl 7168
#
# For Maskrom mode, db is run first to download the loader (device then
# enters Loader mode, where wl is available).
#
# Usage:
#   ./burn_mac.sh --wifi AA:BB:CC:DD:EE:01
#   ./burn_mac.sh --wifi AABBCCDDEE01 --lan AABBCCDDEE02 --bt AABBCCDDEE03
#   ./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --sn 02000001          # write SN too
#   ./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --verify
#   ./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --flash update.img
#   ./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --dry-run
#
# Options:
#   --wifi <MAC>           WiFi MAC address (XX:XX:XX:XX:XX:XX or XXXXXXXXXXXX)
#   --lan <MAC>            LAN (Ethernet) MAC address
#   --bt <MAC>             Bluetooth MAC address
#   --sn <serial>          Also write SN in the same pass (optional)
#   --flash <update.img>   Flash firmware after writing MAC
#   --verify               Read back vendor_storage and display contents
#   --noreset              Don't reset device after flash
#   --dry-run              Show commands without executing
#
# Prerequisites:
#   - Device connected via USB in Maskrom or Loader mode
#   - upgrade_tool in same directory as this script
#   - MiniLoaderAll.bin in same directory (required for Maskrom mode)
#   - gen_vendor_storage.py in same directory
#   - python3 available
#
# Vendor storage IDs:
#   ID=1: SN (serial number, ASCII)
#   ID=2: WiFi MAC (6 bytes binary)
#   ID=3: LAN MAC (6 bytes binary)
#   ID=4: BT MAC  (6 bytes binary)
#
# eMMC location: LBA 7168, 4 copies x 128 sectors (64KB each) = 256KB total
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Support both flat layout (all in same dir) and repo layout (lib/ + bin/)
if [[ -f "${SCRIPT_DIR}/upgrade_tool" ]]; then
    UPGRADE_TOOL="${SCRIPT_DIR}/upgrade_tool"
    LOADER="${SCRIPT_DIR}/MiniLoaderAll.bin"
    GEN_VS="${SCRIPT_DIR}/gen_vendor_storage.py"
else
    TOOL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
    UPGRADE_TOOL="${TOOL_DIR}/bin/upgrade_tool"
    LOADER="${TOOL_DIR}/bin/MiniLoaderAll.bin"
    GEN_VS="${SCRIPT_DIR}/gen_vendor_storage.py"
fi
PYTHON3="${PYTHON3:-python3}"

# vendor_storage eMMC location (from kernel sdmmc_vendor_storage.c)
VENDOR_LBA=7168
VENDOR_SECTORS_PER_COPY=128
VENDOR_COPIES=4
VENDOR_TOTAL_SECTORS=$((VENDOR_SECTORS_PER_COPY * VENDOR_COPIES))  # 512

# Temp files
TMP_DIR=""
cleanup() {
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# Args
WIFI_MAC=""
LAN_MAC=""
BT_MAC=""
SN=""
FLASH_IMAGE=""
NORESET=0
DRY_RUN=0
VERIFY=0

# --- Color output ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
step()  { echo -e "${CYAN}[STEP]${NC} $*"; }

# --- Validate MAC address format ---
validate_mac() {
    local mac="$1"
    local clean="${mac//:/}"
    clean="${clean//-/}"
    clean="${clean// /}"
    if [[ ${#clean} -ne 12 ]]; then
        error "Invalid MAC address: $mac (expected 12 hex digits, got ${#clean})"
        exit 1
    fi
    if [[ ! "$clean" =~ ^[0-9A-Fa-f]{12}$ ]]; then
        error "Invalid MAC address: $mac (non-hex characters)"
        exit 1
    fi
    # Check for all-zeros or all-FF (likely mistakes)
    if [[ "$clean" == "000000000000" ]]; then
        error "MAC address is all zeros: $mac"
        exit 1
    fi
    if [[ "$clean" == "FFFFFFFFFFFF" ]]; then
        warn "MAC address is all FF (broadcast): $mac"
    fi
    # Normalized form: XX:XX:XX:XX:XX:XX
    echo "$(echo "$clean" | sed 's/../&:/g; s/:$//')" | tr 'a-f' 'A-F'
}

# --- Parse arguments ---
while [[ $# -gt 0 ]]; do
    case $1 in
        --wifi)
            WIFI_MAC="$2"
            shift 2
            ;;
        --lan)
            LAN_MAC="$2"
            shift 2
            ;;
        --bt)
            BT_MAC="$2"
            shift 2
            ;;
        --sn)
            SN="$2"
            shift 2
            ;;
        --flash)
            FLASH_IMAGE="$2"
            shift 2
            ;;
        --noreset)
            NORESET=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --verify)
            VERIFY=1
            shift
            ;;
        -h|--help)
            head -55 "$0" | tail -n +2
            exit 0
            ;;
        *)
            error "Unknown option: $1"
            exit 1
            ;;
    esac
done

# --- Validate at least one MAC is specified ---
if [[ -z "$WIFI_MAC" && -z "$LAN_MAC" && -z "$BT_MAC" ]]; then
    echo "Kaiboer Burn-Mode MAC Writer (RK3568)"
    echo ""
    echo "Usage: $0 --wifi <MAC> [--lan <MAC>] [--bt <MAC>] [options]"
    echo ""
    echo "Options:"
    echo "  --wifi <MAC>           WiFi MAC address"
    echo "  --lan <MAC>            LAN (Ethernet) MAC address"
    echo "  --bt <MAC>             Bluetooth MAC address"
    echo "  --sn <serial>          Also write SN in the same pass"
    echo "  --flash <update.img>   Flash firmware after writing"
    echo "  --verify               Read back and display contents"
    echo "  --noreset              Don't reset device after flash"
    echo "  --dry-run              Show commands without executing"
    echo ""
    echo "MAC format: XX:XX:XX:XX:XX:XX or XXXXXXXXXXXX"
    echo ""
    echo "Examples:"
    echo "  $0 --wifi AA:BB:CC:DD:EE:01"
    echo "  $0 --wifi AA:BB:CC:DD:EE:01 --lan AA:BB:CC:DD:EE:02 --bt AA:BB:CC:DD:EE:03"
    echo "  $0 --wifi AA:BB:CC:DD:EE:01 --sn 02000001 --verify"
    exit 1
fi

# --- Validate MAC formats and normalize ---
if [[ -n "$WIFI_MAC" ]]; then
    WIFI_MAC=$(validate_mac "$WIFI_MAC") || exit 1
fi
if [[ -n "$LAN_MAC" ]]; then
    LAN_MAC=$(validate_mac "$LAN_MAC") || exit 1
fi
if [[ -n "$BT_MAC" ]]; then
    BT_MAC=$(validate_mac "$BT_MAC") || exit 1
fi

# --- Check tools ---
if [[ ! -f "$UPGRADE_TOOL" ]]; then
    error "upgrade_tool not found at: $UPGRADE_TOOL"
    exit 1
fi
if [[ ! -x "$UPGRADE_TOOL" ]]; then
    chmod +x "$UPGRADE_TOOL"
fi
if [[ ! -f "$GEN_VS" ]]; then
    error "gen_vendor_storage.py not found at: $GEN_VS"
    exit 1
fi

# --- Summary ---
echo "============================================"
echo "  Kaiboer Burn-Mode MAC Writer (RK3568)"
echo "============================================"
[[ -n "$WIFI_MAC" ]] && echo "  WiFi MAC: $WIFI_MAC"
[[ -n "$LAN_MAC" ]]  && echo "  LAN MAC:  $LAN_MAC"
[[ -n "$BT_MAC" ]]   && echo "  BT MAC:   $BT_MAC"
[[ -n "$SN" ]]       && echo "  SN:       $SN"
[[ -n "$FLASH_IMAGE" ]] && echo "  Flash:    $FLASH_IMAGE"
[[ $VERIFY -eq 1 ]]     && echo "  Verify:   yes"
echo "  Tool:     $UPGRADE_TOOL"
echo "============================================"
echo ""

# --- Check for device ---
step "Checking for connected devices..."
if [[ $DRY_RUN -eq 0 ]]; then
    DEVICE_LIST=$("$UPGRADE_TOOL" ld 2>&1) || true
    echo "$DEVICE_LIST"

    if echo "$DEVICE_LIST" | grep -qi "No found"; then
        error "No Rockchip USB device found."
        error "  Maskrom: hold recovery button, connect USB, press power"
        error "  Loader:  if already in Loader mode, just connect USB"
        exit 1
    fi
else
    DEVICE_LIST="DevNo=1 Mode=Loader"
fi

TMP_DIR=$(mktemp -d /tmp/burn_mac.XXXXXX)
VS_EXISTING="${TMP_DIR}/vs_existing.bin"
VS_NEW="${TMP_DIR}/vs_new.img"
VS_READBACK="${TMP_DIR}/vs_readback.bin"

# --- Determine mode ---
if echo "$DEVICE_LIST" | grep -qi "Maskrom"; then
    DEVICE_MODE="Maskrom"
    info "Device in Maskrom mode"

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL db $LOADER"
    else
        if [[ ! -f "$LOADER" ]]; then
            error "MiniLoaderAll.bin not found at: $LOADER"
            error "Required for Maskrom mode."
            exit 1
        fi

        step "Downloading boot (db) to enter Loader mode..."
        "$UPGRADE_TOOL" db "$LOADER"
        sleep 2

        # Re-detect device (should now be in Loader mode)
        DEVICE_LIST=$("$UPGRADE_TOOL" ld 2>&1) || true
        echo "$DEVICE_LIST"
        if ! echo "$DEVICE_LIST" | grep -qi "Loader"; then
            warn "Device not in Loader mode after db. Proceeding anyway..."
        fi
    fi
else
    DEVICE_MODE="Loader"
    info "Device in Loader mode"
fi

# --- Build gen_vendor_storage.py args ---
GEN_ARGS=()
[[ -n "$WIFI_MAC" ]] && GEN_ARGS+=(--wifi-mac "$WIFI_MAC")
[[ -n "$LAN_MAC" ]]  && GEN_ARGS+=(--lan-mac "$LAN_MAC")
[[ -n "$BT_MAC" ]]   && GEN_ARGS+=(--bt-mac "$BT_MAC")
[[ -n "$SN" ]]       && GEN_ARGS+=(--sn "$SN")

if [[ $DRY_RUN -eq 1 ]]; then
    echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_SECTORS_PER_COPY $VS_EXISTING"
    echo "[DRY-RUN] $PYTHON3 $GEN_VS ${GEN_ARGS[*]} --merge-from $VS_EXISTING -o $VS_NEW --copies $VENDOR_COPIES"
    echo "[DRY-RUN] $UPGRADE_TOOL wl $VENDOR_LBA $VS_NEW"
    if [[ $VERIFY -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_SECTORS_PER_COPY $VS_READBACK"
        echo "[DRY-RUN] $PYTHON3 $GEN_VS --dump $VS_READBACK"
    fi
else
    # Step 1: Read existing vendor_storage (1 copy = 128 sectors = 64KB)
    step "Reading existing vendor_storage from LBA $VENDOR_LBA..."
    if "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$VS_EXISTING" 2>&1; then
        info "Read existing vendor_storage OK"
        # Dump what we found
        "$PYTHON3" "$GEN_VS" --dump "$VS_EXISTING" 2>/dev/null || warn "(no valid existing data)"
    else
        warn "Failed to read existing vendor_storage — will write fresh (no merge)"
        touch "$VS_EXISTING"
    fi

    echo ""

    # Step 2: Generate new vendor_storage image with MAC merged
    step "Generating vendor_storage image with MAC values..."
    "$PYTHON3" "$GEN_VS" "${GEN_ARGS[@]}" \
        --merge-from "$VS_EXISTING" \
        -o "$VS_NEW" --copies "$VENDOR_COPIES"
    info "Image generated: $(wc -c < "$VS_NEW") bytes"

    echo ""

    # Step 3: Write to eMMC at LBA 7168 (4 copies = 512 sectors = 256KB)
    step "Writing vendor_storage to LBA $VENDOR_LBA ($VENDOR_TOTAL_SECTORS sectors, $VENDOR_COPIES copies)..."
    if ! "$UPGRADE_TOOL" wl "$VENDOR_LBA" "$VS_NEW"; then
        error "Failed to write vendor_storage"
        exit 1
    fi
    info "vendor_storage written successfully!"

    # Step 4: Verify by reading back and dumping
    if [[ $VERIFY -eq 1 ]]; then
        echo ""
        step "Verifying by reading back..."
        "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$VS_READBACK" 2>&1 || true
        if [[ -f "$VS_READBACK" ]]; then
            "$PYTHON3" "$GEN_VS" --dump "$VS_READBACK"
        else
            warn "Could not read back for verification."
        fi
    fi
fi

echo ""

# --- Optional: flash firmware ---
if [[ -n "$FLASH_IMAGE" ]]; then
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
else
    if [[ $NORESET -eq 0 ]] && [[ $DRY_RUN -eq 0 ]]; then
        info "To reboot device: $UPGRADE_TOOL rd 0"
    fi
fi

echo ""
info "=== Done ==="
echo "  Mode:     $DEVICE_MODE"
echo "  Method:   read-merge-write (gen_vendor_storage.py + wl $VENDOR_LBA)"
if [[ -n "$WIFI_MAC" ]]; then echo "  WiFi MAC: $WIFI_MAC"; fi
if [[ -n "$LAN_MAC" ]];  then echo "  LAN MAC:  $LAN_MAC"; fi
if [[ -n "$BT_MAC" ]];   then echo "  BT MAC:   $BT_MAC"; fi
if [[ -n "$SN" ]];       then echo "  SN:       $SN"; fi
echo "  Existing items preserved via merge"
