#!/usr/bin/env python3
"""Shared receipt, file identity and physical measurement checks for the six-port bundle."""
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import stat
import tempfile

from ..isa.profile import COMPAT_PROFILE, normalize_profile, DEFAULT_PROFILE
from .runners import ROOT, RUNTIME


FINAL_NAME = "FINAL_MANIFEST.json"
FINAL_SCHEMA = "opennpu.final_bitstream.v1"
OPENNPU_UIO_COMPAT_NAMES = {"opennpu", "n1pb"}
CLOCKS = {125: 124.988, 140: 139.986, 150: 149.985, 160: 159.984, 166: 166.650}


def resolve_uio_path(uio_arg="auto", mock=False, uio_sys=Path("/sys/class/uio")):
    """Resolve one six-port UIO device and bind its device number and register map."""
    if mock:
        device = "/dev/uio4" if uio_arg == "auto" else uio_arg
    else:
        matches = []
        for entry in Path(uio_sys).glob('uio*'):
            name = entry / "name"
            if name.is_file() and name.read_text().strip() in OPENNPU_UIO_COMPAT_NAMES:
                matches.append(entry)
        if len(matches) != 1:
            raise RuntimeError(f"expected exactly one OpenNPU UIO device, found {len(matches)}")
        entry = matches[0]
        device = f"/dev/{entry.name}"
    if not re.fullmatch(r"/dev/uio(?:[4-9]|[1-9][0-9]+)", device) or uio_arg not in ("auto", device):
        raise RuntimeError("reserved or mismatched UIO device (uio0..3 reserved for axi-pmon)")
    if not mock:
        mapping = entry / "maps/map0"
        address, size = (int((mapping / key).read_text(), 0) for key in ("addr", "size"))
        if (address, size) != (0xA0000000, 0x1000):
            raise RuntimeError("unexpected UIO address or length")
        major, minor = map(int, (entry / "dev").read_text().strip().split(":"))
        info = os.stat(device, follow_symlinks=False)
        if not stat.S_ISCHR(info.st_mode) or info.st_rdev != os.makedev(major, minor):
            raise RuntimeError("UIO character device does not match sysfs")
    return device


def read_json(path):
    def reject(v):
        raise ValueError(f'nonfinite JSON number {v}')
    def unique(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError('duplicate JSON key')
        return result
    doc = json.loads(Path(path).read_bytes(), parse_constant=reject, object_pairs_hook=unique)
    if not isinstance(doc, dict):
        raise ValueError(f'expected object in {path}')
    return doc


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for chunk in iter(lambda: f.read(1048576), b''):
            h.update(chunk)
    return h.hexdigest()


def is_digest(value):
    return isinstance(value, str) and bool(re.fullmatch('[0-9a-f]{64}', value)) and len(set(value)) > 1


def checked_file(root, spec):
    base = Path(root).resolve()
    name = spec['path']
    if not isinstance(name, str) or Path(name).is_absolute() or '..' in Path(name).parts:
        raise ValueError('relative artifact path required')
    p = (base / name).resolve(strict=True)
    if not p.is_relative_to(base) or not p.is_file() or digest(p) != spec['sha256']:
        raise ValueError(f'artifact mismatch {name}')
    if 'bytes' in spec and spec['bytes'] != p.stat().st_size:
        raise ValueError(f'size mismatch {name}')
    return p


def write_json(path, doc, *, exclusive=False):
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, prefix='.' + target.name + '.', delete=False) as stream:
        tmp = Path(stream.name)
        try:
            stream.write((json.dumps(doc, allow_nan=False, indent=2)+'\n').encode())
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()
            if exclusive:
                os.link(tmp, target)
            else:
                os.replace(tmp, target)
        finally:
            tmp.unlink(missing_ok=True)
    fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def positive(value):
    return type(value) in (float, int) and math.isfinite(value) and value > 0


