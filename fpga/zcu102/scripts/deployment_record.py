#!/usr/bin/env python3
"""Publish the teardown ownership record after firmware and overlay installation.

Invoke only for firmware copied and a opennpu_mem module loaded by this
deployment. This command does not install anything or retire older records.
"""
from __future__ import annotations

import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import uuid

FIRMWARE = 'opennpu-zcu102-140m.bit.bin'
SHA256 = '09096be36c10609753163b61666f8b7bc81cadc5b293ece2e9da381edf6a51d0'
SIZE = 26510780
SCHEMA = 'opennpu.deployment.v1'
DEFAULT_FREQ_PROFILE = 140
MAX_BITSTREAM_BYTES = 64 * 1024 * 1024
BITSTREAM_SYNC_WORD = bytes.fromhex('665599aa')
CLOCK_PROFILES = {
    125: 124.988,
    140: 139.986,
    150: 149.985,
    160: 159.984,
    166: 166.650,
    170: 169.983,
}
PINNED_FIRMWARE = {
    140: dict(firmware=FIRMWARE, sha256=SHA256, bytes=SIZE),
}
FIRMWARE_RE = re.compile(r'^opennpu-zcu102-(125|140|150|160|166|170)m\.bit\.bin$')
DTSI_RE = re.compile(
    r'^(?:opennpu-zcu102-6port(?:-(125|140|150|160|166|170)m)?|pl-amba-40bit-6port-(125|140|150|160|166|170)m-nofclk)\.dtsi$'
)


def is_sha256_hex(value: str | None) -> bool:
    return isinstance(value, str) and bool(re.fullmatch(r'[0-9a-f]{64}', value)) and len(set(value)) > 1


def firmware_for_profile(profile: int) -> str:
    if profile not in CLOCK_PROFILES:
        raise ValueError(f'Unsupported frequency profile {profile!r} (expected one of {sorted(CLOCK_PROFILES)})')
    return f'opennpu-zcu102-{profile}m.bit.bin'


def parse_firmware_profile(name: str) -> int:
    m = FIRMWARE_RE.fullmatch(name)
    if not m:
        raise ValueError(f'Unsupported ZCU102 firmware name: {name!r}')
    return int(m.group(1))


def resolve_profile(firmware_name: str, freq_profile: int | None = None) -> tuple[int, str, float]:
    inferred = parse_firmware_profile(firmware_name)
    if freq_profile is not None:
        if freq_profile not in CLOCK_PROFILES or freq_profile != inferred:
            raise ValueError(f'Frequency profile {freq_profile} disagrees with firmware {firmware_name!r}')
    return inferred, firmware_for_profile(inferred), CLOCK_PROFILES[inferred]


