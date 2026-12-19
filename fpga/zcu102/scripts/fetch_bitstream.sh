#!/usr/bin/env bash
# Usage: fetch_bitstream.sh (--local-file PATH | --url HTTPS_URL) [--verify-only] [--out PATH]
#        fetch_bitstream.sh --verify-only [PATH]
# Add --stage0 to install or verify the high-DDR smoke test image.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
PYTHON="${PYTHON:-python3}"
exec "$PYTHON" -B - "$root" "$@" <<'PY'
from argparse import ArgumentParser
from contextlib import closing
from pathlib import Path
from urllib.parse import unquote, urlsplit
from urllib.request import HTTPRedirectHandler, build_opener
import hashlib, json, os, sys, tempfile

hw = Path(sys.argv[1])
sys.path.insert(0, str(hw / 'scripts'))
from deployment_record import (
    BITSTREAM_SYNC_WORD,
    CLOCK_PROFILES,
    DEFAULT_FREQ_PROFILE,
    FIRMWARE,
    MAX_BITSTREAM_BYTES,
    PINNED_FIRMWARE,
    SHA256,
    SIZE,
    firmware_for_profile,
    is_sha256_hex,
)
ap = ArgumentParser(prog="fetch_bitstream.sh")
src = ap.add_mutually_exclusive_group()
src.add_argument('--local-file', type=Path)
src.add_argument('--url', help="HTTPS distribution URL or local file URI")
ap.add_argument('--stage0', action='store_true', help='select opennpu-smoke-highddr.bin instead of PL firmware')
ap.add_argument('--freq-profile', type=int, choices=sorted(CLOCK_PROFILES), default=DEFAULT_FREQ_PROFILE,
                help='Shell frequency profile in MHz (125/140/150/160/166/170, default: 140)')
ap.add_argument('--expected-sha256', help='Expected 64-hex SHA-256 (required for non-140M profiles)')
ap.add_argument('--expected-bytes', type=int, help='Optional exact file size check for non-140M profiles')
ap.add_argument('--out', type=Path)
ap.add_argument('--verify-only', nargs='?', const='', metavar='PATH',
                help="check PATH, a supplied source, or the installed file without writing")
a = ap.parse_args(sys.argv[2:])
if a.stage0:
    folder = hw / 'fixtures/smoke_high_ddr'
    spec = dict(bytes=19679488, max_bytes=19679488, sha256='170d5df43a9c561533e0cf27d8050ced18b408ef58d44fa7b8aaa49ab7a14a04', check_sync=False)
    a.out = a.out or folder / 'image.bin'
else:
    fw_name = firmware_for_profile(a.freq_profile)
    pinned = PINNED_FIRMWARE.get(a.freq_profile)
    norm_exp = a.expected_sha256.lower() if a.expected_sha256 else None
    if norm_exp is not None and not is_sha256_hex(norm_exp):
        ap.error("invalid --expected-sha256")
    if pinned is not None:
        if norm_exp is not None and norm_exp != pinned['sha256']:
            ap.error("--expected-sha256 conflicts with pinned 140 MHz release firmware")
        if a.expected_bytes is not None and a.expected_bytes != pinned['bytes']:
            ap.error("--expected-bytes conflicts with pinned 140 MHz release firmware")
        spec = dict(path=fw_name, bytes=pinned['bytes'], max_bytes=pinned['bytes'], sha256=pinned['sha256'], check_sync=True)
    else:
        if norm_exp is None:
            ap.error(f"--freq-profile {a.freq_profile} requires --expected-sha256")
        if a.expected_bytes is not None and not (1 <= a.expected_bytes <= MAX_BITSTREAM_BYTES):
            ap.error("--expected-bytes out of range")
        spec = dict(path=fw_name, bytes=a.expected_bytes, max_bytes=a.expected_bytes or MAX_BITSTREAM_BYTES,
                    sha256=norm_exp, check_sync=True)
    a.out = a.out or hw / 'bitstream' / spec['path']
if a.verify_only and (a.local_file or a.url):
    ap.error("use one source only")
if a.verify_only is None and not (a.local_file or a.url):
    ap.error("choose --local-file, --url or --verify-only")
verify = a.verify_only is not None
path = Path(a.verify_only) if a.verify_only else a.local_file or a.out

class HTTPSRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlsplit(newurl).scheme != "https":
            raise ValueError("expected HTTPS redirect")
        return super().redirect_request(req, fp, code, msg, headers, newurl)

def source():
    if a.url:
        url = urlsplit(a.url)
        if url.scheme == 'https' and url.hostname:
            return build_opener(HTTPSRedirect).open(a.url, timeout=30)
        if url.scheme != 'file' or url.netloc or not url.path.startswith('/'):
            raise ValueError('expected HTTPS URL or local file URI')
        local = Path(unquote(url.path))
    else:
        local = path
    if local.is_symlink() or not local.is_file():
        raise ValueError("source must be a regular file")
    return local.open('rb')

def check(stream, output=None):
    h = hashlib.sha256()
    size = 0
    head = bytearray()
    for chunk in iter(lambda: stream.read(1 << 20), b''):
        size += len(chunk)
        if size > spec['max_bytes']:
            raise ValueError('oversized asset')
        if len(head) < 256:
            head.extend(chunk[:256 - len(head)])
        h.update(chunk)
        if output:
            output.write(chunk)
    if size == 0 or (spec['bytes'] is not None and size != spec['bytes']) or h.hexdigest() != spec['sha256']:
        raise ValueError("size or SHA-256 mismatch")
    if spec['check_sync'] and BITSTREAM_SYNC_WORD not in head:
        raise ValueError("missing Xilinx UltraScale+ bitstream sync word (665599aa)")
    return h.hexdigest(), size

try:
    with closing(source()) as stream:
        if verify:
            digest, actual_bytes = check(stream)
        else:
            a.out.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=a.out.parent) as f:
                digest, actual_bytes = check(stream, f)
                f.flush()
                os.fchmod(f.fileno(), 0o644)
                os.fsync(f.fileno())
                # Never overwrite another file. Accept an already installed identical copy.
                try:
                    os.link(f.name, a.out)
                except FileExistsError:
                    if a.out.is_symlink() or not a.out.is_file():
                        raise ValueError('invalid output path')
                    with a.out.open('rb') as existing:
                        check(existing)
    print(json.dumps(dict(sha256=digest, bytes=actual_bytes, verified=True, installed=not verify)))
except (ValueError, OSError) as e:
    sys.exit("Release asset check failed: " + (str(e) if isinstance(e, ValueError) else type(e).__name__))
PY