def require_native(path):
    if platform.machine().lower() in ('aarch64', 'arm64'):
        with Path(path).open('rb') as f:
            hdr = f.read(20)
        if hdr[:6] != b'\x7fELF\x02\x01' or int.from_bytes(hdr[18:20], 'little') != 183:
            raise ValueError('Expected ELF64 AArch64 runner. Rebuild with make clean && make.')


def load_final(path):
    """Validate the release and convert only its deployment fields to the previous fleet schema."""
    path = Path(path)
    doc = read_json(path)
    if ((doc.get('schema') != FINAL_SCHEMA and digest(path) != SEALED['deployment_manifest_sha256']) or doc.get('dma_ports', doc.get('ports')) != 6 or doc.get('pa_w') != 40
            or normalize_profile(doc.get('hw_profile')) != DEFAULT_PROFILE):
        raise ValueError('Expected a six-port 40-bit final manifest')
    clock = doc.get('board_mhz')
    profile = doc.get('shell_profile_mhz')
    bit = doc['bitstream']
    expected = (COMPAT_FIRMWARE.format(profile=profile) if doc['hw_profile'] == COMPAT_PROFILE
                else f'opennpu-zcu102-{profile}m.bit.bin')
    if (type(profile) is not int or profile not in CLOCKS or clock != CLOCKS[profile]
            or doc.get('fast_mhz') != round(2*clock, 4) or bit['firmware_name'] != expected):
        raise ValueError('firmware profile and signed clocks disagree')
    files = {}
    signer = doc.get('signoff_checker')
    fields = [('bitstream', 'bit_bin'), ('dtsi', 'dtsi_overlay')]
    if signer is not None:
        fields.append(('signoff_checker', 'signoff_receipt'))
    for field, legacy in fields:
        f = checked_file(path.parent, doc[field])
        files[legacy] = dict(path=doc[field]['path'], sha256=doc[field]['sha256'], bytes=f.stat().st_size)
    if signer is None:
        if digest(path) != SEALED['deployment_manifest_sha256']:
            raise ValueError('unsigned deployment manifest')
    else:
        checker = read_json(path.parent / files['signoff_receipt']['path'])
        if (checker.get('passed') is not True
                or checker['bitbin']['sha256'] != bit['sha256']
                or checker['dtsi']['sha256'] != doc['dtsi']['sha256']
                or checker['dtsi']['firmware_name'] != expected
                or signer['c14_summary']['passed'] is not True
                or not is_digest(bit['routed_dcp_sha256'])
                or bit['bitstream_usr_access'].lower() != '0x'+bit['routed_dcp_sha256'][:8]):
            raise ValueError('unbound bitstream, DTSI, checkpoint or checker result')
    if Path(bit['path']).name != expected:
        raise ValueError('unexpected firmware filename')
    return dict(status='ATTACHED_SIGNED_40BIT', firmware_name=expected, board_mhz=clock,
                dma_ports=6, pa_w=40, **files)


def provenance(root, clock, mock, runner_sha=None, *, build_shas=None):
    p = Path(os.getenv("OPENNPU_FINAL_MANIFEST", Path(root) / FINAL_NAME))
    if mock or (build_shas is None and not p.is_file()):
        return dict(deployment_manifest_sha256=None, bitstream_sha256=None)
    s = load_final(p)
    if clock != s['board_mhz']:
        raise ValueError('use the exact calibrated --clock-mhz in the final manifest')
    if build_shas is not None:
        if not is_digest(runner_sha):
            raise ValueError('missing chain SHA-256')
        verified_final(p)
        record = verify_build(build_shas, runner_sha)
        return dict(provenance='zcu102_real_silicon', build_shas_sha256=digest(build_shas),
                    **{k: record[k] for k in ('deployment_manifest_sha256', 'bitstream_sha256',
                        'dtsi_sha256', 'stack_manifest_sha256', 'runtime_binding_sha256', 'resident_inc_sha256')})
    if runner_sha is not None and runner_sha != read_json(p)['verified_zcu102_arm64_chain_bin_sha256']:
        raise ValueError('native chain digest differs from the final manifest')
    return dict(deployment_manifest_sha256=digest(p), bitstream_sha256=s['bit_bin']['sha256'])


