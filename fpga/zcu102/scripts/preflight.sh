#!/usr/bin/env bash
# Check the ZCU102 platform before loading the six-port overlay and again before MMIO.
# Synthetic roots are for read-only validation of offline fixtures.
PYTHON="${PYTHON:-python3}"
set -euo pipefail

PHASE="pre-overlay"
BACKEND="opennpu_mem"
OVERLAY_NAME="opennpu"
FREQ_PROFILE=""
EXPECTED_FIRMWARE="opennpu-zcu102-140m.bit.bin"
EXPECTED_FIRMWARE_SET=0
DMA_PORTS=6
UIO_ARG="auto"
MEM_DEV_ARG=""
UDMABUF_ARG=""
INA226_ROOT_ARG=""
NO_POWER=0
ALLOW_KNOWN_STATIC_PL=0
MIN_INA_RAILS=18
MIN_MEM_AVAIL_MIB=1024
MIN_CMA_MIB=160
PL0_MIN_HZ=98490000
PL0_MAX_HZ=100050000
JSON_OUT=""

# Synthetic root overrides allowed ONLY when explicitly enabled for offline host tests
if [[ "${ALLOW_SYNTHETIC_ROOTS_FOR_TEST:-0}" == "1" ]]; then
    SYSFS_ROOT="${SYSFS_ROOT:-/sys}"
    PROC_ROOT="${PROC_ROOT:-/proc}"
    DEV_ROOT="${DEV_ROOT:-/dev}"
    CONFIGFS_ROOT="${CONFIGFS_ROOT:-/sys/kernel/config}"
else
    SYSFS_ROOT="/sys"
    PROC_ROOT="/proc"
    DEV_ROOT="/dev"
    CONFIGFS_ROOT="/sys/kernel/config"
fi

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

need_arg() {
    if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "ERROR: $1 requires a non-empty value" >&2
        exit 2
    fi
}

usage() {
    cat <<'EOF'
Usage: preflight.sh [options]
  --phase <pre-overlay|pre-remove-zocl|post-overlay>
  --backend <opennpu_mem|udmabuf>
  --overlay-name <name>           (default: opennpu)
  --freq-profile <125|140|150|160|166|170>
  --profile <125m|140m|150m|160m|166m|170m>
  --expected-firmware <name>      (default: opennpu-zcu102-140m.bit.bin)
  --ports <6>                     (six DMA ports)
  --uio <auto|/dev/uioN>          (default: auto)
  --mem-dev </dev/opennpu_mem>
  --udmabuf </dev/opennpu-dma>
  --ina226-root <hwmon_dir>
  --no-power                      (functional-only: skip INA226 rail gate)
  --allow-known-static-pl         (explicit opt-in for static operating PL with 0 overlays)
  --min-ina226-rails <N>          (default: 18)
  --min-mem-avail-mib <N>         (default: 1024)
  --min-cma-mib <N>               (default: 160)
  --json-out <path>
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --phase) need_arg "$@"; PHASE="$2"; shift 2 ;;
        --backend) need_arg "$@"; BACKEND="$2"; shift 2 ;;
        --overlay-name) need_arg "$@"; OVERLAY_NAME="$2"; shift 2 ;;
        --freq-profile|--profile) need_arg "$@"; FREQ_PROFILE="$2"; shift 2 ;;
        --expected-firmware) need_arg "$@"; EXPECTED_FIRMWARE="$2"; EXPECTED_FIRMWARE_SET=1; shift 2 ;;
        --ports) need_arg "$@"; DMA_PORTS="$2"; shift 2 ;;
        --uio) need_arg "$@"; UIO_ARG="$2"; shift 2 ;;
        --mem-dev) need_arg "$@"; MEM_DEV_ARG="$2"; shift 2 ;;
        --udmabuf) need_arg "$@"; UDMABUF_ARG="$2"; shift 2 ;;
        --ina226-root) need_arg "$@"; INA226_ROOT_ARG="$2"; shift 2 ;;
        --no-power) NO_POWER=1; shift ;;
        --allow-known-static-pl) ALLOW_KNOWN_STATIC_PL=1; shift ;;
        --min-ina226-rails) need_arg "$@"; MIN_INA_RAILS="$2"; shift 2 ;;
        --min-mem-avail-mib) need_arg "$@"; MIN_MEM_AVAIL_MIB="$2"; shift 2 ;;
        --min-cma-mib) need_arg "$@"; MIN_CMA_MIB="$2"; shift 2 ;;
        --json-out) need_arg "$@"; JSON_OUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$PHASE" in
    pre-overlay|pre-remove-zocl|post-overlay) ;;
    *) echo "ERROR: --phase must be pre-overlay, pre-remove-zocl, or post-overlay (got '$PHASE')" >&2; exit 2 ;;
esac
case "$BACKEND" in
    opennpu_mem|udmabuf) ;;
    *) echo "ERROR: --backend must be opennpu_mem or udmabuf (got '$BACKEND')" >&2; exit 2 ;;
esac
if [[ -n "$FREQ_PROFILE" ]]; then
    FREQ_PROFILE="${FREQ_PROFILE%[mM]}"
    case "$FREQ_PROFILE" in
        125|140|150|160|166|170) ;;
        *) echo "ERROR: --freq-profile/--profile must be 125, 140, 150, 160, 166, or 170 (got '$FREQ_PROFILE')" >&2; exit 2 ;;
    esac
    PROF_FW="opennpu-zcu102-${FREQ_PROFILE}m.bit.bin"
    if (( EXPECTED_FIRMWARE_SET )) && [[ "$EXPECTED_FIRMWARE" != "$PROF_FW" ]]; then
        echo "ERROR: --expected-firmware '$EXPECTED_FIRMWARE' conflicts with --freq-profile $FREQ_PROFILE" >&2
        exit 2
    fi
    EXPECTED_FIRMWARE="$PROF_FW"
fi
if [[ "$DMA_PORTS" != 6 || "$OVERLAY_NAME" != opennpu || ! "$EXPECTED_FIRMWARE" =~ ^opennpu-zcu102-(125|140|150|160|166|170)m\.bit\.bin$ ]]; then
    echo "ERROR: expected an OpenNPU six-port ZCU102 deployment (125/140/150/160/166/170 MHz)" >&2
    exit 2
