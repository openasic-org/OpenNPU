"""Public release hygiene checks: no host-specific paths, root hash dumps, or stray artifacts."""
from __future__ import annotations

from pathlib import Path
import re
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]

# Reject hardcoded developer home-directory paths anywhere in tracked source/docs.
HOST_PATH_PATTERN = re.compile(r"(?<![A-Za-z0-9_])/(?:home|Users)/[A-Za-z0-9._-]+/")

TEXT_SUFFIXES = {
    ".py", ".c", ".h", ".cpp", ".inc", ".sv", ".svh", ".v", ".tcl", ".xdc",
    ".dtsi", ".sh", ".md", ".html", ".css", ".js", ".json", ".yml", ".yaml",
    ".toml", ".txt", ".cff", ".svg", "",
}

SKIP_DIRS = {".git", "build", "__pycache__", ".pytest_cache"}


def _is_exempt(rel: Path) -> bool:
    parts = rel.parts
    # Raw ZCU102 silicon receipts are preserved byte-identical for SHA-256 provenance.
    if len(parts) >= 2 and parts[0] == "benchmarks" and parts[1] == "receipts":
        return True
    # This test defines the generic regex pattern itself.
    if rel.as_posix() == "tests/release/test_cleanroom_hygiene.py":
        return True
    return False


class CleanroomHygieneTests(unittest.TestCase):
    def test_no_forbidden_root_clutter_or_papers_dir(self) -> None:
        self.assertFalse((REPO_ROOT / "papers").exists())
        self.assertFalse((REPO_ROOT / "PROVENANCE_MANIFEST.json").exists())
        self.assertFalse((REPO_ROOT / "PROVENANCE_MANIFEST.sha256").exists())
        self.assertFalse((REPO_ROOT / "SHA256SUMS").exists())
        self.assertTrue((REPO_ROOT / "release" / "SOURCE_MANIFEST.json").is_file())

    def test_no_host_home_paths_in_sources_or_docs(self) -> None:
        violations: list[str] = []
        for path in sorted(REPO_ROOT.rglob("*")):
            rel = path.relative_to(REPO_ROOT)
            if any(p in SKIP_DIRS for p in rel.parts) or _is_exempt(rel):
                continue
            if not path.is_file() or path.suffix.lower() not in TEXT_SUFFIXES:
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue
            for lineno, line in enumerate(text.splitlines(), 1):
                if HOST_PATH_PATTERN.search(line):
                    violations.append(f"{rel.as_posix()}:{lineno}: hardcoded home path")
                    break
        self.assertFalse(violations, "Host path hygiene violations:\n" + "\n".join(violations[:40]))

    def test_no_pycache_or_stray_binaries_in_source_trees(self) -> None:
        bad: list[str] = []
        for path in sorted(REPO_ROOT.rglob("*")):
            rel = path.relative_to(REPO_ROOT)
            if ".git" in rel.parts or "build" in rel.parts or ".pytest_cache" in rel.parts:
                continue
            if "__pycache__" in rel.parts or path.suffix in {".pyc", ".o", ".ko", ".so", ".a"}:
                bad.append(rel.as_posix())
        self.assertFalse(bad, "Unexpected build/cache artifacts in source tree:\n" + "\n".join(bad[:30]))


if __name__ == "__main__":
    unittest.main()