def measure(row, enabled=True):
    data = {k: row.get(k) for k in ('power_w','energy_mj','power_sample_count',
            'power_missing_samples','power_duration_s','power_rail_count','power_degraded')}
    count, missing = data['power_sample_count'], data['power_missing_samples']
    valid = (enabled and row.get('passed') is True and row.get('mock') is not True
             and data['power_degraded'] is False and type(count) is int and count > 0
             and type(missing) is int and missing == 0 and data['power_rail_count'] == 18
             and all(positive(data[k]) for k in ('power_duration_s','power_w','energy_mj')))
    data['power_qualified'] = bool(valid)
    return data


def aggregate_power(rows):
    rows = list(rows)
    valid = bool(rows) and all(r.get('power_qualified') is True and measure(r)['power_qualified'] for r in rows)
    def total(key):
        return sum(r[key] for r in rows) if rows and all(type(r.get(key)) is int and r[key] >= 0 for r in rows) else None
    seconds = math.fsum(r['power_duration_s'] for r in rows) if valid else None
    energy = math.fsum(r['energy_mj'] for r in rows) if valid else None
    return dict(power_qualified=valid, power_degraded=any(r.get('power_degraded') is True for r in rows),
                power_sample_count=total('power_sample_count'), power_missing_samples=total('power_missing_samples'),
                power_duration_s=seconds, power_rail_count=18 if valid else None,
                total_energy_mj=energy, avg_power_w=energy/(1000*seconds) if valid else None)


def unit_cycles(result, repeat):
    total = result.get('total_cycles', result.get('task_cycles'))
    valid = (type(total) is int and total > 0 and result.get('repeat') == repeat
             and result.get('task_cycles') == total)
    return (total, total / repeat) if valid else (0, 0.0)


# Bind the separately distributed, signed six-port bitstream and task set.
STACK_MANIFEST = ROOT / 'release' / 'SOURCE_MANIFEST.json'
SEALED = dict(
    deployment_manifest_sha256='1ecc4d513b0239eb1eb2ce55c0029f342e04b889442fed72f0b87247e500b8c5',
    bitstream_sha256='09096be36c10609753163b61666f8b7bc81cadc5b293ece2e9da381edf6a51d0',
    dtsi_sha256='a8e18f7749a64f86915942b0349c906d4a6a32455c66e7e3b59a8c5e72a31834',
    bundle_manifest_sha256='31ee04e371356f54abb4b43d5e35783cae666db87707a8ee4d3cdd7606a873d2',
    data_files=1049, data_bytes=5455914179, board_mhz=139.986, ports=6, pa_w=40,
)
CHAIN_SOURCES = (
    'runner/opennpu_chain.c', 'runner/resident.inc', 'Makefile',
    'hal/opennpu_hal.c', 'hal/opennpu_hal.h', 'hal/opennpu_lifecycle.h',
    'runner/opennpu_run.c', 'runner/opennpu_runner.c', 'runner/opennpu_runner.h',
    'hal/opennpu_receipt.h', 'hal/opennpu_power.c', 'hal/opennpu_power.h',
    'driver/opennpu_mem_uapi.h',
)


def source_binding():
    hashes = {}
    paths = [RUNTIME / name for name in CHAIN_SOURCES]
    paths.extend(sorted(path for path in Path(__file__).parent.glob('*.py') if path.name != 'contract.py'))
    for path in paths:
        if path.resolve(strict=True) != path or not path.is_file():
            raise ValueError(f'invalid runtime source {path}')
        name = (path.relative_to(RUNTIME).as_posix() if path.is_relative_to(RUNTIME)
                else f"python/opennpu/board/{path.name}")
        hashes[name] = digest(path)
    return dict(schema='opennpu.runtime_binding.v1', sealed=SEALED, sources=hashes)


