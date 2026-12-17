"""Anti-spoofing verification tests for the OpenNPU Pareto benchmark ledger."""
from __future__ import annotations

import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = REPO_ROOT / "benchmarks"
SUBMISSIONS_DIR = BENCH_DIR / "submissions"
VERIFY_SCRIPT = BENCH_DIR / "verify_submission.py"
BUILD_SCRIPT = BENCH_DIR / "build_leaderboard.py"


def _run_verifier(path: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-B", str(VERIFY_SCRIPT), str(path)],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )


class BenchmarkAntiSpoofingTests(unittest.TestCase):
    def test_all_official_submissions_pass_and_leaderboard_in_sync(self) -> None:
        submissions = sorted(SUBMISSIONS_DIR.glob("*.json"))
        self.assertGreaterEqual(len(submissions), 8)
        for sub in submissions:
            res = _run_verifier(sub)
            self.assertEqual(res.returncode, 0, f"{sub.name} failed: {res.stdout}\n{res.stderr}")

        check = subprocess.run(
            [sys.executable, "-B", str(BUILD_SCRIPT), "--check"],
            capture_output=True,
            text=True,
            cwd=str(REPO_ROOT),
        )
        self.assertEqual(check.returncode, 0, f"leaderboard --check failed: {check.stdout}\n{check.stderr}")

    def test_spoofed_throughput_rejected(self) -> None:
        orig = json.loads((SUBMISSIONS_DIR / "opennpu-v1-zcu102-qwen3-0p6b-t1.json").read_text(encoding="utf-8"))
        bad = copy.deepcopy(orig)
        bad["throughput_value"] = 999.0
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "spoof_tps.json"
            target.write_text(json.dumps(bad, indent=2), encoding="utf-8")
            self.assertNotEqual(_run_verifier(target).returncode, 0)

    def test_spoofed_latency_rejected(self) -> None:
        orig = json.loads((SUBMISSIONS_DIR / "opennpu-v1-zcu102-resnet18.json").read_text(encoding="utf-8"))
        bad = copy.deepcopy(orig)
        bad["latency_ms"] = 0.01
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "spoof_lat.json"
            target.write_text(json.dumps(bad, indent=2), encoding="utf-8")
            self.assertNotEqual(_run_verifier(target).returncode, 0)

    def test_tampered_receipt_sha256_rejected(self) -> None:
        orig = json.loads((SUBMISSIONS_DIR / "opennpu-v1-zcu102-resnet18.json").read_text(encoding="utf-8"))
        bad = copy.deepcopy(orig)
        bad["receipt_sha256"] = "0" * 64
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "spoof_sha.json"
            target.write_text(json.dumps(bad, indent=2), encoding="utf-8")
            self.assertNotEqual(_run_verifier(target).returncode, 0)

    def test_implausible_hardware_lut_rejected(self) -> None:
        orig = json.loads((SUBMISSIONS_DIR / "opennpu-v1-zcu102-resnet18.json").read_text(encoding="utf-8"))
        bad = copy.deepcopy(orig)
        bad["resources"]["lut"] = 999999
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "spoof_lut.json"
            target.write_text(json.dumps(bad, indent=2), encoding="utf-8")
            self.assertNotEqual(_run_verifier(target).returncode, 0)

    def test_missing_evidence_tier_rejected(self) -> None:
        orig = json.loads((SUBMISSIONS_DIR / "opennpu-v1-zcu102-resnet18.json").read_text(encoding="utf-8"))
        bad = copy.deepcopy(orig)
        bad.pop("evidence_tier", None)
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "missing_tier.json"
            target.write_text(json.dumps(bad, indent=2), encoding="utf-8")
            self.assertNotEqual(_run_verifier(target).returncode, 0)


if __name__ == "__main__":
    unittest.main()
