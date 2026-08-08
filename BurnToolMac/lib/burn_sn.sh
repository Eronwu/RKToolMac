#!/bin/bash
#
# burn_sn.sh - Rockchip RK3568 burn-mode serial number writer
#
# Two-path strategy depending on device mode:
#
#   Maskrom mode: db MiniLoaderAll.bin -> SN <serial> -> RSN (verify)
#     - upgrade_tool has native SN/RSN commands that handle vendor_storage
#       format and 4-copy redundancy internally
#     - db downloads a fresh loader that supports vendor request 472
#
#   Loader mode:  rl 7168 (read existing) -> gen_vendor_storage.py (merge SN)
#                 -> wl 7168 (write back 4 copies)
#     - db is NOT supported in Loader mode ("Device did not support this operation")
#     - The IDB loader may not support vendor request 472 (SN write)
#     - wl (write LBA) is a standard loader command that always works
#     - Read-merge-write preserves existing MAC addresses and other items
#
# Usage:
#   ./burn_sn.sh <SN>
#   ./burn_sn.sh 02000001
#   ./burn_sn.sh 02000001 --flash update.img
#   ./burn_sn.sh 02000001 --verify
#   ./burn_sn.sh 02000001 --dry-run
#
# Options:
#   --flash <update.img>   Flash firmware after writing SN
#   --verify               Read back SN after writing to verify
#   --noreset              Don't reset device after flash
#   --dry-run              Show commands without executing
#
# Prerequisites:
#   - Device connected via USB in Maskrom or Loader mode
#   - upgrade_tool in same directory as this script
#   - MiniLoaderAll.bin in same directory (required for Maskrom mode)
#   - gen_vendor_storage.py in same directory (required for Loader mode)
#   - python3 available (required for Loader mode)
#
# SN format (from init_product_model.cpp):
#   Bytes 0-1: Brand code  ("02" = DMP/Kaiboer)
#   Bytes 2-3: Model code  ("00"=K7, "01"=K7Pro, "02"=K8Pro, "03"=K8,
#                            "04"=K9Plus, "05"=K9Pro, "06"=K7Plus, "07"=K7Max,
#                            "10"=70Pro, "11"=AIO70, "12"=K8Plus, "13"=AIO200,
#                            "14"=A60, "15"=A80, "16"=S900, "17"=AIO300)
#   Bytes 4+:  Serial number (alphanumeric, max 60 chars)
#
# Example SNs:
#   02000001 = DMP-K7, #0001
#   02010005 = DMP-K7Pro, #0005
#   02040010 = DMP-K9Plus, #0010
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

# --- Parse arguments ---
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case $1 in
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
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done
set -- "${POSITIONAL[@]}"

