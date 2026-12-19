#!/usr/bin/env python3
"""Check OpenNPU ownership and idle state before a zero-reboot ZCU102 teardown."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import fcntl
import json
import mmap
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tempfile
import uuid

from board_permissions import restore
from deployment_record import (
    CLOCK_PROFILES,
    FIRMWARE,
    PINNED_FIRMWARE,
    SCHEMA,
    default_state_dir,
    is_sha256_hex,
    lock_file,
    parse_firmware_profile,
    sha,
)


def acquire_and_check(sysfs_root: Path, dev_root: Path) -> int:
    # OpenNPU v1.0 Wire-ABI hardware constant. Accept the deployed UIO alias.
    matches = []
    for name_path in sorted((sysfs_root / 'class/uio').glob('uio*/name')):
        try:
            if name_path.read_text(encoding='ascii').strip() in ('opennpu', 'n1pb'):
                matches.append(name_path)
        except OSError as exc:
            raise RuntimeError(f'cannot inspect {name_path}: {exc}') from exc
    if len(matches) != 1:
        raise RuntimeError(f'expected exactly one OpenNPU UIO device, found {len(matches)}')

    sysfs_uio = matches[0].parent.name
    if not sysfs_uio.startswith('uio') or not sysfs_uio[3:].isdigit():
        raise RuntimeError(f'unexpected UIO sysfs path {sysfs_uio}')
    if int(sysfs_uio[3:]) < 4:
        raise RuntimeError('refusing reserved UIO index')
    device = dev_root / sysfs_uio
    st = device.lstat()
    if not stat.S_ISCHR(st.st_mode):
        raise RuntimeError(f'{device} is not a character device')
    devnum_path = matches[0].parent / 'dev'
    major_s, minor_s = devnum_path.read_text(encoding='ascii').strip().split(':', 1)
    if (os.major(st.st_rdev), os.minor(st.st_rdev)) != (int(major_s), int(minor_s)):
        raise RuntimeError(f'{device} major:minor does not match {devnum_path}')

    maps = matches[0].parent / 'maps/map0'
    addr = int((maps / 'addr').read_text(encoding='ascii').strip(), 0)
    size = int((maps / 'size').read_text(encoding='ascii').strip(), 0)
    offset = int((maps / 'offset').read_text(encoding='ascii').strip(), 0)
    if (addr, size, offset) != (0xA0000000, 0x1000, 0):
        raise RuntimeError(f'UIO map0 identity mismatch: addr={addr:#x}, size={size:#x}, offset={offset:#x}')
    if sys.byteorder != 'little':
        raise RuntimeError('CSR guard requires the little-endian ZCU102 userspace')

    fd = os.open(device, os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        opened = os.fstat(fd)
        if not stat.S_ISCHR(opened.st_mode) or opened.st_rdev != st.st_rdev:
            raise RuntimeError('opened UIO device identity changed during validation')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError('OpenNPU UIO is locked by an active hardware client') from exc
        with mmap.mmap(fd, 0x1000, access=mmap.ACCESS_READ) as regs:
            read = lambda off: struct.unpack_from('<I', regs, off)[0]
            magic, ident, cap = read(0x014), read(0x100), read(0x104)
            status, done, diag, mmu_status = read(0x004), read(0x00C), read(0x098), read(0x10C)
            # OpenNPU v1.0 Wire-ABI hardware constant
            if (magic, ident, cap) != (0x4E315042, 0x4E324D55, 0x64280100):
                raise RuntimeError(f'CSR identity mismatch: MAGIC={magic:#010x} ID={ident:#010x} CAP={cap:#010x}')
            if status != 0 or done != 0 or diag != 0 or mmu_status != 0x400:
                raise RuntimeError(
                    f'CSR is not clean idle: STATUS={status:#x} DONE_STATUS={done:#x} '
                    f'FIRST_ERR_DIAG={diag:#x} MMU_STATUS={mmu_status:#x}'
                )
    except BaseException:
        os.close(fd)
        raise
    return fd


def require_quiescence(proc: Path, sysfs: Path) -> None:
    # Linux exposes at most 15 bytes of a task name in /proc/<pid>/comm.
    binaries = {'opennpu-run', 'opennpu-chain', 'opennpu-llama'}
    comms = {name[:15] for name in binaries}
    for process in proc.iterdir():
        if not process.name.isdigit():
            continue
        try:
            comm = (process / 'comm').read_text(errors='replace').strip()
            if comm in comms:
                raise RuntimeError(f'active hardware client {comm}')
            argv = (process / 'cmdline').read_bytes().split(b'\0', 1)
            if os.path.basename(os.fsdecode(argv[0])) in binaries:
                raise RuntimeError('active OpenNPU command')
        except FileNotFoundError:
            if process.exists():
                raise
    mod_lines = [line.split() for line in (proc / 'modules').read_text().splitlines() if line.strip()]
    modules = {parts[0]: parts for parts in mod_lines}
    if 'opennpu_mem' not in modules:
        raise RuntimeError('owned memory driver missing')
    mem_parts = modules['opennpu_mem']
    if len(mem_parts) < 3 or not mem_parts[2].isdigit() or int(mem_parts[2]) != 0:
        raise RuntimeError(f'owned memory driver still in use (refcnt={mem_parts[2] if len(mem_parts) >= 3 else "?"})')
    if set(modules).intersection({'u_dma_buf', 'u-dma-buf'}):
        owners = [sysfs / 'class/u-dma-buf' / name / 'sync_owner'
                  for name in ('opennpu-dma', 'n1pb-dma')]
        active = [path for path in owners if path.exists()]
        if len(active) != 1 or active[0].read_text().strip() != '0':
            raise RuntimeError('unknown or active DMA owner')


def validate(state: Path, proc: Path, sysfs: Path, cfg: Path, fw: Path, synthetic: bool) -> str:
    for parent in (state, state / 'markers'):
        for name in ('dma_uncertain.marker', 'dma_uncertain.json'):
            if os.path.lexists(parent / name):
                raise RuntimeError('unresolved DMA quarantine')
    record = state / 'deployment_record.json'
    if record.is_symlink() or not record.is_file():
        raise RuntimeError('missing or unsafe deployment record')
    doc = json.loads(record.read_text())
    boot = str(uuid.UUID((proc / 'sys/kernel/random/boot_id').read_text().strip()))
    fw_name = doc.get('firmware_name')
    if not isinstance(fw_name, str):
        raise RuntimeError('missing firmware_name in deployment record')
    try:
        profile = parse_firmware_profile(fw_name)
    except ValueError as exc:
        raise RuntimeError(f'unsupported firmware profile in deployment record: {exc}') from exc
    bit_sha = doc.get('bit_bin_sha256')
    pinned = PINNED_FIRMWARE.get(profile)
    prof_field = doc.get('shell_profile_mhz')
    mhz_field = doc.get('board_mhz')
    if (doc.get('schema') != SCHEMA or doc.get('deployed_by_opennpu') is not True
            or doc.get('boot_id') != boot or doc.get('synthetic') is not synthetic
            or doc.get('overlay_name') != 'opennpu'
            or doc.get('firmware_installed_by_deployment') is not True
            or doc.get('modules_loaded_by_deployment') != ['opennpu_mem']
            or not is_sha256_hex(bit_sha)
            or (pinned is not None and bit_sha != pinned['sha256'])
            or (prof_field is not None and prof_field != profile)
            or (mhz_field is not None and mhz_field != CLOCK_PROFILES[profile])
            or sha(fw / fw_name) != bit_sha):
        raise RuntimeError('stale or unowned deployment, or firmware digest mismatch')
    overlays = cfg / 'device-tree/overlays'
    if ([p.name for p in overlays.iterdir() if p.is_dir()] != ['opennpu']
            or (overlays / 'opennpu/status').read_text().strip() != 'applied'):
        raise RuntimeError('unexpected overlay inventory or status')
    require_quiescence(proc, sysfs)
    return fw_name


def teardown(state: Path, proc: Path, sysfs: Path, cfg: Path, fw: Path,
             restore_image: bytes | None) -> None:
    # The lifecycle and directory locks outlive the UIO mapping. ConfigFS
    # needs all open references to be released before removing the overlay.
    with state_dir_lock(state), lock_file(state / 'hw.lock'):
        fw_name = validate(state, proc, sysfs, cfg, fw, False)
        fd = acquire_and_check(sysfs, Path('/dev'))
        try:
            print('1. Verified ownership, quiescence and clean idle CSRs', flush=True)
            permissions = state / 'device_permissions.json'
            if permissions.exists():
                restore(permissions)
        finally:
            os.close(fd)
        overlays = cfg / 'device-tree/overlays'
        (overlays / 'opennpu').rmdir()
        print('2. Removed OpenNPU overlay', flush=True)
        subprocess.run(['rmmod', 'opennpu_mem'], check=True)
        print('3. Unloaded OpenNPU memory driver', flush=True)
        (fw / fw_name).unlink()
        (state / 'deployment_record.json').unlink()
        permissions.unlink(missing_ok=True)
        print('4. Retired owned firmware and deployment record', flush=True)
        if restore_image is not None:
            original = overlays / 'smolvlm_zocl'
            original.mkdir()
            (original / 'dtbo').write_bytes(restore_image)
            if (original / 'status').read_text().strip() != 'applied':
                raise RuntimeError('restoration did not reach applied state')
        print('5. Restored requested overlay' if restore_image else '5. No overlay restoration requested')


@contextmanager
def state_dir_lock(state: Path):
    fd = os.open(state, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--execute', action='store_true')
    parser.add_argument('--restore-zocl-dtso', type=Path)
    args = parser.parse_args()
    state = default_state_dir()
    synthetic = os.environ.get('ALLOW_SYNTHETIC_ROOTS_FOR_TEST') == '1'
    if args.execute and (synthetic or os.geteuid() != 0):
        parser.error('execution requires a root shell on the board')
    if synthetic:
        roots = [Path(os.environ[key]) for key in ('PROC_ROOT', 'SYSFS_ROOT', 'CONFIGFS_ROOT', 'FIRMWARE_DIR')]
    else:
        roots = [Path('/proc'), Path('/sys'), Path('/sys/kernel/config'), Path('/lib/firmware')]
    if not args.execute:
        validate(state, *roots, synthetic)
        print('Validated deployment and idle clients without accessing MMIO')
        return 0
    if state not in (Path('/run/opennpu'), Path('/run/lock/opennpu')) or state.resolve() != state:
        raise RuntimeError('unsafe lifecycle directory')
    for path, mode in ((state, 0o755), (state / 'deployment_record.json', 0o644),
                       (state / 'device_permissions.json', 0o644)):
        if path.name == 'device_permissions.json' and not os.path.lexists(path):
            continue
        st = path.lstat()
        if ((st.st_uid, st.st_gid, stat.S_IMODE(st.st_mode)) != (0, 0, mode)
                or (path != state and not stat.S_ISREG(st.st_mode))):
            raise RuntimeError(f'unsafe {path}')
    lock = (state / 'hw.lock').lstat()
    if not stat.S_ISREG(lock.st_mode) or lock.st_nlink != 1 or stat.S_IMODE(lock.st_mode) != 0o600:
        raise RuntimeError('unsafe lifecycle lock')
    if not stat.S_ISDIR((state / 'markers').lstat().st_mode):
        raise RuntimeError('unsafe marker directory')
    image = None
    if args.restore_zocl_dtso:
        with tempfile.TemporaryDirectory(dir=state) as work:
            dtbo = Path(work) / 'restore.dtbo'
            subprocess.run(['dtc', '-@', '-I', 'dts', '-O', 'dtb', '-o', dtbo, args.restore_zocl_dtso], check=True)
            image = dtbo.read_bytes()
            if not image:
                raise RuntimeError('empty overlay restoration file')
    teardown(state, *roots, image)
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, KeyError, TypeError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        sys.exit(f'Teardown stopped. Preserve state and examine the last completed step. {exc}')