def verify_assets(
    bit: Path,
    dtsi: Path,
    *,
    firmware_name: str | None = None,
    freq_profile: int | None = None,
    expected_bit_sha256: str | None = None,
) -> tuple[int, str, float, str]:
    fw_name = firmware_name or bit.name
    profile, expected_fw, board_mhz = resolve_profile(fw_name, freq_profile)
    if bit.name != expected_fw or bit.is_symlink() or not bit.is_file():
        raise ValueError(f'Expected regular OpenNPU {profile} MHz ZCU102 firmware ({expected_fw})')
    bit_size = bit.stat().st_size
    if bit_size <= 0 or bit_size > MAX_BITSTREAM_BYTES:
        raise ValueError(f'Invalid ZCU102 bitstream size ({bit_size} bytes)')
    with bit.open('rb') as src:
        head = src.read(256)
    if BITSTREAM_SYNC_WORD not in head:
        raise ValueError(f'Missing Xilinx UltraScale+ bitstream sync word (665599aa) in {bit.name}')
    bit_hash = sha(bit)
    norm_exp = expected_bit_sha256.lower() if isinstance(expected_bit_sha256, str) and expected_bit_sha256 else None
    if norm_exp is not None and not is_sha256_hex(norm_exp):
        raise ValueError(f'Invalid --expected-bit-sha256: {expected_bit_sha256!r}')
    pinned = PINNED_FIRMWARE.get(profile)
    if pinned is not None:
        if bit_size != pinned['bytes'] or bit_hash != pinned['sha256']:
            raise ValueError(f'Expected the pinned OpenNPU {profile} MHz ZCU102 firmware')
        if norm_exp is not None and norm_exp != pinned['sha256']:
            raise ValueError(f'--expected-bit-sha256 conflicts with pinned {profile} MHz release firmware')
    else:
        if norm_exp is None:
            raise ValueError(f'Profile {profile} MHz requires explicit --expected-bit-sha256')
        if bit_hash != norm_exp:
            raise ValueError(f'Bitstream SHA-256 mismatch for {profile} MHz ({bit_hash} != {norm_exp})')
    if not DTSI_RE.fullmatch(dtsi.name) or not dtsi.is_file() or dtsi.is_symlink():
        raise ValueError('Expected the OpenNPU six-port overlay source')
    source = re.sub(r'/\*.*?\*/|//[^\n]*', '', dtsi.read_text(), flags=re.S)

    def cells(name: str) -> list[int]:
        values = re.findall(rf'(?<![\w,-]){name}\s*=\s*([^;]*);', source)
        if len(values) != 1:
            raise ValueError(f'Expected one {name} property')
        return [int(v, 0) for v in re.split(r'[\s,<>]+', values[0]) if v]

    if (re.findall(r'firmware-name\s*=\s*"([^"]+)"', source) != [expected_fw]
            or re.search(r'\b(?:fclk0|clocking0|iommus)\b', source)
            or cells('dma-ranges') != [0, 0, 0, 0, 0x100, 0]
            or cells('reg') != [0, 0xa0000000, 0, 0x1000]
            or cells('config-afi') != [v for i in (*range(12), 14) for v in (i, 0)]
            or cells('alloc-ranges') != [0, 0, 0, 0x7ff00000]
            or len(re.findall(r'compatible\s*=\s*"xlnx,afi-fpga"', source)) != 1
            or not re.search(r'compatible\s*=\s*"generic-uio"', source)
            or not re.search(r'(?:opennpu|n1pb)@a0000000\s*\{', source)):
        raise ValueError('Invalid six-port ZCU102 overlay contract')
    return profile, expected_fw, board_mhz, bit_hash


def default_state_dir() -> Path:
    state = Path(os.environ.get('OPENNPU_STATE_DIR') or '/run/opennpu')
    if not state.is_absolute():
        raise ValueError('OPENNPU_STATE_DIR must be absolute')
    return state


def lock_file(path: Path):
    inherited = os.environ.get('OPENNPU_HW_LOCK_FD')
    if inherited is None:
        fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    else:
        fd = os.dup(int(inherited))
    lock = os.fdopen(fd, 'ab')
    try:
        if path.is_symlink() or not path.is_file() or not os.path.samefile(path, fd):
            raise ValueError('Incorrect deployment lock descriptor')
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return lock
    except BaseException:
        lock.close()
        raise


def sha(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'Expected regular file {path}')
    digest = hashlib.sha256()
    with path.open('rb') as src:
        for data in iter(lambda: src.read(1 << 20), b''):
            digest.update(data)
    return digest.hexdigest()


