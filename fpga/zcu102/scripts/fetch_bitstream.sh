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
from deployment_record import FIRMWARE, SHA256, SIZE
spec = dict(path=FIRMWARE, bytes=SIZE, sha256=SHA256)
ap = ArgumentParser(prog="fetch_bitstream.sh")
src = ap.add_mutually_exclusive_group()
src.add_argument('--local-file', type=Path)
src.add_argument('--url', help="HTTPS distribution URL or local file URI")
ap.add_argument('--stage0', action='store_true', help='select opennpu-smoke-highddr.bin instead of PL firmware')
ap.add_argument('--out', type=Path)
ap.add_argument('--verify-only', nargs='?', const='', metavar='PATH',
                help="check PATH, a supplied source, or the installed file without writing")
a = ap.parse_args(sys.argv[2:])
if a.stage0:
    folder = hw / 'fixtures/smoke_high_ddr'
    spec = dict(bytes=19679488, sha256='170d5df43a9c561533e0cf27d8050ced18b408ef58d44fa7b8aaa49ab7a14a04')
    a.out = a.out or folder / 'image.bin'
else:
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
    for chunk in iter(lambda: stream.read(1 << 20), b''):
        size += len(chunk)
        if size > spec['bytes']:
            raise ValueError('oversized asset')
        h.update(chunk)
        if output:
            output.write(chunk)
    if size != spec['bytes'] or h.hexdigest() != spec['sha256']:
        raise ValueError("size or SHA-256 mismatch")
    return h.hexdigest()

try:
    with closing(source()) as stream:
        if verify:
            digest = check(stream)
        else:
            a.out.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=a.out.parent) as f:
                digest = check(stream, f)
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
    print(json.dumps(dict(sha256=digest, bytes=spec['bytes'], verified=True, installed=not verify)))
except (ValueError, OSError) as e:
    sys.exit("Release asset check failed: " + (str(e) if isinstance(e, ValueError) else type(e).__name__))
PY
