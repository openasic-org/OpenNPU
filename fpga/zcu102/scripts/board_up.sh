#!/usr/bin/env bash
# Verify the pinned ZCU102 base package. Apply only after an explicit --execute.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
DRIVER="$HERE/../../../runtime/driver"
PYTHON="${PYTHON:-python3}"
export PYTHON
OWNER="${OPENNPU_DEVICE_OWNER:-}"
FW_DIR=/lib/firmware
FREQ_PROFILE="${OPENNPU_FREQ_PROFILE:-140}"
EXPECTED_BIT_SHA256="${OPENNPU_EXPECTED_BIT_SHA256:-}"
FW_NAME=""
BIT="${OPENNPU_BITSTREAM:-}"
DTSI=""
CUSTOM_DTSI=0
STATE="${OPENNPU_STATE_DIR:-/run/opennpu}"
export OPENNPU_STATE_DIR="$STATE"
CHECK_BOARD=0
EXECUTE=0
ALLOW_KNOWN_STATIC_PL=0
while (($#)); do
    case "$1" in
        --check-board) CHECK_BOARD=1; shift ;;
        --dry-run) EXECUTE=0; shift ;;
        --execute) EXECUTE=1; shift ;;
        --allow-known-static-pl) ALLOW_KNOWN_STATIC_PL=1; shift ;;
        --freq-profile|--profile) (($# >= 2)) || { echo "$1 needs 125|140|150|160|166|170 (or 140m..170m)" >&2; exit 2; }; FREQ_PROFILE="$2"; shift 2 ;;
        --expected-bit-sha256|--sha256) (($# >= 2)) || { echo "$1 needs a 64-hex SHA-256" >&2; exit 2; }; EXPECTED_BIT_SHA256="$2"; shift 2 ;;
        --bitstream) (($# >= 2)) || exit 2; BIT="$2"; shift 2 ;;
        --dtsi) (($# >= 2)) || exit 2; DTSI="$2"; CUSTOM_DTSI=1; shift 2 ;;
        --owner) (($# >= 2)) || { echo "--owner needs a login name" >&2; exit 2; }; OWNER="$2"; shift 2 ;;
        --help|-h) echo "Usage: board_up.sh --dry-run [--check-board] | --execute --owner LOGIN [--profile 125m|140m|150m|160m|166m|170m] [--freq-profile 125|140|150|160|166|170] [--sha256|--expected-bit-sha256 SHA256] [--allow-known-static-pl] [--bitstream FILE] [--dtsi FILE]"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done
FREQ_PROFILE="${FREQ_PROFILE%[mM]}"
case "$FREQ_PROFILE" in
    125|140|150|160|166|170) ;;
    *) echo "Unsupported --profile/--freq-profile '$FREQ_PROFILE' (expected 125|140|150|160|166|170 or 125m..170m)" >&2; exit 2 ;;
esac
FW_NAME="opennpu-zcu102-${FREQ_PROFILE}m.bit.bin"
if [[ -z "$BIT" ]]; then
    BIT="$HERE/../bitstream/$FW_NAME"
fi
BASE_DTSI="$HERE/../dts/opennpu-zcu102-6port.dtsi"
TMP_DTSI_DIR=""
cleanup_tmp_dtsi() {
    if [[ -n "$TMP_DTSI_DIR" && -d "$TMP_DTSI_DIR" ]]; then
        rm -rf "$TMP_DTSI_DIR"
    fi
}
if (( ! CUSTOM_DTSI )); then
    if [[ "$FREQ_PROFILE" == 140 ]]; then
        DTSI="$BASE_DTSI"
    else
        TMP_DTSI_DIR="$(mktemp -d "${TMPDIR:-/tmp}/opennpu-dtsi.XXXXXX")"
        trap cleanup_tmp_dtsi EXIT
        DTSI="$TMP_DTSI_DIR/opennpu-zcu102-6port-${FREQ_PROFILE}m.dtsi"
        "$PYTHON" -B - "$BASE_DTSI" "$DTSI" "$FW_NAME" <<'PY'
from pathlib import Path
import sys
src, dst, fw = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
text = src.read_text(encoding='utf-8')
old = 'firmware-name = "opennpu-zcu102-140m.bit.bin";'
new = f'firmware-name = "{fw}";'
if text.count(old) != 1:
    raise SystemExit('Unexpected base DTSI firmware-name template')
dst.write_text(text.replace(old, new, 1), encoding='utf-8')
PY
    fi
fi
# Both modes check the actual shipped helpers before touching board state.
# Python sources need read permission only. Shell entry points must be executable.
unset PYTHONOPTIMIZE
require_source() {
    [[ -f "$1" && -r "$1" && ! -L "$1" ]] || {
        echo "Missing or unreadable regular file: $1" >&2
        exit 1
    }
}
for name in preflight.sh board_down.sh fetch_bitstream.sh; do
    require_source "$HERE/$name"
    [[ -x "$HERE/$name" ]] || { echo "Non-executable helper: $name" >&2; exit 1; }
    bash -n "$HERE/$name"
    "$HERE/$name" --help >/dev/null 2>&1 || { echo "Cannot start helper: $name" >&2; exit 1; }
done
for name in deployment_record.py board_permissions.py board_guard.py; do
    require_source "$HERE/$name"
    "$PYTHON" -B "$HERE/$name" --help >/dev/null
done
for name in Makefile opennpu_mem.c opennpu_mem_uapi.h; do
    require_source "$DRIVER/$name"
done
assets=(--firmware-name "$FW_NAME" --freq-profile "$FREQ_PROFILE" --dtsi "$DTSI")
if [[ -n "$EXPECTED_BIT_SHA256" ]]; then
    assets+=(--expected-bit-sha256 "$EXPECTED_BIT_SHA256")
fi
"$PYTHON" -B "$HERE/deployment_record.py" --check-assets --bit-bin "$BIT" "${assets[@]}"
preflight_args=(--phase pre-overlay --backend opennpu_mem --ports 6 --uio auto --expected-firmware "$FW_NAME")
if (( ALLOW_KNOWN_STATIC_PL )); then preflight_args+=(--allow-known-static-pl); fi
if (( ! EXECUTE )); then
    echo "Verified the pinned ${FREQ_PROFILE} MHz bitstream, DTSI and runtime helpers."
    if (( CHECK_BOARD )); then "$HERE/preflight.sh" "${preflight_args[@]}"; fi
    echo "Would load opennpu_mem and the six-port overlay, run post-overlay checks and delegate the two verified devices."
    exit 0
fi
[[ "${ALLOW_SYNTHETIC_ROOTS_FOR_TEST:-0}" == 0 ]] || { echo "Cannot execute against synthetic roots" >&2; exit 2; }
[[ "$STATE" == /run/opennpu || "$STATE" == /run/lock/opennpu ]] || { echo "Unsafe OPENNPU_STATE_DIR" >&2; exit 2; }
[[ "$(realpath -m "$STATE")" == "$STATE" ]] || exit 1
[[ "$(id -u)" == 0 ]] || { echo "Use a root shell for this explicit operation. This script never invokes sudo." >&2; exit 1; }
[[ -n "$OWNER" ]] || { echo "Pass --owner LOGIN to grant board-device access." >&2; exit 2; }
OWNER_ID="$(id -u -- "$OWNER")"
[[ "$OWNER_ID" != 0 ]] || { echo "Use a non-root owner." >&2; exit 2; }
OWNER_GROUP="$(id -g -- "$OWNER")"
for tool in make flock insmod dtc install awk seq tr sleep chown chmod rmmod; do
    command -v "$tool" >/dev/null || { echo "Required tool unavailable: $tool" >&2; exit 1; }
done
[[ -r "/lib/modules/$(uname -r)/build/Makefile" ]] || { echo "Matching kernel headers are required." >&2; exit 1; }
[[ -d /sys/kernel/config/device-tree/overlays ]] || { echo "ConfigFS device-tree overlays are unavailable." >&2; exit 1; }
# Never adopt an operator-controlled tree left by an older installation.
# An administrator must inspect any existing deployment and DMA evidence first.
umask 077
mkdir -p -m 0755 "$STATE"
[[ -d "$STATE" && ! -L "$STATE" && -O "$STATE" &&
   "$(stat -c '%a' "$STATE")" =~ ^7[05][05]$ ]] || {
    echo "Unsafe state directory. Stop clients and have root inspect prior deployment and quarantine state." >&2
    exit 1
}
chown root:root "$STATE"
chmod 0755 "$STATE"
[[ ! -L "$STATE" && ! -L "$STATE/hw.lock" && ( ! -e "$STATE/hw.lock" || -f "$STATE/hw.lock" ) ]] || exit 1
[[ ! -e "$STATE/hw.lock" || "$(stat -c %h "$STATE/hw.lock")" == 1 ]] || exit 1
exec {board_lock}>>"$STATE/hw.lock"
flock -xn "$board_lock" || { echo "Board lifecycle lock already held." >&2; exit 1; }
export OPENNPU_HW_LOCK_FD="$board_lock"
overlay=/sys/kernel/config/device-tree/overlays/opennpu
[[ ! -e "$overlay" ]] || { echo "Overlay opennpu already exists; refusing replacement." >&2; exit 1; }
[[ ! -e "$FW_DIR/$FW_NAME" && ! -L "$FW_DIR/$FW_NAME" ]] || { echo "Refusing to replace pre-existing firmware." >&2; exit 1; }
[[ ! -e "$STATE/deployment_record.json" && ! -L "$STATE/deployment_record.json" && ! -e "$STATE/device_permissions.json" && ! -L "$STATE/device_permissions.json" ]] || { echo "An owned deployment already exists. Use board_down.sh first." >&2; exit 1; }
[[ ! -L "$STATE/markers" && ! -L "$STATE/module-build" ]] || exit 1
for marker in "$STATE"/{,markers/}dma_uncertain.{json,marker}; do
    [[ ! -e "$marker" && ! -L "$marker" ]] || { echo "DMA quarantine exists. Resolve it before setup." >&2; exit 1; }
done
mkdir -p -m 0700 "$STATE/markers"
mkdir -p "$STATE/module-build"
[[ -d "$FW_DIR" ]] || { echo "Missing firmware directory." >&2; exit 1; }
[[ -O "$STATE/module-build" && -O "$STATE/markers" ]] || exit 1
chmod 0700 "$STATE/module-build" "$STATE/markers"
chmod 0600 "$STATE/hw.lock"
cp "$DRIVER/Makefile" "$DRIVER/opennpu_mem.c" "$DRIVER/opennpu_mem_uapi.h" "$STATE/module-build/"
make -j4 -C "$STATE/module-build" KDIR="/lib/modules/$(uname -r)/build"
if grep -q "^opennpu_mem " /proc/modules; then
    echo "opennpu_mem is already loaded. Refusing an unowned setup." >&2
    exit 1
fi
dtbo="$STATE/opennpu.dtbo"
if (( ! CUSTOM_DTSI )) && [[ "$FREQ_PROFILE" != 140 ]]; then
    cp "$DTSI" "$STATE/opennpu-zcu102-6port-${FREQ_PROFILE}m.dtsi"
    DTSI="$STATE/opennpu-zcu102-6port-${FREQ_PROFILE}m.dtsi"
    chmod 0644 "$DTSI"
    assets=(--firmware-name "$FW_NAME" --freq-profile "$FREQ_PROFILE" --dtsi "$DTSI")
    if [[ -n "$EXPECTED_BIT_SHA256" ]]; then
        assets+=(--expected-bit-sha256 "$EXPECTED_BIT_SHA256")
    fi
fi
dtc -@ -I dts -O dtb -o "$dtbo" "$DTSI"
partial_setup() {
    local rc=$?
    trap - EXIT
    cleanup_tmp_dtsi
    echo "PARTIAL SETUP (exit 3, command status $rc). Stop launches and preserve $STATE and the console log." >&2
    if [[ -f "$STATE/deployment_record.json" ]]; then
        echo "After confirming ownership and idle DMA, use board_down.sh --execute in the same root environment." >&2
    else
        echo "No ownership record. Have the board operator verify this boot, module, firmware and overlay before recovery. Do not force teardown or retry setup." >&2
    fi
    exit 3
}
"$HERE/preflight.sh" "${preflight_args[@]}"
trap partial_setup EXIT
insmod "$STATE/module-build/opennpu_mem.ko"
install -m 0644 "$BIT" "$FW_DIR/$FW_NAME"
# Verify the EXACT installed /lib/firmware bytes BEFORE applying ConfigFS dtbo (closes TOCTOU gap).
"$PYTHON" -B "$HERE/deployment_record.py" --check-assets --bit-bin "$FW_DIR/$FW_NAME" "${assets[@]}"
mkdir "$overlay"
cat "$dtbo" > "$overlay/dtbo"
ready=0
for _ in $(seq 1 100); do
    if [[ -r "$overlay/status" ]] && [[ "$(tr -d '\r\n ' < "$overlay/status")" == applied ]]; then ready=1; break; fi
    sleep 0.1
done
(( ready == 1 )) || { echo "Overlay did not reach applied state. Preserve board state for inspection." >&2; exit 1; }
"$PYTHON" -B "$HERE/deployment_record.py" "${assets[@]}" --bit-bin "$FW_DIR/$FW_NAME" --module-loaded-by-us --firmware-copied-by-us
[[ -s "$STATE/deployment_record.json" ]] || { echo "Ownership record missing." >&2; exit 1; }
# Always use the exact UIO identity certified by post-overlay preflight.
"$HERE/preflight.sh" --phase post-overlay --expected-firmware "$FW_NAME" --json-out "$STATE/post-overlay.json"
uio="$("$PYTHON" -B -c 'import json,sys; print(json.load(open(sys.argv[1]))["selected_uio"])' "$STATE/post-overlay.json")"
[[ "$uio" =~ ^/dev/uio([4-9]|[1-9][0-9]+)$ ]] || { echo "Refusing reserved UIO index" >&2; exit 1; }
"$PYTHON" -B "$HERE/board_permissions.py" record --out "$STATE/device_permissions.json" "$uio" /dev/opennpu_mem
"$PYTHON" -B "$HERE/board_permissions.py" delegate "$STATE/device_permissions.json" --uid "$OWNER_ID" --gid "$OWNER_GROUP"
chown root:root "$STATE/deployment_record.json" "$STATE/device_permissions.json"
chmod 0644 "$STATE/deployment_record.json" "$STATE/device_permissions.json"
# Keep the same lock inode through teardown and subsequent deployments.
chown "$OWNER_ID:$OWNER_GROUP" "$STATE/hw.lock"
chmod 0600 "$STATE/hw.lock"
chown "root:$OWNER_GROUP" "$STATE/markers"
chmod 0770 "$STATE/markers"
trap - EXIT
cleanup_tmp_dtsi
echo "OpenNPU ZCU102 (${FREQ_PROFILE} MHz) ready without a reboot."