def verify_deployment(args: argparse.Namespace, synthetic: bool) -> dict:
    def root(key: str, native: str) -> Path:
        return Path(os.environ[key] if synthetic else native)

    fw = args.firmware_name
    if args.overlay_name != 'opennpu':
        raise ValueError('Unexpected overlay name')
    profile, expected_fw, board_mhz, bit_hash = verify_assets(
        args.bit_bin,
        args.dtsi,
        firmware_name=fw,
        freq_profile=args.freq_profile,
        expected_bit_sha256=args.expected_bit_sha256,
    )
    dtsi_hash = sha(args.dtsi)
    if sha(root('FIRMWARE_DIR', '/lib/firmware') / expected_fw) != bit_hash:
        raise ValueError('Installed firmware content differs')
    cfg = root('CONFIGFS_ROOT', '/sys/kernel/config')
    status = cfg / 'device-tree' / 'overlays' / args.overlay_name / 'status'
    if status.read_text().strip() != 'applied':
        raise ValueError('Expected applied overlay')
    proc = root('PROC_ROOT', '/proc')
    if not any(line.startswith('opennpu_mem ') for line in (proc / 'modules').read_text().splitlines()):
        raise ValueError('Expected loaded opennpu_mem module')
    boot = str(uuid.UUID((proc / 'sys/kernel/random/boot_id').read_text().strip()))
    return dict(
        schema=SCHEMA,
        deployed_by_opennpu=True,
        overlay_name=args.overlay_name,
        firmware_name=expected_fw,
        shell_profile_mhz=profile,
        board_mhz=board_mhz,
        bit_bin_sha256=bit_hash,
        dtsi_sha256=dtsi_hash,
        dtsi_name=args.dtsi.name,
        firmware_installed_by_deployment=args.firmware_copied_by_us,
        modules_loaded_by_deployment=['opennpu_mem'],
        module_loaded_by_us=args.module_loaded_by_us,
        firmware_copied_by_us=args.firmware_copied_by_us,
        boot_id=boot,
        timestamp=datetime.datetime.now(datetime.timezone.utc).isoformat(),
        synthetic=synthetic,
    )


def publish(args: argparse.Namespace) -> Path:
    synthetic = os.environ.get('ALLOW_SYNTHETIC_ROOTS_FOR_TEST') == '1'
    if synthetic != (args.state_dir is not None):
        raise ValueError('Synthetic roots and explicit test-only --state-dir must be used together')
    state = args.state_dir if synthetic else default_state_dir()
    if not synthetic and (os.geteuid() != 0 or state.is_symlink() or
                          state.stat().st_uid != 0 or (state.stat().st_mode & 0o7777) != 0o755):
        raise ValueError('Expected root-owned deployment directory with mode 0755')
    if synthetic:
        state.mkdir(parents=True, exist_ok=True, mode=0o755)
    target = state / 'deployment_record.json'
    with lock_file(state / 'hw.lock'):
        if target.exists():
            raise FileExistsError('Deployment record already exists')
        if any(os.path.lexists(d / f) for d in (state, state / 'markers') for f in ('dma_uncertain.json', 'dma_uncertain.marker')):
            raise ValueError('Existing DMA state must be resolved before deployment')
        record = verify_deployment(args, synthetic)
        tmp = tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=state, delete=False)
        try:
            with tmp:
                json.dump(record, tmp, indent=2)
                tmp.write('\n')
                tmp.flush()
                os.fchmod(tmp.fileno(), 0o644)
                os.fsync(tmp.fileno())
            os.link(tmp.name, target)  # Atomically publish only if still absent.
        finally:
            Path(tmp.name).unlink(missing_ok=True)
        fd = os.open(state, os.O_DIRECTORY | os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    return target


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    ap.add_argument('--overlay-name', default='opennpu')
    ap.add_argument('--firmware-name', required=True)
    ap.add_argument('--freq-profile', type=int, choices=sorted(CLOCK_PROFILES),
                    help='Shell frequency profile in MHz (default: inferred from --firmware-name)')
    ap.add_argument('--expected-bit-sha256', help='Expected 64-hex SHA-256 (required for non-140M profiles)')
    ap.add_argument('--bit-bin', type=Path, required=True)
    ap.add_argument('--dtsi', type=Path, required=True)
    ap.add_argument('--check-assets', action='store_true')
    ap.add_argument('--module-loaded-by-us', action='store_true')
    ap.add_argument('--firmware-copied-by-us', action='store_true')
    ap.add_argument('--state-dir', type=Path, help='Only for explicitly synthetic test roots')
    args = ap.parse_args()
    try:
        if args.check_assets:
            verify_assets(
                args.bit_bin,
                args.dtsi,
                firmware_name=args.firmware_name,
                freq_profile=args.freq_profile,
                expected_bit_sha256=args.expected_bit_sha256,
            )
        elif args.module_loaded_by_us and args.firmware_copied_by_us:
            print(publish(args))
        else:
            raise ValueError('Refusing to publish a deployment without explicit ownership')
    except (OSError, KeyError, ValueError, TypeError) as exc:
        print(f'Cannot publish ownership record ({exc})', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
