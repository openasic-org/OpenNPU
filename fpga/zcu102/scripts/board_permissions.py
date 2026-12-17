#!/usr/bin/env python3
"""Record and restore only identity-matched character-device permissions."""
from __future__ import annotations
import argparse
import json
import re
from contextlib import ExitStack
import os
from pathlib import Path
import stat
import tempfile


def read_device(path: Path) -> dict:
    if path.is_symlink():
        raise ValueError(f'refusing device symlink {path}')
    st = path.stat()
    if not stat.S_ISCHR(st.st_mode):
        raise ValueError(f'expected character device {path}')
    return dict(path=str(path), major=os.major(st.st_rdev), minor=os.minor(st.st_rdev),
                uid=st.st_uid, gid=st.st_gid, mode=stat.S_IMODE(st.st_mode))


def record(path: Path, devices: list[Path]) -> None:
    rows = [read_device(d) for d in devices]
    if len({(x['major'], x['minor']) for x in rows}) != len(rows):
        raise ValueError('duplicate device identity')
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.device-permissions-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(dict(schema='opennpu.device_permissions.v1', devices=rows), stream, indent=2)
            stream.write('\n')
            stream.flush()
            os.fchmod(stream.fileno(), 0o644)
            os.fsync(stream.fileno())
        os.replace(tmp, path)
        dfd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        Path(tmp).unlink(missing_ok=True)


def update(path: Path, uid: int | None = None, gid: int | None = None) -> None:
    """Pin both device inodes before changing either one's permissions."""
    doc = json.loads(path.read_text(encoding='utf-8'))
    if doc.get('schema') != 'opennpu.device_permissions.v1' or not isinstance(doc.get('devices'), list):
        raise ValueError('invalid device permission record')
    rows = doc['devices']
    if (len(rows) != 2 or not re.fullmatch(r'/dev/uio(?:[4-9]|[1-9][0-9]+)', rows[0]['path'])
            or rows[1]['path'] != '/dev/opennpu_mem'):
        raise ValueError('expected one non-monitor UIO and the OpenNPU memory device')
    if uid is not None and (uid <= 0 or gid is None or gid < 0):
        raise ValueError('expected non-root login and primary group')
    with ExitStack() as stack:
        live = []
        for row in rows:
            device = Path(row['path'])
            fd = os.open(device, os.O_PATH | os.O_NOFOLLOW | os.O_CLOEXEC)
            stack.callback(os.close, fd)
            st = os.fstat(fd)
            if (not stat.S_ISCHR(st.st_mode) or
                    (os.major(st.st_rdev), os.minor(st.st_rdev)) != (row['major'], row['minor'])):
                raise ValueError(f'device identity changed for {device}')
            if device.name.startswith('uio'):
                sysdev = Path('/sys/class/uio') / device.name
                if (sysdev / 'name').read_text().strip() not in ('opennpu', 'n1pb'):
                    raise ValueError('unexpected UIO name')
            else:
                sysdev = Path('/sys/class/misc/opennpu_mem')
                if not sysdev.is_dir():
                    sysdev = Path('/sys/class/opennpu_mem/opennpu_mem')
            if (sysdev / 'dev').read_text().strip() != f"{row['major']}:{row['minor']}":
                raise ValueError(f'sysfs device mismatch for {device}')
            live.append((f'/proc/self/fd/{fd}', row))
        for target, row in live:
            if uid is None:
                os.chown(target, row['uid'], row['gid'])
                os.chmod(target, row['mode'])
            else:
                os.chown(target, uid, gid)
                os.chmod(target, 0o660)


def restore(path: Path) -> None:
    update(path)


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('record')
    p.add_argument('--out', type=Path, required=True)
    p.add_argument('devices', nargs='+', type=Path)
    p = sub.add_parser('delegate')
    p.add_argument('record', type=Path)
    p.add_argument('--uid', required=True, type=int)
    p.add_argument('--gid', required=True, type=int)
    p = sub.add_parser('restore')
    p.add_argument('record', type=Path)
    args = parser.parse_args()
    try:
        if args.cmd == 'record':
            record(args.out, args.devices)
        elif args.cmd == 'delegate':
            update(args.record, args.uid, args.gid)
        else:
            restore(args.record)
    except (OSError, KeyError, TypeError, ValueError) as exc:
        parser.error(str(exc))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