fi
if [[ "$UIO_ARG" != "auto" && ! "$UIO_ARG" =~ ^/dev/uio[0-9]+$ ]]; then
    echo "ERROR: --uio must be 'auto' or '/dev/uio<N>' (got '$UIO_ARG')" >&2; exit 2
fi
for nv_pair in "min-ina226-rails:$MIN_INA_RAILS" "min-mem-avail-mib:$MIN_MEM_AVAIL_MIB" "min-cma-mib:$MIN_CMA_MIB"; do
    k="${nv_pair%%:*}"; v="${nv_pair#*:}"
    if ! is_uint "$v"; then
        echo "ERROR: --$k must be a non-negative integer (got '$v')" >&2; exit 2
    fi
done

CHECKS_PASSED=0
CHECKS_FAILED=0
FAILURES=()
WARNINGS=()
NOTES=()
SELECTED_UIO=""
SELECTED_UIO_DEVNUM=""
SELECTED_UDMABUF_DEVNUM=""
PL0_HZ=-1
PL0_SRC="none"
INA_RAILS=0
INA_RAIL_NAMES=()

pass_check() { CHECKS_PASSED=$((CHECKS_PASSED + 1)); NOTES+=("PASS: $1"); }
fail_check() { CHECKS_FAILED=$((CHECKS_FAILED + 1)); FAILURES+=("$1"); echo "FAIL: $1" >&2; }
warn_note()  { WARNINGS+=("$1"); }
read_trimmed() { tr -d '\r\n\0' <"$1" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

# Helper: verify char-device major:minor matches sysfs dev file
verify_char_devnum() {
    local dev_node="$1"
    local sys_dev_file="$2"
    local label="$3"
    local out_var="$4"
    if [[ ! -r "$sys_dev_file" ]]; then
        fail_check "$label: missing or unreadable sysfs devnum file $sys_dev_file"
        return 1
    fi
    local sys_mm
    sys_mm="$(read_trimmed "$sys_dev_file")"
    if ! [[ "$sys_mm" =~ ^[0-9]+:[0-9]+$ ]]; then
        fail_check "$label: malformed sysfs major:minor '$sys_mm' in $sys_dev_file"
        return 1
    fi
    if [[ ! -e "$dev_node" ]]; then
        fail_check "$label: device node $dev_node missing"
        return 1
    fi
    # On real /dev + /sys, strictly require character device + exact major:minor match!
    # In synthetic unit tests, require a sidecar '$dev_node.devnum' for negative testing.
    if [[ "$SYSFS_ROOT" == "/sys" ]]; then
        if [[ ! -c "$dev_node" || -L "$dev_node" ]]; then
            fail_check "$label: $dev_node is not a character device"
            return 1
        fi
        local dev_hex_maj dev_hex_min dev_mm
        dev_hex_maj="$(stat -L -c '%t' "$dev_node" 2>/dev/null || true)"
        dev_hex_min="$(stat -L -c '%T' "$dev_node" 2>/dev/null || true)"
        if [[ -z "$dev_hex_maj" || -z "$dev_hex_min" ]]; then
            fail_check "$label: stat failed on $dev_node"
            return 1
        fi
        dev_mm="$((16#$dev_hex_maj)):$((16#$dev_hex_min))"
        if [[ "$dev_mm" != "$sys_mm" ]]; then
            fail_check "$label: char-device major:minor mismatch ($dev_node is $dev_mm != sysfs $sys_mm)"
            return 1
        fi
    else
        local mock_mm
        mock_mm="$(read_trimmed "${dev_node}.devnum")"
        if [[ "$mock_mm" != "$sys_mm" ]]; then
            fail_check "$label: char-device major:minor mismatch ($dev_node is $mock_mm != sysfs $sys_mm)"
            return 1
        fi
    fi
    printf -v "$out_var" '%s' "$sys_mm"
    return 0
}

# 1. Live DT __symbols__
SYM_DIR="$SYSFS_ROOT/firmware/devicetree/base/__symbols__"
if [[ -d "$SYM_DIR" ]]; then
    MISSING_SYMS=()
    for sym in fpga_full amba zynqmp_clk zynqmp_reset; do
        [[ -r "$SYM_DIR/$sym" ]] || MISSING_SYMS+=("$sym")
    done
    if (( ${#MISSING_SYMS[@]} == 0 )); then
        pass_check "dt_symbols: fpga_full, amba, zynqmp_clk, zynqmp_reset present"
    else
        fail_check "dt_symbols: missing live DT __symbols__: ${MISSING_SYMS[*]}"
    fi
else
    fail_check "dt_symbols: missing $SYM_DIR"
fi

# 2. Base fclk0 node present & ZERO duplicate clocking0 nodes
DT_BASE_DIR="$SYSFS_ROOT/firmware/devicetree/base"
AMBA_SYM_REL="amba"
if [[ -r "$SYM_DIR/amba" ]]; then
    AMBA_SYM_REL="$(read_trimmed "$SYM_DIR/amba" | sed 's|^/||')"
fi
if [[ ! -d "$DT_BASE_DIR/fclk0" ]]; then
    fail_check "dt_fclk0: missing base $DT_BASE_DIR/fclk0 node"
elif [[ -d "$DT_BASE_DIR/clocking0" || -d "$DT_BASE_DIR/$AMBA_SYM_REL/clocking0" ]]; then
    fail_check "dt_fclk0: forbidden duplicate clocking0 node detected alongside base /fclk0!"
else
    pass_check "dt_fclk0: base /fclk0 present (0 duplicate clocking0 nodes; multi-fclk /fclk0..3 base DT supported)"
fi

# 3. pl0_ref active & within [98.49M, 100.05M] Hz
DBG_EN="$SYSFS_ROOT/kernel/debug/clk/pl0_ref/clk_enable_count"
DBG_RATE="$SYSFS_ROOT/kernel/debug/clk/pl0_ref/clk_rate"
FCLK_RATE="$SYSFS_ROOT/devices/platform/fclk0/set_rate"
FCLK_EN="$SYSFS_ROOT/devices/platform/fclk0/enable"
FCLK_DRV="$SYSFS_ROOT/devices/platform/fclk0/driver"

if [[ -r "$DBG_EN" && -r "$DBG_RATE" ]]; then
    PL0_SRC="debugfs_pl0_ref"
    EN_VAL="$(read_trimmed "$DBG_EN")"
    RATE_VAL="$(read_trimmed "$DBG_RATE")"
    if ! is_uint "$EN_VAL" || ! is_uint "$RATE_VAL"; then
        fail_check "pl0_ref_clock: non-numeric debugfs values enable='$EN_VAL' rate='$RATE_VAL'"
    elif (( EN_VAL < 1 )); then
        fail_check "pl0_ref_clock: pl0_ref is GATED (clk_enable_count=$EN_VAL); REFUSING!"
    elif (( RATE_VAL < PL0_MIN_HZ || RATE_VAL > PL0_MAX_HZ )); then
        fail_check "pl0_ref_clock: pl0_ref rate=${RATE_VAL} Hz outside safe envelope [${PL0_MIN_HZ}, ${PL0_MAX_HZ}] Hz"
    else
        PL0_HZ="$RATE_VAL"
        pass_check "pl0_ref_clock: active via debugfs (enable=$EN_VAL, rate=${PL0_HZ} Hz)"
    fi
elif [[ -r "$FCLK_RATE" && -L "$FCLK_DRV" ]]; then
    PL0_SRC="fclk0_sysfs"
    DRV_BASE="$(basename "$(readlink -f "$FCLK_DRV" 2>/dev/null || true)")"
    RATE_VAL="$(read_trimmed "$FCLK_RATE")"
    EN_VAL="probe_enabled"
    if [[ "$DRV_BASE" != "xilinx_fclk" && "$DRV_BASE" != "fclk" ]]; then
        fail_check "pl0_ref_clock: unexpected fclk0 driver '$DRV_BASE'"
    elif [[ -e "$FCLK_EN" ]] && { [[ ! -r "$FCLK_EN" ]] || ! is_uint "$(read_trimmed "$FCLK_EN")" || (( $(read_trimmed "$FCLK_EN") < 1 )); }; then
        fail_check "pl0_ref_clock: fclk0/enable exists but is unreadable or GATED ('$(read_trimmed "$FCLK_EN" 2>/dev/null || true)'); REFUSING!"
    elif ! is_uint "$RATE_VAL"; then
        fail_check "pl0_ref_clock: non-numeric fclk0/set_rate='$RATE_VAL'"
    elif (( RATE_VAL < PL0_MIN_HZ || RATE_VAL > PL0_MAX_HZ )); then
        fail_check "pl0_ref_clock: fclk0/set_rate=${RATE_VAL} Hz outside safe envelope [${PL0_MIN_HZ}, ${PL0_MAX_HZ}] Hz"
    else
        [[ -r "$FCLK_EN" ]] && EN_VAL="$(read_trimmed "$FCLK_EN")"
        PL0_HZ="$RATE_VAL"
        pass_check "pl0_ref_clock: active via fclk0_sysfs (driver=$DRV_BASE, enable=$EN_VAL, rate=${PL0_HZ} Hz)"
    fi
else
    fail_check "pl0_ref_clock: neither debugfs pl0_ref nor fclk0/set_rate+driver readable"
fi

# 4. ZOCL strict kds_stat inspection
ZOCL_BOUND=()
ZOCL_BUSY=0
ZOCL_UNVERIFIED=0
for drv in "$SYSFS_ROOT/bus/platform/drivers/zocl-drm" "$SYSFS_ROOT/bus/platform/drivers/zocl"; do
    [[ -d "$drv" ]] || continue
    for entry in "$drv"/*zyxclmm*; do
        [[ -e "$entry" ]] || continue
        ZOCL_BOUND+=("$(basename "$drv")/$(basename "$entry")")
        if [[ ! -r "$entry/kds_stat" ]]; then
            ZOCL_UNVERIFIED=1
            continue
        fi
        KDS_TXT="$(cat "$entry/kds_stat" 2>/dev/null || true)"
        # Require explicit refcnt == 0, explicit Pending == 0 (when present), and zero non-zero job counters
        if grep -Eqi '(refcnt|pending|active|running|submitted|busy)[[:space:]]*[:=][[:space:]]*[1-9][0-9]*' <<<"$KDS_TXT"; then
            ZOCL_BUSY=1
        elif ! grep -Eqi '(^|[[:space:]])refcnt[[:space:]]*[:=][[:space:]]*0([^0-9]|$)' <<<"$KDS_TXT"; then
            ZOCL_UNVERIFIED=1
        elif ! grep -Eqi '(^|[[:space:]])pending[[:space:]]*[:=][[:space:]]*0([^0-9]|$)' <<<"$KDS_TXT"; then
            ZOCL_UNVERIFIED=1
        fi
    done
done

if (( ZOCL_BUSY == 1 )); then
    fail_check "zocl_conflict: active XRT/zocl job detected in kds_stat (${ZOCL_BOUND[*]}); REFUSING preemption!"
elif (( ZOCL_UNVERIFIED == 1 )); then
    fail_check "zocl_conflict: bound zocl device (${ZOCL_BOUND[*]}) has missing/incomplete kds_stat; cannot establish idle state!"
elif (( ${#ZOCL_BOUND[@]} > 0 )); then
    if [[ "$PHASE" == "pre-remove-zocl" ]]; then
        pass_check "zocl_conflict: kds_stat strictly verified idle (refcnt=0, 0 pending/active) for zocl removal"
    else
        fail_check "zocl_conflict: zocl device bound (${ZOCL_BOUND[*]}); run '--phase pre-remove-zocl' and rmdir smolvlm_zocl before $PHASE"
    fi
else
    pass_check "zocl_conflict: no conflicting zocl/zocl-drm device bound"
fi

# 5. ARM SMMU non-interference check on PL HP0..HP3
SMMU_BLOCK=0
SMMU_DRV="$SYSFS_ROOT/bus/platform/drivers/arm-smmu"
if [[ -d "$SMMU_DRV" ]]; then
    for dev in "$SMMU_DRV"/*; do
        [[ -e "$dev" ]] || continue
        bname="$(basename "$dev")"
        case "$bname" in
            bind|unbind|uevent|module) continue ;;
            *opennpu*|*n1pb*|*fpga*|*hp*|*a0000000*) SMMU_BLOCK=1 ;;
        esac
    done
fi
if [[ -d "$SYSFS_ROOT/kernel/iommu_groups" ]]; then
    for gdev in "$SYSFS_ROOT/kernel/iommu_groups"/*/devices/*; do
        [[ -e "$gdev" ]] || continue
        gname="$(basename "$gdev")"
        case "$gname" in
            *opennpu*|*n1pb*|*fpga*|*a0000000*) SMMU_BLOCK=1 ;;
        esac
    done
fi
if (( SMMU_BLOCK == 1 )); then
    fail_check "smmu_guard: active arm-smmu / iommu_group binding detected on PL/NPU DMA path"
else
    pass_check "smmu_guard: 0 arm-smmu / iommu_group bindings targeting PL/OpenNPU DMA path"
fi

# 6. DDR 40-bit aperture verification
IOMEM_FILE="$PROC_ROOT/iomem"
MEMINFO_FILE="$PROC_ROOT/meminfo"
if [[ ! -r "$MEMINFO_FILE" ]]; then
    fail_check "ddr_meminfo: unreadable $MEMINFO_FILE"
else
    HAS_LOW_DDR=0
    HAS_HIGH_DDR=0
    IOMEM_REDACTED=0
    if [[ -r "$IOMEM_FILE" ]]; then
        if grep -Eqi '^[[:space:]]*0*00000000-0*00000000[[:space:]]*:[[:space:]]*System RAM' "$IOMEM_FILE"; then
            IOMEM_REDACTED=1
        else
            # Parse unredacted start-end ranges and require >= 1 GiB Low DDR and >= 1.5 GiB High DDR @ 0x8_0000_0000
            eval "$("$PYTHON" -B - "$IOMEM_FILE" <<'PY'
import re, sys
low_ok = 0
high_ok = 0
for ln in open(sys.argv[1], 'r', encoding='utf-8', errors='replace'):
    m = re.match(r'^\s*([0-9a-fA-F]+)-([0-9a-fA-F]+)\s*:\s*System RAM\s*$', ln)
    if not m:
        continue
    st = int(m.group(1), 16)
    en = int(m.group(2), 16)
    sz = en - st + 1
    if st < 0x80000000 and sz >= (1 << 30):
        low_ok = 1
    if st == 0x800000000 and sz >= (1536 << 20):
        high_ok = 1
print(f'HAS_LOW_DDR={low_ok}; HAS_HIGH_DDR={high_ok}')
PY
)"
        fi
    else
        IOMEM_REDACTED=1
    fi

    # Redacted/unreadable /proc/iomem: MUST decode DT memory*/reg using actual #address-cells/#size-cells!
    # /proc/zoneinfo is supporting evidence only (cannot establish 0x8_0000_0000 by itself!).
    if (( IOMEM_REDACTED == 1 )); then
        DT_BASE="$SYSFS_ROOT/firmware/devicetree/base"
        ZONEINFO_FILE="$PROC_ROOT/zoneinfo"
        eval "$("$PYTHON" -B - "$DT_BASE" "$ZONEINFO_FILE" <<'PY'
import struct, sys
from pathlib import Path

dt_base = Path(sys.argv[1])
zi_p = Path(sys.argv[2])
ac = 2
sc = 2
if (dt_base / '#address-cells').is_file():
    b = (dt_base / '#address-cells').read_bytes()
    if len(b) == 4:
        ac = struct.unpack('>I', b)[0]
if (dt_base / '#size-cells').is_file():
    b = (dt_base / '#size-cells').read_bytes()
    if len(b) == 4:
        sc = struct.unpack('>I', b)[0]

low_dt = 0
high_dt = 0
stride = (ac + sc) * 4
if stride > 0 and ac in (1, 2) and sc in (1, 2):
    for mdir in sorted(dt_base.glob('memory*')):
        rp = mdir / 'reg'
        if not rp.is_file():
            continue
        raw = rp.read_bytes()
        if len(raw) == 0 or (len(raw) % stride) != 0:
            continue
        for off in range(0, len(raw), stride):
            addr = struct.unpack('>Q', raw[off:off+8])[0] if ac == 2 else struct.unpack('>I', raw[off:off+4])[0]
            sz_off = off + ac * 4
            size = struct.unpack('>Q', raw[sz_off:sz_off+8])[0] if sc == 2 else struct.unpack('>I', raw[sz_off:sz_off+4])[0]
            if addr < 0x80000000 and size >= (1 << 30):
                low_dt = 1
            if addr == 0x800000000 and size >= (1536 << 20):
                high_dt = 1

zi_low = 0
zi_normal = 0
if zi_p.is_file():
    import re as _re
    cur = ''
    for ln in zi_p.read_text(encoding='utf-8', errors='replace').splitlines():
        zm = _re.search(r'\bzone\s+(DMA|DMA32|Normal)\b', ln)
        if zm:
            cur = zm.group(1)
        elif ln.startswith('Node '):
            cur = ''
        elif cur and 'present' in ln:
            toks = ln.split()
            if len(toks) >= 2 and toks[1].isdigit() and int(toks[1]) > 0:
                if cur in ('DMA', 'DMA32'):
                    zi_low = 1
                elif cur == 'Normal':
                    zi_normal = 1

# Require DT explicit physical aperture; if zoneinfo exists, require Low (DMA or DMA32) + Normal supporting presence
low_ok = 1 if (low_dt and (not zi_p.is_file() or zi_low)) else 0
high_ok = 1 if (high_dt and (not zi_p.is_file() or (zi_low and zi_normal))) else 0
print(f'HAS_LOW_DDR={low_ok}; HAS_HIGH_DDR={high_ok}')
PY
)"
    fi

    MEM_AVAIL_KB="$(awk '/^MemAvailable:/{print $2; exit}' "$MEMINFO_FILE" 2>/dev/null || echo 0)"
    CMA_FREE_KB="$(awk '/^CmaFree:/{print $2; exit}' "$MEMINFO_FILE" 2>/dev/null || echo 0)"
    is_uint "${MEM_AVAIL_KB:-}" || MEM_AVAIL_KB=0
    is_uint "${CMA_FREE_KB:-}" || CMA_FREE_KB=0
    MEM_AVAIL_MIB=$((MEM_AVAIL_KB / 1024))
    CMA_FREE_MIB=$((CMA_FREE_KB / 1024))

    if (( HAS_LOW_DDR == 0 )); then
        fail_check "ddr_aperture: Low DDR bank (>=1 GiB below 2 GiB) not verified (iomem_redacted=$IOMEM_REDACTED)"
    elif [[ "$BACKEND" == "opennpu_mem" ]]; then
        if (( HAS_HIGH_DDR == 0 )); then
            fail_check "ddr_aperture: High DDR (0x8_0000_0000 >=1.5 GiB) not verified (iomem_redacted=$IOMEM_REDACTED); required for 40-bit opennpu_mem!"
        elif (( MEM_AVAIL_MIB < MIN_MEM_AVAIL_MIB )); then
            fail_check "ddr_mem_avail: MemAvailable=${MEM_AVAIL_MIB} MiB < required ${MIN_MEM_AVAIL_MIB} MiB"
        else
            pass_check "ddr_aperture_40bit: Low DDR + High DDR (0x8_0000_0000) verified (iomem_redacted=$IOMEM_REDACTED); MemAvailable=${MEM_AVAIL_MIB} MiB >= ${MIN_MEM_AVAIL_MIB} MiB"
        fi
    else
        if (( CMA_FREE_MIB < MIN_CMA_MIB )); then
            fail_check "ddr_cma_free: CmaFree=${CMA_FREE_MIB} MiB < required ${MIN_CMA_MIB} MiB"
        else
            pass_check "ddr_cma_free: Low DDR verified; CmaFree=${CMA_FREE_MIB} MiB >= ${MIN_CMA_MIB} MiB"
        fi
    fi
fi

# 7. Phase-specific PL / Overlay / AFI / DT / UIO / Backend gates
FPGA_STATE_FILE="$SYSFS_ROOT/class/fpga_manager/fpga0/state"
ST_VAL="missing"
[[ -r "$FPGA_STATE_FILE" ]] && ST_VAL="$(read_trimmed "$FPGA_STATE_FILE")"
OVL_ROOT="$CONFIGFS_ROOT/device-tree/overlays"
OVL_NAMES=()
OVL_INV_OK=0
if [[ -d "$OVL_ROOT" && -r "$OVL_ROOT" ]]; then
    OVL_INV_OK=1
    for oe in "$OVL_ROOT"/*; do
        [[ -e "$oe" ]] && OVL_NAMES+=("$(basename "$oe")")
    done
fi
OVL_ENTRIES="${#OVL_NAMES[@]}"

if [[ "$PHASE" == "pre-overlay" ]]; then
    if (( OVL_INV_OK == 0 )); then
        fail_check "pre_overlay_inventory: $OVL_ROOT missing or unreadable; cannot verify overlay inventory!"
    elif [[ "$ST_VAL" == "missing" ]]; then
        fail_check "pre_overlay_fpga_state: $FPGA_STATE_FILE missing or unreadable; cannot verify PL state"
    elif [[ "$ST_VAL" == "unknown" || "$ST_VAL" == "power off" ]]; then
        if (( OVL_ENTRIES == 0 )); then
            pass_check "pre_overlay_fpga_state: clean blank PL (fpga0/state='$ST_VAL', overlays/ empty) ready for DFX load"
        else
            fail_check "pre_overlay_fpga_state: blank PL state '$ST_VAL' has unexpected existing overlays (${OVL_NAMES[*]}); remove before loading"
        fi
    elif [[ "$ST_VAL" == "operating" ]]; then
        if (( OVL_ENTRIES == 0 && ALLOW_KNOWN_STATIC_PL == 1 )); then
            pass_check "pre_overlay_fpga_state: explicitly authorized static operating PL (0 overlays, --allow-known-static-pl)"
        elif (( OVL_ENTRIES == 0 )); then
            fail_check "pre_overlay_fpga_state: unverified static operating PL (fpga0/state='operating', 0 overlays); HINT: after a no-reboot ZCU102 teardown fpga0/state stays 'operating' with 0 overlays — confirm PL quiescence and re-run with '--phase pre-overlay --allow-known-static-pl'!"
        elif (( OVL_ENTRIES == 1 )) && [[ "${OVL_NAMES[0]}" == "smolvlm_zocl" ]]; then
            fail_check "pre_overlay_fpga_state: smolvlm_zocl overlay still applied; run '--phase pre-remove-zocl', remove overlay, then re-run '--phase pre-overlay'!"
        else
            fail_check "pre_overlay_fpga_state: conflicting active overlays present (${OVL_NAMES[*]}); REFUSING pre-overlay clearance!"
        fi
    else
        fail_check "pre_overlay_fpga_state: unexpected fpga0/state='$ST_VAL'; REFUSING!"
    fi
elif [[ "$PHASE" == "pre-remove-zocl" ]]; then
    if (( OVL_INV_OK == 0 )); then
        fail_check "pre_remove_zocl: $OVL_ROOT missing or unreadable"
    elif [[ "$ST_VAL" != "operating" ]]; then
        fail_check "pre_remove_zocl: expected fpga0/state='operating', got '$ST_VAL'"
    elif (( OVL_ENTRIES != 1 )) || [[ "${OVL_NAMES[0]}" != "smolvlm_zocl" ]]; then
        fail_check "pre_remove_zocl: expected sole overlay 'smolvlm_zocl', found (${OVL_NAMES[*]:-none})"
    elif (( ${#ZOCL_BOUND[@]} == 0 || ZOCL_BUSY != 0 || ZOCL_UNVERIFIED != 0 )); then
        fail_check "pre_remove_zocl: smolvlm_zocl cannot be verified idle (bound=${#ZOCL_BOUND[@]}, busy=$ZOCL_BUSY, unverified=$ZOCL_UNVERIFIED)"
    else
        pass_check "pre_remove_zocl: sole smolvlm_zocl overlay verified idle (kds_stat refcnt=0); authorized for configfs rmdir (then re-run --phase pre-overlay)"
    fi
elif [[ "$PHASE" == "post-overlay" ]]; then
    if [[ "$ST_VAL" == "operating" ]]; then
        pass_check "fpga_manager: fpga0/state == operating"
    else
        fail_check "fpga_manager: fpga0/state is '$ST_VAL' (expected 'operating'); REFUSING MMIO!"
    fi

    OVL_STAT_FILE="$OVL_ROOT/$OVERLAY_NAME/status"
    OVL_STAT="missing"
    [[ -r "$OVL_STAT_FILE" ]] && OVL_STAT="$(read_trimmed "$OVL_STAT_FILE")"
    if [[ "$OVL_STAT" == "applied" ]]; then
        pass_check "configfs_overlay: overlays/$OVERLAY_NAME/status == applied"
    else
        fail_check "configfs_overlay: overlays/$OVERLAY_NAME/status is '$OVL_STAT' (expected 'applied')"
    fi

    # Verify live DT firmware-name association resolving __symbols__/fpga_full dynamically
    FPGA_SYM_REL="fpga-full"
    if [[ -r "$SYM_DIR/fpga_full" ]]; then
        FPGA_SYM_REL="$(read_trimmed "$SYM_DIR/fpga_full" | sed 's|^/||')"
    fi
    DT_FW_FILE="$SYSFS_ROOT/firmware/devicetree/base/$FPGA_SYM_REL/firmware-name"
    if [[ ! -r "$DT_FW_FILE" ]]; then
        for cand_fw in "$SYSFS_ROOT/firmware/devicetree/base/fpga-full/firmware-name" "$SYSFS_ROOT/firmware/devicetree/base/fpga_full/firmware-name"; do
            [[ -r "$cand_fw" ]] && DT_FW_FILE="$cand_fw" && break
        done
    fi
    if [[ -r "$DT_FW_FILE" ]]; then
        LIVE_FW="$(read_trimmed "$DT_FW_FILE")"
        if [[ "$LIVE_FW" == "$EXPECTED_FIRMWARE" ]]; then
            pass_check "dt_firmware_binding: live DT firmware-name == '$LIVE_FW'"
        else
            fail_check "dt_firmware_binding: live DT firmware-name='$LIVE_FW' != expected '$EXPECTED_FIRMWARE'"
        fi
    else
        fail_check "dt_firmware_binding: missing live DT fpga-full/firmware-name (expected '$EXPECTED_FIRMWARE')"
    fi

    # Verify operational AFI driver binding + live DT 40-bit dma-ranges + config-afi + OpenNPU DT node
    AFI_DRV_OK=0
    if [[ -d "$SYSFS_ROOT/bus/platform/drivers/xlnx,afi-fpga" ]] && ls "$SYSFS_ROOT/bus/platform/drivers/xlnx,afi-fpga"/*afi* >/dev/null 2>&1; then
        AFI_DRV_OK=1
    elif [[ -d "$SYSFS_ROOT/bus/platform/drivers/afi-fpga" ]] && ls "$SYSFS_ROOT/bus/platform/drivers/afi-fpga"/*afi* >/dev/null 2>&1; then
        AFI_DRV_OK=1
    fi
    if (( AFI_DRV_OK == 1 )); then
        pass_check "afi_driver: operational afi-fpga / xlnx,afi-fpga driver binding verified"
    else
        fail_check "afi_driver: missing operational afi-fpga / xlnx,afi-fpga driver binding"
    fi

    DT_CONTRACT_ERR="$("$PYTHON" -B - "$SYSFS_ROOT/firmware/devicetree/base" "$DMA_PORTS" <<'PY'
import struct, sys
from pathlib import Path

dt = Path(sys.argv[1])
dma_ports = int(sys.argv[2])
errs = []
# Dynamically resolve __symbols__/amba (e.g. '/axi' on ZCU102 Linux 5.15, or '/amba')!
amba_sym_p = dt / '__symbols__' / 'amba'
amba_rel = 'amba'
if amba_sym_p.is_file():
    sym_val = amba_sym_p.read_bytes().rstrip(b'\x00').decode('ascii', 'replace').strip().lstrip('/')
    if sym_val and (dt / sym_val).is_dir():
        amba_rel = sym_val
amba = dt / amba_rel
if not amba.is_dir() and (dt / 'axi').is_dir():
    amba = dt / 'axi'
dr_p = amba / 'dma-ranges'
if not dr_p.is_file():
    errs.append(f'missing {amba.name}/dma-ranges')
else:
    raw = dr_p.read_bytes()
    if len(raw) < 24 or len(raw) % 24 != 0:
        errs.append(f'{amba.name}/dma-ranges bad length {len(raw)}')
    else:
        ok_40 = False
        for off in range(0, len(raw), 24):
            vals = struct.unpack('>6I', raw[off:off+24])
            # <0x0 0x0 0x0 0x0 0x100 0x0> -> 1 TiB / 40-bit aperture covering 0..0xFF_FFFF_FFFF
            if vals[0] == 0 and vals[1] == 0 and vals[2] == 0 and vals[3] == 0 and vals[4] >= 0x100:
                ok_40 = True
        if not ok_40:
            errs.append(f'{amba.name}/dma-ranges does not cover 40-bit 0x100_0000_0000 aperture')

afi_p = amba / 'afi0' / 'config-afi'
if not afi_p.is_file():
    errs.append(f'missing {amba.name}/afi0/config-afi')
else:
    raw = afi_p.read_bytes()
    if len(raw) == 0 or len(raw) % 8 != 0:
        errs.append(f'{amba.name}/afi0/config-afi bad length {len(raw)}')
    else:
        pairs = {}
        dup_ids = []
        for i in range(0, len(raw), 8):
            rid, rval = struct.unpack('>II', raw[i:i+8])
            if rid in pairs:
                dup_ids.append(rid)
            pairs[rid] = rval
        if dup_ids:
            errs.append(f'{amba.name}/afi0/config-afi duplicate regids: {dup_ids}')
        required = dict.fromkeys([*range(12), 14], 0)
        bad = [f'{k}:{pairs.get(k)}' for k, v in required.items() if pairs.get(k) != v]
        if set(pairs) != set(required):
            errs.append("unexpected AFI ID set")
        if bad:
            errs.append(f'{amba.name}/afi0/config-afi mismatch on {dma_ports}-port DMA/HPM0: {bad}')

# OpenNPU v1.0 Wire-ABI hardware constant. Accept either UIO binding.
nodes = [amba / f'{name}@a0000000' for name in ('opennpu', 'n1pb')]
nodes = [node for node in nodes if node.is_dir()]
if len(nodes) != 1:
    errs.append(f'expected exactly one OpenNPU DT node under {amba.name}')
else:
    node = nodes[0]
    if (node / 'iommus').exists():
        errs.append(f'{node.name} has unexpected iommus property')
    st_p = node / 'status'
    if not st_p.is_file() or st_p.read_bytes().rstrip(b'\x00').strip() != b'okay':
        errs.append(f'{node.name} status != okay')
print('; '.join(errs))
PY
)"
    if [[ -z "$DT_CONTRACT_ERR" ]]; then
        pass_check "dt_dma_contract: live DT amba/dma-ranges (40-bit), afi0/config-afi (${DMA_PORTS} DMA ports, HPM0=32b), and OpenNPU (0 iommus) verified"
    else
        fail_check "dt_dma_contract: $DT_CONTRACT_ERR"
    fi

    # Count all bindings before rejecting reserved slots, including with --uio.
    UIO_MATCHES=()
    for udir in "$SYSFS_ROOT/class/uio"/uio*; do
        [[ -r "$udir/name" ]] || continue
        if [[ "$(read_trimmed "$udir/name")" =~ ^(opennpu|n1pb)$ ]]; then
            UIO_MATCHES+=("$(basename "$udir")")
        fi
    done
    if (( ${#UIO_MATCHES[@]} == 0 )); then
        fail_check "uio_opennpu: no /sys/class/uio/uio* with an OpenNPU binding"
    elif (( ${#UIO_MATCHES[@]} > 1 )); then
        fail_check "uio_opennpu: AMBIGUOUS multiple OpenNPU UIO devices (${UIO_MATCHES[*]}); REFUSING!"
    elif [[ ! "${UIO_MATCHES[0]}" =~ ^uio([4-9]|[1-9][0-9]+)$ ]]; then
        fail_check "uio_opennpu: reserved or invalid UIO index '${UIO_MATCHES[0]}' (uio0..3 reserved for axi-pmon)"
    else
        UIO_FOUND="${UIO_MATCHES[0]}"
        if [[ "$UIO_ARG" != "auto" && "$UIO_ARG" != "/dev/$UIO_FOUND" ]]; then
            fail_check "uio_opennpu: requested --uio='$UIO_ARG' does NOT match unique OpenNPU device '/dev/$UIO_FOUND'; REFUSING!"
        else
            UDIR="$SYSFS_ROOT/class/uio/$UIO_FOUND"
            UIO_ADDR="$(read_trimmed "$UDIR/maps/map0/addr" | tr 'A-F' 'a-f')"
            UIO_SIZE="$(read_trimmed "$UDIR/maps/map0/size" | tr 'A-F' 'a-f')"
            UIO_OFF="missing"
            [[ -r "$UDIR/maps/map0/offset" ]] && UIO_OFF="$(read_trimmed "$UDIR/maps/map0/offset" | tr 'A-F' 'a-f')"
            DEV_NODE="$DEV_ROOT/$UIO_FOUND"
            if verify_char_devnum "$DEV_NODE" "$UDIR/dev" "uio_opennpu" SELECTED_UIO_DEVNUM; then
                if [[ "$UIO_ADDR" != "0xa0000000" && "$UIO_ADDR" != "0x00000000a0000000" ]]; then
                    fail_check "uio_opennpu: unexpected map0/addr='$UIO_ADDR' (expected 0xa0000000)"
                elif [[ "$UIO_SIZE" != "0x1000" && "$UIO_SIZE" != "0x0000000000001000" ]]; then
                    fail_check "uio_opennpu: unexpected map0/size='$UIO_SIZE' (expected 0x1000)"
                elif [[ "$UIO_OFF" != "0x0" && "$UIO_OFF" != "0x0000000000000000" ]]; then
                    fail_check "uio_opennpu: unexpected map0/offset='$UIO_OFF' (expected 0x0)"
                elif [[ -e "$UDIR/device/iommu_group" ]]; then
                    fail_check "uio_opennpu: unexpected active iommu_group on $UIO_FOUND"
                else
                    SELECTED_UIO="/dev/$UIO_FOUND"
                    pass_check "uio_opennpu: unique $SELECTED_UIO verified (devnum=$SELECTED_UIO_DEVNUM, addr=$UIO_ADDR, size=$UIO_SIZE, offset=$UIO_OFF, 0 iommu_group)"
                fi
            fi
        fi
    fi

    # Verify active memory backend device node + char-device major:minor binding
    if [[ "$BACKEND" == "opennpu_mem" ]]; then
        MDEV="${MEM_DEV_ARG:-$DEV_ROOT/opennpu_mem}"
        MSYS_DEV=""
        for cand_msys in "$SYSFS_ROOT/class/misc/opennpu_mem/dev" "$SYSFS_ROOT/class/opennpu_mem/opennpu_mem/dev"; do
            [[ -r "$cand_msys" ]] && MSYS_DEV="$cand_msys" && break
        done
        SELECTED_MEM_DEVNUM=""
        if [[ -z "$MSYS_DEV" ]]; then
            fail_check "mem_backend: missing sysfs opennpu_mem/dev under $SYSFS_ROOT/class/{misc,opennpu_mem} (load opennpu_mem.ko first!)"
        elif verify_char_devnum "$MDEV" "$MSYS_DEV" "mem_backend_opennpu_mem" SELECTED_MEM_DEVNUM; then
            pass_check "mem_backend: $MDEV verified (devnum=$SELECTED_MEM_DEVNUM, 40-bit 3-pool 16 MiB Segment MMU)"
        fi
    else
        UDEV="${UDMABUF_ARG:-$DEV_ROOT/opennpu-dma}"
        UBASE="$(basename "$UDEV")"
        USYS="$SYSFS_ROOT/class/u-dma-buf/$UBASE"
        if verify_char_devnum "$UDEV" "$USYS/dev" "mem_backend_udmabuf" SELECTED_UDMABUF_DEVNUM; then
            SYNC_OWNER_FILE="$USYS/sync_owner"
            PHYS_FILE="$USYS/phys_addr"
            SIZE_FILE="$USYS/size"
            if [[ ! -r "$SYNC_OWNER_FILE" || ! -r "$PHYS_FILE" || ! -r "$SIZE_FILE" ]]; then
                fail_check "mem_backend: missing/unreadable $USYS/{sync_owner,phys_addr,size}"
            elif [[ "$(read_trimmed "$SYNC_OWNER_FILE")" != "0" ]]; then
                fail_check "mem_backend: $UBASE sync_owner != 0 (active DMA holder!)"
            else
                PVAL="$(read_trimmed "$PHYS_FILE")"
                SVAL="$(read_trimmed "$SIZE_FILE")"
                if ! [[ "$PVAL" =~ ^0x[0-9a-fA-F]+$ ]] || ! is_uint "$SVAL" || (( SVAL == 0 )); then
                    fail_check "mem_backend: invalid $UBASE phys_addr='$PVAL' or size='$SVAL'"
                else
                    pass_check "mem_backend: $UDEV verified (devnum=$SELECTED_UDMABUF_DEVNUM, sync_owner=0, phys=$PVAL, size=$SVAL)"
                fi
            fi
        fi
    fi
fi

# 8. INA226 hwmon rails check (strict ina226* + numeric validation; default 18 rails for power certification)
if (( NO_POWER == 1 )); then
    pass_check "ina226_hwmon: skipped (--no-power functional-only mode)"
else
    HWMON_DIR="${INA226_ROOT_ARG:-$SYSFS_ROOT/class/hwmon}"
    if [[ -d "$HWMON_DIR" ]]; then
        for hdir in "$HWMON_DIR"/hwmon*; do
            [[ -r "$hdir/name" ]] || continue
            hname="$(read_trimmed "$hdir/name")"
            case "$hname" in
                max20751*) continue ;;
                ina226*)
                    VALID_TELEM=0
                    if [[ -r "$hdir/power1_input" ]]; then
                        pv="$(read_trimmed "$hdir/power1_input")"
                        is_uint "$pv" && VALID_TELEM=1
                    elif [[ -r "$hdir/in2_input" && -r "$hdir/curr1_input" ]]; then
                        vv="$(read_trimmed "$hdir/in2_input")"
                        cv="$(read_trimmed "$hdir/curr1_input")"
                        is_uint "$vv" && is_uint "$cv" && VALID_TELEM=1
                    fi
                    if (( VALID_TELEM == 1 )); then
                        INA_RAILS=$((INA_RAILS + 1))
                        INA_RAIL_NAMES+=("$hname")
                    fi
                    ;;
            esac
        done
    fi
    if (( INA_RAILS >= MIN_INA_RAILS )); then
        pass_check "ina226_hwmon: $INA_RAILS valid ina226* rails detected (>= required $MIN_INA_RAILS)"
    else
        fail_check "ina226_hwmon: only $INA_RAILS valid ina226* rails found under $HWMON_DIR (< required $MIN_INA_RAILS); pass --no-power for functional-only mode"
    fi
fi

PASSED_BOOL="true"
EXIT_CODE=0
if (( CHECKS_FAILED > 0 )); then
    PASSED_BOOL="false"
    EXIT_CODE=1
fi

if [[ -n "$JSON_OUT" ]]; then
    mkdir -p "$(dirname "$JSON_OUT")"
    "$PYTHON" -B - "$JSON_OUT" "$PASSED_BOOL" "$PHASE" "$BACKEND" "$OVERLAY_NAME" "$EXPECTED_FIRMWARE" \
        "$SELECTED_UIO" "$SELECTED_UIO_DEVNUM" "$PL0_SRC" "$PL0_HZ" "$INA_RAILS" "$CHECKS_PASSED" "$CHECKS_FAILED" \
        "$(printf '%s\n' "${FAILURES[@]:-}")" "$(printf '%s\n' "${WARNINGS[@]:-}")" "$(printf '%s\n' "${INA_RAIL_NAMES[@]:-}")" <<'PY'
import json, os, sys
from pathlib import Path

out_p = Path(sys.argv[1])
doc = dict(
    schema='opennpu.zcu102.preflight.v1',
    passed=(sys.argv[2] == 'true'),
    phase=sys.argv[3],
    backend=sys.argv[4],
    overlay_name=sys.argv[5],
    expected_firmware=sys.argv[6],
    selected_uio=sys.argv[7] or None,
    selected_uio_devnum=sys.argv[8] or None,
    pl0_source=sys.argv[9],
    pl0_ref_hz=int(sys.argv[10]),
    ina226_rails=int(sys.argv[11]),
    ina226_rail_names=[x for x in sys.argv[16].splitlines() if x],
    checks_passed=int(sys.argv[12]),
    checks_failed=int(sys.argv[13]),
    failures=[x for x in sys.argv[14].splitlines() if x],
    warnings=[x for x in sys.argv[15].splitlines() if x],
)
tmp_p = out_p.with_suffix(out_p.suffix + f'.tmp.{os.getpid()}')
tmp_p.write_text(json.dumps(doc, indent=2) + '\n', encoding='utf-8')
os.replace(tmp_p, out_p)
PY
fi

echo "ZCU102 PREFLIGHT ($PHASE / $BACKEND): passed=$PASSED_BOOL | checks=$CHECKS_PASSED/$((CHECKS_PASSED + CHECKS_FAILED)) | pl0_ref=${PL0_HZ}Hz ($PL0_SRC) | ina226_rails=$INA_RAILS | uio=${SELECTED_UIO:-none} (${SELECTED_UIO_DEVNUM:-none})"
exit "$EXIT_CODE"