if [[ $# -lt 1 ]]; then
    echo "Kaiboer Burn-Mode SN Writer (RK3568)"
    echo ""
    echo "Usage: $0 <SN> [options]"
    echo ""
    echo "Options:"
    echo "  --flash <update.img>   Flash firmware after writing SN"
    echo "  --verify               Read back SN after writing to verify"
    echo "  --noreset              Don't reset device after flash"
    echo "  --dry-run              Show commands without executing"
    echo ""
    echo "SN format: BBMMNNNN (4+ chars, max 60)"
    echo "  BB = brand (02=DMP), MM = model (00=K7, 01=K7Pro, 04=K9Plus...)"
    echo ""
    echo "Examples:"
    echo "  $0 02000001"
    echo "  $0 02000001 --verify"
    echo "  $0 02000001 --flash update.img --verify"
    exit 1
fi

SN="$1"

# --- Validate SN ---
if [[ ${#SN} -lt 4 ]]; then
    error "SN too short (min 4 chars): $SN"
    exit 1
fi
if [[ ${#SN} -gt 60 ]]; then
    error "SN too long (max 60 chars): $SN"
    exit 1
fi
if [[ ! "$SN" =~ ^[A-Za-z0-9]+$ ]]; then
    error "SN must be alphanumeric: $SN"
    exit 1
fi

# --- Check tools ---
if [[ ! -f "$UPGRADE_TOOL" ]]; then
    error "upgrade_tool not found at: $UPGRADE_TOOL"
    exit 1
fi
if [[ ! -x "$UPGRADE_TOOL" ]]; then
    chmod +x "$UPGRADE_TOOL"
fi

# --- Summary ---
echo "============================================"
echo "  Kaiboer Burn-Mode SN Writer (RK3568)"
echo "============================================"
echo "  SN:       $SN"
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

# --- Determine mode and write SN ---
if echo "$DEVICE_LIST" | grep -qi "Maskrom"; then
    # ============================================================
    # Path A: Maskrom mode — use native SN command
    # ============================================================
    DEVICE_MODE="Maskrom"
    info "Device in Maskrom mode — using native SN command"

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL db $LOADER"
        echo "[DRY-RUN] $UPGRADE_TOOL SN $SN"
        [[ $VERIFY -eq 1 ]] && echo "[DRY-RUN] $UPGRADE_TOOL RSN"
    else
        if [[ ! -f "$LOADER" ]]; then
            error "MiniLoaderAll.bin not found at: $LOADER"
            error "Required for Maskrom mode."
            exit 1
        fi

        step "Downloading boot (db)..."
        "$UPGRADE_TOOL" db "$LOADER"
        sleep 1

        step "Writing SN '$SN' via native command..."
        if ! "$UPGRADE_TOOL" SN "$SN"; then
            error "Failed to write SN"
            exit 1
        fi
        info "SN written successfully!"

        if [[ $VERIFY -eq 1 ]]; then
            step "Verifying SN..."
            VERIFY_OUTPUT=$("$UPGRADE_TOOL" RSN 2>&1) || true
            echo "$VERIFY_OUTPUT"
            if echo "$VERIFY_OUTPUT" | grep -q "$SN"; then
                info "SN verified: $SN"
            else
                warn "SN verification: readback may not match. Check output above."
            fi
        fi
    fi

else
    # ============================================================
    # Path B: Loader mode — read-merge-write via wl 7168
    # ============================================================
    DEVICE_MODE="Loader"
    info "Device in Loader mode — using wl (write LBA) approach"

    if [[ ! -f "$GEN_VS" ]]; then
        error "gen_vendor_storage.py not found at: $GEN_VS"
        error "Required for Loader mode."
        exit 1
    fi

    TMP_DIR=$(mktemp -d /tmp/burn_sn.XXXXXX)
    VS_EXISTING="${TMP_DIR}/vs_existing.bin"
    VS_NEW="${TMP_DIR}/vs_new.img"

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $UPGRADE_TOOL rl $VENDOR_LBA $VENDOR_SECTORS_PER_COPY $VS_EXISTING"
        echo "[DRY-RUN] $PYTHON3 $GEN_VS --sn $SN --merge-from $VS_EXISTING -o $VS_NEW --copies $VENDOR_COPIES"
        echo "[DRY-RUN] $UPGRADE_TOOL wl $VENDOR_LBA $VS_NEW"
    else
        # Step 1: Read existing vendor_storage (1 copy = 128 sectors = 64KB)
        step "Reading existing vendor_storage from LBA $VENDOR_LBA..."
        if "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$VS_EXISTING" 2>&1; then
            info "Read existing vendor_storage OK"
        else
            warn "Failed to read existing vendor_storage — will write fresh (no merge)"
            touch "$VS_EXISTING"
        fi

        # Step 2: Generate new vendor_storage image with SN merged
        step "Generating vendor_storage image with SN '$SN'..."
        "$PYTHON3" "$GEN_VS" --sn "$SN" --merge-from "$VS_EXISTING" \
            -o "$VS_NEW" --copies "$VENDOR_COPIES"
        info "Image generated: $(wc -c < "$VS_NEW") bytes"

        # Step 3: Write to eMMC at LBA 7168 (4 copies = 512 sectors = 256KB)
        step "Writing vendor_storage to LBA $VENDOR_LBA ($VENDOR_TOTAL_SECTORS sectors, $VENDOR_COPIES copies)..."
        if ! "$UPGRADE_TOOL" wl "$VENDOR_LBA" "$VS_NEW"; then
            error "Failed to write vendor_storage"
            exit 1
        fi
        info "vendor_storage written successfully!"

        # Step 4: Verify by reading back
        if [[ $VERIFY -eq 1 ]]; then
            step "Verifying SN by reading back..."
            VS_READBACK="${TMP_DIR}/vs_readback.bin"
            "$UPGRADE_TOOL" rl "$VENDOR_LBA" "$VENDOR_SECTORS_PER_COPY" "$VS_READBACK" 2>&1 || true
            if [[ -f "$VS_READBACK" ]]; then
                # Check if SN string appears in the readback data
                if strings "$VS_READBACK" | grep -q "$SN"; then
                    info "SN verified in readback: $SN"
                else
                    warn "SN not found in readback. Check manually:"
                    warn "  strings $VS_READBACK | grep $SN"
                fi
            else
                warn "Could not read back for verification."
            fi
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
echo "  SN:       $SN"
if [[ "$DEVICE_MODE" == "Maskrom" ]]; then
    echo "  Method:   native SN command (upgrade_tool SN)"
else
    echo "  Method:   raw write (gen_vendor_storage.py + wl $VENDOR_LBA)"
fi
echo "  On boot:  kernel reads vendor_storage -> drmservice sets vendor.serialno"
echo "            -> init sets ro.serialno -> init_product_model sets ro.product.model"