def verified_sources():
    """Check all C and Python runtime inputs against the release source index."""
    actual = source_binding()
    if STACK_MANIFEST.is_symlink():
        raise ValueError('unsafe source manifest')
    manifest = read_json(STACK_MANIFEST)
    entries = manifest.get('files')
    if not isinstance(entries, list):
        raise ValueError('source manifest requires a files list')
    index = {e['path']: e['sha256'] for e in entries if isinstance(e, dict) and
             isinstance(e.get('path'), str) and isinstance(e.get('sha256'), str)}
    if len(index) != len(entries):
        raise ValueError('duplicate stack manifest path')
    for name, pin in actual['sources'].items():
        key = name if name.startswith('python/') else 'runtime/' + name
        if index.get(key) != pin:
            raise ValueError(f'source mismatch {name}')
    return actual


def verified_final(manifest):
    if digest(manifest) != SEALED['deployment_manifest_sha256']:
        raise ValueError('unrecognized sealed deployment')
    info = load_final(manifest)
    doc = read_json(manifest)
    pin = doc['pinned_bundle_artifacts']['wholenet_integrity_manifest']
    if (info['bit_bin']['sha256'] != SEALED['bitstream_sha256']
            or info['dtsi_overlay']['sha256'] != SEALED['dtsi_sha256']
            or pin['sha256'] != SEALED['bundle_manifest_sha256']):
        raise ValueError('sealed data or PL digest mismatch')
    integrity = checked_file(manifest.parent, pin)
    return read_json(integrity)


def verify_data(root, integrity):
    """Expensive once-per-build preflight. Dispatch also checks each actual input."""
    if digest(root / 'BUNDLE_INTEGRITY_MANIFEST.json') != SEALED['bundle_manifest_sha256']:
        raise ValueError('staged integrity manifest mismatch')
    pins = {**integrity['reference_files_sha256'], **integrity['sub_manifests_sha256']}
    for task, row in integrity['stages'].items():
        pins[task] = row['task_sha256']
        pins[Path(task).with_name('image.bin').as_posix()] = row['image_sha256']
    count = len(pins)
    size = sum(checked_file(root, dict(path=name, sha256=pin)).stat().st_size for name, pin in pins.items())
    if (count, size) != (SEALED['data_files'], SEALED['data_bytes']):
        raise ValueError('incomplete data set')
    return count, size


def verify_arm_chain(chain, expected):
    with chain.open('rb') as stream:
        header = stream.read(64)
    if (chain.is_symlink() or not chain.is_file() or not os.access(chain, os.X_OK)
            or len(header) != 64 or header[:7] != b'\x7fELF\x02\x01\x01'
            or int.from_bytes(header[16:18], 'little') not in (2, 3)
            or int.from_bytes(header[18:20], 'little') != 183):
        raise ValueError('OpenNPU requires an executable ELF64 little-endian EM_AARCH64')
    if not is_digest(expected) or digest(chain) != expected:
        raise ValueError('--expected-chain-sha256 mismatch')


def build_identity(expected, runner_sha):
    if not is_digest(expected) or not is_digest(runner_sha):
        raise ValueError('missing native chain digest')
    sources = verified_sources()['sources']
    return dict(schema='opennpu.arm64_build.v1', **SEALED, chain_bin_sha256=expected, runner_bin_sha256=runner_sha,
                elf_machine=183, sources=sources, resident_inc_sha256=sources['runner/resident.inc'],
                runtime_binding_sha256=hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest(),
                stack_manifest_sha256=digest(STACK_MANIFEST))


def verify_build(path, expected=None):
    record = read_json(path)
    if Path(path).is_symlink() or record != build_identity(
            record.get('chain_bin_sha256') if expected is None else expected, record.get('runner_bin_sha256')):
        raise ValueError('build record differs from verified release or native chain pin')
    return record
