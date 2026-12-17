"""Verify the OpenNPU docs/ static site over local HTTP: 100% HTTP 200, 0 CDN links, valid JS."""
from __future__ import annotations

from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.request import urlopen

REPO_ROOT = Path(__file__).resolve().parents[2]
DOCS_DIR = REPO_ROOT / "docs"


class _QuietHandler(SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:
        return


def verify_site() -> None:
    index_path = DOCS_DIR / "index.html"
    assert index_path.is_file(), "Missing docs/index.html"
    html = index_path.read_text(encoding="utf-8")

    # 1. Zero external CDN assets (<script src="http...">, <link href="http...">, <img src="http...">)
    ext_assets = re.findall(
        r"""<(?:script|link|img)\b[^>]+(?:src|href)=["'](https?://[^"']+)["']""",
        html,
        flags=re.IGNORECASE,
    )
    assert not ext_assets, f"External CDN assets forbidden in self-contained site: {ext_assets}"

    # 2. Check inline JS syntax via node --check if available
    scripts = re.findall(r"<script(?:\s[^>]*)?>(.*?)</script>", html, flags=re.S | re.I)
    assert scripts, "Expected inline JavaScript in docs/index.html"
    node = shutil.which("node")
    if node:
        with tempfile.TemporaryDirectory() as tmp:
            for idx, body in enumerate(scripts):
                js_file = Path(tmp) / f"inline_{idx}.js"
                js_file.write_text(body, encoding="utf-8")
                res = subprocess.run([node, "--check", str(js_file)], capture_output=True, text=True)
                assert res.returncode == 0, f"JS syntax error in script #{idx}:\n{res.stderr}"

    # 3. Serve docs/ over localhost and verify 100% HTTP 200 for index, leaderboard JSON, and all local assets
    handler = partial(_QuietHandler, directory=str(DOCS_DIR))
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        base = f"http://127.0.0.1:{port}"
        local_refs = {"index.html", "data/leaderboard.json"}
        for attr in re.findall(r"""(?:src|href)=["']([^"'#?]+)["']""", html):
            if attr.startswith(("http://", "https://", "mailto:", "data:", "javascript:")):
                continue
            local_refs.add(attr.lstrip("./"))
        for asset in sorted((DOCS_DIR / "assets").glob("*")):
            if asset.is_file():
                local_refs.add(f"assets/{asset.name}")

        for ref in sorted(local_refs):
            url = f"{base}/{ref}"
            with urlopen(url, timeout=5) as resp:
                assert resp.status == 200, f"GET {ref} returned {resp.status}"
                payload = resp.read()
                assert len(payload) > 0, f"GET {ref} returned empty body"
                if ref == "data/leaderboard.json":
                    data = json.loads(payload.decode("utf-8"))
                    assert len(data.get("entries", [])) >= 8
    finally:
        server.shutdown()
        server.server_close()


class DocsSiteTests(unittest.TestCase):
    def test_docs_static_site_self_contained_http_200(self) -> None:
        verify_site()


if __name__ == "__main__":
    verify_site()
    print("PASS docs static site verification (100% HTTP 200, 0 external assets)")
    sys.exit(0)
