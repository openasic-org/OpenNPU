#!/usr/bin/env python3
"""Zero-PyTorch ZCU102 Tiled Photorealistic Super-Resolution Runner (2x / 4x).

Compatible with Python 3.10.12 + NumPy 1.21.5 + Pillow 9.0.1 (zero PyTorch/ONNX).
Drives a single persistent `opennpu-chain serve-resident` C11 process across all
overlapping image tiles, handling `pixel_unshuffle`, feathered overlap blending,
18-rail INA226 power aggregation, and crash-safe fsync+sync outputs.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time

import numpy as np
from PIL import Image, ImageDraw

_SR_SCRIPTS = Path(__file__).resolve().parent
if str(_SR_SCRIPTS) not in sys.path:
    sys.path.insert(0, str(_SR_SCRIPTS))
from sr_wire import _extract_slot_addresses, fp32_to_bf16_u16, pack_input_for_slot, unpack_output_bytes

CLOCKS = {
    "140m": 139.986,
    "150m": 149.985,
    "160m": 159.984,
    "166m": 166.650,
    "170m": 169.983,
}
PIN140 = "09096be36c10609753163b61666f8b7bc81cadc5b293ece2e9da381edf6a51d0"
PIN160 = "1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd"
ROOT = Path(__file__).resolve().parent


def pil_resample(name: str):
    """Pillow 9.0.1 and Pillow 10+ compatible resampling constant lookup."""
    resampling = getattr(Image, "Resampling", None)
    if resampling is not None and hasattr(resampling, name):
        return getattr(resampling, name)
    return getattr(Image, name)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def unique_pairs(items):
    d = dict(items)
    if len(d) != len(items):
        raise ValueError("duplicate JSON key")
    return d


def read_json(path: Path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique_pairs)


def safe_inside(root: Path, rel: str) -> Path:
    p = root / rel
    resolved_root = root.resolve()
    resolved_p = p.resolve()
    if resolved_p != resolved_root and resolved_root not in resolved_p.parents:
        raise ValueError(f"unsafe relative path outside root: {rel}")
    if p.is_symlink():
        raise ValueError(f"symlink member refused: {rel}")
    return p


def atomic_write(path: Path, data) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(data, str):
        raw = data.encode("utf-8")
    elif isinstance(data, (bytes, bytearray)):
        raw = bytes(data)
    else:
        raw = (json.dumps(data, ensure_ascii=False, allow_nan=False, indent=2) + "\n").encode("utf-8")
    with tempfile.NamedTemporaryFile(dir=str(path.parent), delete=False) as tmp_fh:
        tmp = Path(tmp_fh.name)
        try:
            tmp_fh.write(raw)
            tmp_fh.flush()
            os.fsync(tmp_fh.fileno())
        except BaseException:
            try:
                tmp.unlink()
            except OSError:
                pass
            raise
    try:
        os.replace(str(tmp), str(path))
        dfd = os.open(str(path.parent), os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    finally:
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass


def save_png_atomic(path: Path, img: Image.Image) -> str:
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    atomic_write(path, buf.getvalue())
    return sha256_file(path)


def pixel_unshuffle_np(x_nchw: np.ndarray, r: int) -> np.ndarray:
    """Exact PyTorch F.pixel_unshuffle(x, r): [N, C, H*r, W*r] -> [N, C*r*r, H, W]."""
    if r == 1:
        return np.ascontiguousarray(x_nchw, dtype=np.float32)
    n, c, h, w = x_nchw.shape
    if h % r != 0 or w % r != 0:
        raise ValueError(f"Input spatial dims ({h}, {w}) not divisible by pixel_unshuffle factor {r}")
    oh, ow = h // r, w // r
    y = x_nchw.reshape(n, c, oh, r, ow, r).transpose(0, 1, 3, 5, 2, 4).reshape(n, c * r * r, oh, ow)
    return np.ascontiguousarray(y, dtype=np.float32)


def verify_live_deployment(profile: str, pin: str) -> str:
    if not pin or not re.fullmatch(r"[a-f0-9]{64}", pin):
        raise ValueError("supply valid 64-hex lowercase --bitstream-sha256 for this board profile")
    if profile == "140m" and pin != PIN140:
        raise ValueError("unexpected 140m bitstream SHA-256")
    rec_path = safe_inside(Path("/run/opennpu"), "deployment_record.json")
    rec = read_json(rec_path)
    fw = f"opennpu-zcu102-{profile}.bit.bin"
    boot_id = Path("/proc/sys/kernel/random/boot_id").read_text(encoding="utf-8").strip()
    if (
        rec.get("schema") != "opennpu.deployment.v1"
        or rec.get("synthetic") is not False
        or rec.get("deployed_by_opennpu") is not True
        or rec.get("overlay_name") != "opennpu"
        or rec.get("boot_id") != boot_id
        or rec.get("firmware_name") != fw
        or rec.get("bit_bin_sha256") != pin
        or rec.get("shell_profile_mhz") != int(profile[:-1])
        or rec.get("board_mhz") != CLOCKS[profile]
    ):
        raise ValueError("Mismatched /run/opennpu/deployment_record.json profile, firmware, hash, or boot_id")
    return boot_id


class SRBundle:
    """Verified multi-stage OpenNPU SR bundle."""

    def __init__(self, bundle_dir: Path):
        self.root = bundle_dir.resolve()
        sums_path = safe_inside(self.root, "SHA256SUMS")
        self.inventory_sha256 = sha256_file(sums_path)
        self.pins: dict[str, str] = {}
        for raw_line in sums_path.read_text(encoding="utf-8").splitlines():
            if not raw_line.strip():
                continue
            digest, rel = raw_line.split("  ", 1)
            if rel in self.pins or not re.fullmatch(r"[a-f0-9]{64}", digest):
                raise ValueError(f"invalid SHA256SUMS line in {sums_path}: {raw_line!r}")
            self.pins[rel] = digest

        self.doc = read_json(self.checked("bundle_manifest.json"))
        self.contract = read_json(self.checked("tile_contract.json"))
        self.ids: dict[str, str] = {}
        for rel in self.doc["stages"]:
            sid = Path(rel).parent.name
            if sid in self.ids or not re.fullmatch(r"[A-Za-z0-9_]+", sid):
                raise ValueError(f"invalid stage id {sid!r}")
            self.ids[sid] = rel
        if not self.ids:
            raise ValueError("empty SR bundle stages")

    def checked(self, rel: str) -> Path:
        p = safe_inside(self.root, rel)
        if rel not in self.pins:
            raise ValueError(f"unpinned bundle member: {rel}")
        if sha256_file(p) != self.pins[rel]:
            raise ValueError(f"SHA-256 mismatch for {rel}")
        return p


class PersistentResident:
    """Single persistent `opennpu-chain serve-resident` worker shared across all tiles."""

    def __init__(
        self,
        chain_cmd: list[str],
        work_dir: Path,
        *,
        profile: str,
        resident_mb: int,
        stage_timeout: int,
        mock: bool,
    ):
        self.work_dir = work_dir
        self.stage_timeout = stage_timeout
        self.mock = mock
        self.task_cache: dict[str, dict] = {}
        self.meta_cache: dict[str, tuple[dict, str, str, str, str]] = {}
        self.failed = False
        self.dispatches: list[dict] = []
        self.resident_stats: dict | None = None
        self.worker_rc: int | None = None

        cmd = list(chain_cmd) + [
            "serve-resident",
            "--max-resident-mb",
            str(resident_mb),
            "--ports",
            "6",
            "--pa-w",
            "40",
            "--mem-backend",
            "opennpu_mem",
            "--uio",
            "auto",
            "--freq-mhz",
            str(CLOCKS[profile]),
        ]
        if mock:
            cmd += ["--mock", "--mock-ports", "6", "--no-power"]
        else:
            cmd += ["--power"]

        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        self.pid = self.proc.pid

    def request(self, cmd: str, **fields) -> dict:
        payload = (json.dumps(dict(cmd=cmd, **fields), separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")
        if len(payload) > 1048576 or self.failed:
            raise RuntimeError("oversized request or failed resident transport")
        try:
            mv = memoryview(payload)
            while len(mv):
                written = os.write(self.proc.stdin.fileno(), mv)
                if written <= 0:
                    raise BrokenPipeError(cmd)
                mv = mv[written:]
            buf = bytearray()
            deadline = time.monotonic() + self.stage_timeout + 30
            while not buf.endswith(b"\n"):
                left = deadline - time.monotonic()
                if left <= 0 or not select.select([self.proc.stdout], [], [], left)[0]:
                    raise TimeoutError(f"{cmd} timed out after {self.stage_timeout + 30}s")
                chunk = os.read(self.proc.stdout.fileno(), 16384)
                if not chunk or len(buf) + len(chunk) > 1048576:
                    raise RuntimeError(f"{cmd} lost or oversized reply")
                buf.extend(chunk)
            msg = json.loads(buf.decode("utf-8"), object_pairs_hook=unique_pairs)
            if not isinstance(msg, dict) or type(msg.get("ok")) is not bool:
                raise RuntimeError("malformed resident JSON reply")
            if msg["ok"] and "stage_id" in fields and msg.get("stage_id") != fields["stage_id"]:
                raise RuntimeError("resident stage_id mismatch")
        except BaseException:
            self.failed = True
            raise
        if not msg["ok"]:
            raise RuntimeError(f"resident error on {cmd}: {msg}")
        return msg

    def load_stage(self, bundle: SRBundle, sid: str, pinned_stages) -> dict:
        """Always send idempotent C11 load_stage RPC (O(1) hit if resident, reloads if LRU-evicted), caching verified paths."""
        meta = self.meta_cache.get(sid)
        if meta is None:
            rel = bundle.ids[sid]
            img_rel = str(Path(rel).with_name("image.bin"))
            task_path = safe_inside(bundle.root, rel)
            img_path = safe_inside(bundle.root, img_rel)
            task = read_json(task_path)
            exp_img = bundle.pins[img_rel]
            exp_task = bundle.pins[rel]
            if task["image_sha256"] != exp_img:
                raise ValueError(f"conflicting image_sha256 for {sid}")
            self.task_cache[sid] = task
            meta = (task, str(task_path), str(img_path), exp_img, exp_task)
            self.meta_cache[sid] = meta
        task, task_path_s, img_path_s, exp_img, exp_task = meta
        res = self.request(
            "load_stage",
            stage_id=sid,
            task_json=task_path_s,
            image_path=img_path_s,
            expected_image_sha256=exp_img,
            expected_task_sha256=exp_task,
            pinned_stages=sorted(pinned_stages),
        )
        if res.get("sha256") != exp_img or res.get("image_bytes") != task["image_bytes"]:
            raise ValueError(f"resident load identity mismatch on {sid}")
        return task

    def run_stage(self, sid: str, task: dict, patch_items: list[dict], *, final: bool, download: bool, raw_only: bool = False):
        out_path = self.work_dir / "stage_out.bin"
        fields: dict = dict(
            stage_id=sid,
            patches=patch_items,
            hash_output=final,
            power=not self.mock,
            timeout_ms=self.stage_timeout * 1000,
        )
        if download:
            if out_path.exists():
                out_path.unlink()
            fields["output_path"] = str(out_path)
        res = self.request("run_stage", **fields)
        self.dispatches.append(res)
        if (
            res.get("quiescent") is not True
            or res.get("mock") != self.mock
            or any(res.get(k) != "0x00000000" for k in ("done_status", "first_err_diag", "mmu_fault_status"))
            or res.get("done_tag") != task["task_tag"]
            or res.get("output_bytes") != task["output_bytes"]
            or res.get("n_ports") != 6
            or res.get("pa_w") != 40
            or res.get("cycles", 0) <= 0
        ):
            raise RuntimeError(f"inconsistent hardware completion on {sid}: {res}")
        if not download:
            return None
        raw = out_path.read_bytes()
        if final:
            got_sha = hashlib.sha256(raw).hexdigest()
            if got_sha != res.get("output_sha256"):
                raise ValueError(f"final output readback SHA mismatch on {sid}")
        if raw_only and not final:
            return raw
        return unpack_output_bytes(raw, task)

    def close(self) -> None:
        try:
            if not self.failed and self.proc.poll() is None:
                self.resident_stats = self.request("stats")
                self.request("quit")
        finally:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            try:
                self.worker_rc = self.proc.wait(timeout=self.stage_timeout + 35)
            except subprocess.TimeoutExpired:
                self.failed = True
                self.proc.terminate()
                self.worker_rc = self.proc.wait()
            finally:
                try:
                    self.proc.stdout.close()
                except OSError:
                    pass


def _slot_is_direct_copy(prod: dict, sl: dict) -> bool:
    if "spatial_output_shape" in prod or "output_layout" in prod:
        return False
    if sl.get("layout") not in (None, "nchw"):
        return False
    dtype = prod.get("output_dtype")
    if dtype not in ("fp32", "bf16"):
        return False
    phys = prod.get("physical_output_shape")
    if not isinstance(phys, list) or len(phys) != 2:
        return False
    elem_b = 4 if dtype == "fp32" else 2
    return (
        (dtype, phys, prod["output_bytes"]) == (sl["dtype"], sl["physical_shape"], sl["bytes"])
        and sl.get("rows") == phys[0]
        and sl.get("pitch") == phys[1] * elem_b
    )


def _slot_is_direct_fp32_to_bf16(prod: dict, sl: dict) -> bool:
    if "spatial_output_shape" in prod or "output_layout" in prod:
        return False
    if prod.get("output_dtype") != "fp32" or sl.get("dtype") != "bf16":
        return False
    if sl.get("layout") not in (None, "nchw"):
        return False
    log = prod.get("logical_output_shape")
    phys = prod.get("physical_output_shape")
    if not isinstance(log, list) or len(log) != 4 or log[0] != 1:
        return False
    _, c, h, w = log
    return (
        phys == [h * w, c]
        and prod.get("output_bytes") == h * w * c * 4
        and sl.get("physical_shape") == [h * w, c]
        and sl.get("rows") == h * w
        and sl.get("pitch") == c * 2
        and sl.get("bytes") == h * w * c * 2
    )


def plan_graph(bundle: SRBundle):
    """Pre-compute per-slot direct-copy / fast-bf16 / host-repack plan once per bundle."""
    binding = bundle.doc["bindings"]
    last_use = {src: i for i, row in enumerate(binding) for src in row["sources"].values() if src}
    tasks = {sid: read_json(safe_inside(bundle.root, rel)) for sid, rel in bundle.ids.items()}
    needs_run_id: set[str] = set()
    needs_bf16_raw: set[str] = set()
    needs_full_unpack: set[str] = set()
    for row in binding:
        for inp in tasks[row["stage_id"]]["inputs"]:
            src = row["sources"][inp["name"]]
            if not src:
                continue
            prod = tasks[src]
            if prod["logical_output_shape"] != inp["logical_shape"]:
                raise ValueError(f"broken edge shape {src} -> {row['stage_id']}")
            for sl in inp.get("slots", [inp]):
                if _slot_is_direct_copy(prod, sl):
                    needs_run_id.add(src)
                elif _slot_is_direct_fp32_to_bf16(prod, sl):
                    needs_bf16_raw.add(src)
                else:
                    needs_full_unpack.add(src)
    # Stages that need full unpack do not also use raw_only shortcut.
    needs_bf16_raw -= needs_full_unpack
    return binding, last_use, tasks, needs_run_id, needs_bf16_raw, needs_full_unpack


def run_single_tile(
    worker: PersistentResident,
    bundle: SRBundle,
    plan,
    tile_model_in: np.ndarray,
) -> np.ndarray:
    """Execute one tile through all stages in the persistent resident worker."""
    binding, last_use, tasks, needs_run_id, needs_bf16_raw, needs_full_unpack = plan
    outputs: dict[str, np.ndarray] = {}
    bf16_bytes: dict[str, bytes] = {}
    runs: dict[str, int] = {}
    n_stages = len(binding)

    for i, row in enumerate(binding):
        sid = row["stage_id"]
        task = worker.load_stage(bundle, sid, runs.keys())
        items: list[dict] = []
        for inp in task["inputs"]:
            src = row["sources"][inp["name"]]
            if not src:
                for sl in inp.get("slots", [inp]):
                    raw = pack_input_for_slot(tile_model_in, inp["logical_shape"], sl)
                    p = worker.work_dir / f"ext_{len(items)}.bin"
                    p.write_bytes(raw)
                    for addr in _extract_slot_addresses(sl):
                        if addr + len(raw) > task["image_bytes"]:
                            raise ValueError("external input patch outside image")
                        items.append(dict(offset=addr, bytes=len(raw), path=str(p)))
            else:
                prod = tasks[src]
                for sl in inp.get("slots", [inp]):
                    if _slot_is_direct_copy(prod, sl):
                        for addr in _extract_slot_addresses(sl):
                            items.append(
                                dict(
                                    offset=addr,
                                    bytes=sl["bytes"],
                                    from_stage=src,
                                    from_offset=0,
                                    from_run=runs[src],
                                )
                            )
                    elif src in bf16_bytes and _slot_is_direct_fp32_to_bf16(prod, sl):
                        raw = bf16_bytes[src]
                        p = worker.work_dir / f"host_{len(items)}.bin"
                        p.write_bytes(raw)
                        for addr in _extract_slot_addresses(sl):
                            if addr + len(raw) > task["image_bytes"]:
                                raise ValueError("host bf16 fast-path patch outside image")
                            items.append(dict(offset=addr, bytes=len(raw), path=str(p)))
                    else:
                        raw = pack_input_for_slot(outputs[src], inp["logical_shape"], sl)
                        p = worker.work_dir / f"host_{len(items)}.bin"
                        p.write_bytes(raw)
                        for addr in _extract_slot_addresses(sl):
                            if addr + len(raw) > task["image_bytes"]:
                                raise ValueError("host repack patch outside image")
                            items.append(dict(offset=addr, bytes=len(raw), path=str(p)))
        final = (i + 1 == n_stages)
        want_bf16 = sid in needs_bf16_raw
        want_unpack = sid in needs_full_unpack
        out = worker.run_stage(
            sid, task, items,
            final=final,
            download=(final or want_bf16 or want_unpack),
            raw_only=want_bf16,
        )
        if final:
            return np.ascontiguousarray(out, dtype=np.float32)
        if sid in needs_run_id:
            runs[sid] = worker.dispatches[-1]["run_id"]
        if want_bf16:
            f32 = np.frombuffer(out, dtype="<f4")
            if not np.isfinite(f32).all():
                raise RuntimeError(f"Non-finite values detected in raw fp32 output of {sid}")
            bf16_bytes[sid] = fp32_to_bf16_u16(f32).tobytes()
        elif want_unpack:
            outputs[sid] = out
        for cache in (runs, outputs, bf16_bytes):
            for k in list(cache):
                if last_use[k] <= i:
                    del cache[k]
    raise RuntimeError("empty binding graph")


def tile_starts(length: int, tile: int, overlap: int) -> list[int]:
    if tile >= length:
        return [0]
    stride = max(1, tile - overlap)
    starts = list(range(0, length - tile, stride))
    if not starts or starts[-1] != length - tile:
        starts.append(length - tile)
    return starts


def make_feather_weight(
    tile_out: int,
    overlap_out: int,
    has_top: bool,
    has_bottom: bool,
    has_left: bool,
    has_right: bool,
) -> np.ndarray:
    """Discard outer conv zero-padding halo (3/8 of overlap) and raised-cosine feather inner zone.

    On an overlap interval [0, O) between tile A (ending at O) and tile B (starting at 0):
      - Let d = floor(3 * O / 8) < O / 2, and ramp length r = O - 2 * d >= 1.
      - Tile B has weight 0 on [0, d), smooth raised-cosine 0->1 on [d, d + r), and 1 on [d + r, O).
      - Tile A is exact mirror: 1 on [0, d), 1->0 on [d, d + r), and 0 on [d + r, O).
    So wA + wB == 1.0 everywhere and corrupted boundary zero-padding pixels never enter the output!
    Outer image borders retain weight 1.0.
    """
    wy = np.ones((tile_out,), dtype=np.float64)
    wx = np.ones((tile_out,), dtype=np.float64)
    if overlap_out > 0:
        ov = min(overlap_out, tile_out // 2)
        d = (3 * ov) // 8
        r = max(1, ov - 2 * d)
        idx = np.arange(r, dtype=np.float64) + 0.5
        ramp = 0.5 * (1.0 - np.cos(math.pi * idx / float(r)))
        ramp = np.maximum(ramp, 1e-4)
        edge = np.zeros((d + r,), dtype=np.float64)
        edge[d:] = ramp
        if has_top:
            wy[: d + r] = np.minimum(wy[: d + r], edge)
        if has_bottom:
            wy[-(d + r) :] = np.minimum(wy[-(d + r) :], edge[::-1])
        if has_left:
            wx[: d + r] = np.minimum(wx[: d + r], edge)
        if has_right:
            wx[-(d + r) :] = np.minimum(wx[-(d + r) :], edge[::-1])
    return wy[:, None] * wx[None, :]


def image_metrics(got_hwc01: np.ndarray, ref_hwc01: np.ndarray) -> dict[str, float]:
    g = np.asarray(got_hwc01, dtype=np.float64)
    r = np.asarray(ref_hwc01, dtype=np.float64)
    diff = g - r
    mse = float(np.mean(diff * diff))
    psnr = 99.0 if mse < 1e-12 else float(10.0 * math.log10(1.0 / mse))
    gn = float(np.linalg.norm(g.ravel()))
    rn = float(np.linalg.norm(r.ravel()))
    cos = float(np.dot(g.ravel(), r.ravel()) / (gn * rn + 1e-12))
    return dict(cosine=cos, psnr_db=psnr, max_abs=float(np.max(np.abs(diff))))


def aggregate_ina226(dispatches: list[dict]) -> dict:
    qual = [d for d in dispatches if d.get("power_qualified") is True]
    missing = sum(int(d.get("power_missing_samples", 0)) for d in dispatches)
    samples = sum(int(d.get("power_sample_count", 0)) for d in dispatches)
    cov = sum(float(d.get("power_duration_s", 0.0)) for d in qual)
    energy_mj = sum(float(d.get("energy_mj", 0.0)) for d in qual)
    power_w = (energy_mj / (cov * 1000.0)) if cov > 0.0 else None
    rails = min((int(d.get("power_rail_count", 0)) for d in qual), default=0)
    complete = bool(len(dispatches) > 0 and len(qual) == len(dispatches) and missing == 0 and rails >= 18)
    return dict(
        required_rails=18,
        observed_min_rails=rails,
        total_dispatches=len(dispatches),
        qualified_dispatches=len(qual),
        complete=complete,
        samples=samples,
        missing_samples=missing,
        coverage_s=cov,
        energy_mj=energy_mj,
        power_w=power_w,
    )


def make_comparison_image(in_img: Image.Image, out_img: Image.Image, scale: int, role: str) -> Image.Image:
    bicubic = in_img.resize(out_img.size, pil_resample("BICUBIC"))
    w, h = out_img.size
    panel_w = min(w, 512)
    panel_h = round(panel_w * h / w)

    # Center crop zoomed 2x for micro-texture comparison
    cw, ch = max(64, w // 3), max(64, h // 3)
    cx0, cy0 = (w - cw) // 2, (h - ch) // 2
    crop_box = (cx0, cy0, cx0 + cw, cy0 + ch)
    crop_bic = bicubic.crop(crop_box).resize((panel_w // 2, panel_h), pil_resample("NEAREST"))
    crop_sr = out_img.crop(crop_box).resize((panel_w - panel_w // 2, panel_h), pil_resample("NEAREST"))
    split_crop = Image.new("RGB", (panel_w, panel_h))
    split_crop.paste(crop_bic, (0, 0))
    split_crop.paste(crop_sr, (panel_w // 2, 0))
    draw_split = ImageDraw.Draw(split_crop)
    draw_split.line([(panel_w // 2, 0), (panel_w // 2, panel_h)], fill="#66e7cd", width=2)

    p1 = bicubic.resize((panel_w, panel_h), pil_resample("BICUBIC"))
    p2 = out_img.resize((panel_w, panel_h), pil_resample("BICUBIC"))
    canvas = Image.new("RGB", (3 * panel_w + 32, panel_h + 44), "#111c29")
    draw = ImageDraw.Draw(canvas)
    titles = (f"Bicubic {scale}x", f"{role} ({w}x{h})", "Center Zoom: Bicubic | SR")
    colors = ("#c8d6e4", "#66e7cd", "#f6d365")
    for idx, (panel, title, color) in enumerate(zip((p1, p2, split_crop), titles, colors)):
        x0 = 8 + idx * (panel_w + 8)
        draw.text((x0, 12), title, fill=color)
        canvas.paste(panel, (x0, 34))
    return canvas


def resolve_chain_cmd(args) -> list[str]:
    if args.chain_bin is not None:
        bin_path = args.chain_bin.resolve()
    else:
        which_bin = shutil.which("opennpu-chain")
        candidates = (
            ROOT.parents[1] / "runtime" / "build" / "opennpu-chain",
            Path.cwd() / "runtime" / "build" / "opennpu-chain",
            ROOT / "bin" / "opennpu-chain",
            *( (Path(which_bin),) if which_bin else () ),
        )
        bin_path = next((c for c in candidates if c.is_file()), None)
        if bin_path is None:
            raise FileNotFoundError("Could not locate opennpu-chain; pass --chain-bin PATH")
    if args.qemu:
        return ["/usr/bin/qemu-aarch64-static", str(bin_path)]
    return [str(bin_path)]


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bundle", type=Path, required=True, help="Path to compiled SR bundle directory")
    ap.add_argument("--input", type=Path, required=True, help="Path to input RGB PNG image")
    ap.add_argument("--out-dir", type=Path, required=True, help="Output directory for result.png, comparison.png, receipt.json")
    ap.add_argument("--overlap", type=int, default=None, help="Overlap in input pixels between neighboring tiles (default: auto tile_in//4, e.g. 16 for 64px or 8 for 32px)")
    ap.add_argument("--profile", choices=sorted(CLOCKS), default="160m")
    ap.add_argument("--bitstream-sha256", default=None)
    ap.add_argument("--chain-bin", type=Path, default=None, help="Path to opennpu-chain executable")
    ap.add_argument("--resident-mb", type=int, default=1280, help="Max resident DDR budget in MiB (default: 1280 holds all 71 RRDB stages with 0 evictions; 512 also works via LRU)")
    ap.add_argument("--stage-timeout", type=int, default=60, help="Per-stage timeout in seconds (default: 60)")
    ap.add_argument("--ref-image", type=Path, default=None, help="Optional FP32 reference PNG for full-image PSNR/cosine")
    ap.add_argument("--mock", action="store_true", help="Mock hardware execution (for QEMU/host testing)")
    ap.add_argument("--qemu", action="store_true", help="Run AArch64 opennpu-chain under /usr/bin/qemu-aarch64-static")
    args = ap.parse_args()

    if args.bitstream_sha256 is None and args.profile == "140m":
        args.bitstream_sha256 = PIN140
    elif args.bitstream_sha256 is None and args.profile == "160m":
        args.bitstream_sha256 = PIN160
    if args.bitstream_sha256 and not re.fullmatch(r"[a-f0-9]{64}", args.bitstream_sha256):
        ap.error("--bitstream-sha256 must be 64 lowercase hex characters")
    if args.overlap is not None and args.overlap < 0:
        ap.error("--overlap must be >= 0")

    boot_id = None
    bitstream_live_verified = False
    if not args.mock:
        boot_id = verify_live_deployment(args.profile, args.bitstream_sha256)
        bitstream_live_verified = True

    bundle = SRBundle(args.bundle)
    contract = bundle.contract
    scale = int(contract["scale"])
    tile_in_h, tile_in_w = int(contract["tile_in_hw"][0]), int(contract["tile_in_hw"][1])
    tile_out_h, tile_out_w = int(contract["tile_out_hw"][0]), int(contract["tile_out_hw"][1])
    if tile_in_h != tile_in_w or tile_out_h != tile_in_w * scale or tile_out_w != tile_in_w * scale:
        raise ValueError(f"Unsupported non-square/mismatched tile contract: {contract}")
    tile_in = tile_in_h
    tile_out = tile_out_h
    unshuffle = int(contract.get("pixel_unshuffle", 1))
    req_overlap = (tile_in // 4) if args.overlap is None else args.overlap
    overlap = min(req_overlap, tile_in // 2)

    in_img = Image.open(args.input).convert("RGB")
    in_arr = np.asarray(in_img, dtype=np.float32) / 255.0  # HWC [0, 1]
    h_orig, w_orig, _ = in_arr.shape
    pad_h = max(0, tile_in - h_orig)
    pad_w = max(0, tile_in - w_orig)
    if pad_h > 0 or pad_w > 0:
        in_pad = np.pad(in_arr, ((0, pad_h), (0, pad_w), (0, 0)), mode="reflect")
    else:
        in_pad = in_arr
    h_pad, w_pad, _ = in_pad.shape

    ys = tile_starts(h_pad, tile_in, overlap)
    xs = tile_starts(w_pad, tile_in, overlap)
    total_tiles = len(ys) * len(xs)
    out_h_pad, out_w_pad = h_pad * scale, w_pad * scale

    acc = np.zeros((3, out_h_pad, out_w_pad), dtype=np.float64)
    wsum = np.zeros((out_h_pad, out_w_pad), dtype=np.float64)

    chain_cmd = resolve_chain_cmd(args)
    chain_sha = sha256_file(Path(chain_cmd[-1]))
    plan = plan_graph(bundle)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    t_wall_start = time.monotonic()
    t_disp_total = 0.0
    tile_cycles: list[int] = []

    shm_base = os.environ.get("TMPDIR") or str(args.out_dir)
    Path(shm_base).mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=shm_base, prefix=".sr_work_") as tmp_dir:
        worker = PersistentResident(
            chain_cmd,
            Path(tmp_dir),
            profile=args.profile,
            resident_mb=args.resident_mb,
            stage_timeout=args.stage_timeout,
            mock=args.mock,
        )
        try:
            tile_idx = 0
            for y0 in ys:
                for x0 in xs:
                    tile_idx += 1
                    tile_hwc = in_pad[y0 : y0 + tile_in, x0 : x0 + tile_in, :]
                    tile_nchw = np.ascontiguousarray(tile_hwc.transpose(2, 0, 1)[None], dtype=np.float32)
                    tile_model_in = pixel_unshuffle_np(tile_nchw, unshuffle)

                    d_before = len(worker.dispatches)
                    td0 = time.monotonic()
                    tile_out_nchw = run_single_tile(worker, bundle, plan, tile_model_in)
                    t_disp_total += time.monotonic() - td0
                    d_slice = worker.dispatches[d_before:]
                    cyc = sum(int(d["cycles"]) for d in d_slice)
                    tile_cycles.append(cyc)

                    oy0, ox0 = y0 * scale, x0 * scale
                    w2d = make_feather_weight(
                        tile_out,
                        overlap * scale,
                        has_top=(y0 > 0),
                        has_bottom=(y0 + tile_in < h_pad),
                        has_left=(x0 > 0),
                        has_right=(x0 + tile_in < w_pad),
                    )
                    acc[:, oy0 : oy0 + tile_out, ox0 : ox0 + tile_out] += tile_out_nchw[0].astype(np.float64) * w2d[None, :, :]
                    wsum[oy0 : oy0 + tile_out, ox0 : ox0 + tile_out] += w2d

                    if tile_idx == 1 or tile_idx == total_tiles or tile_idx % 8 == 0:
                        print(
                            f"[{contract['name']}] tile {tile_idx:3d}/{total_tiles} "
                            f"pos=({y0},{x0}) cycles={cyc:,} pl_ms={cyc / (CLOCKS[args.profile] * 1e3):.2f}",
                            flush=True,
                        )
        finally:
            worker.close()

    total_wall_s = time.monotonic() - t_wall_start
    out_chw = np.clip(acc / np.maximum(wsum[None, :, :], 1e-12), 0.0, 1.0)
    out_hwc = out_chw[:, : h_orig * scale, : w_orig * scale].transpose(1, 2, 0).astype(np.float32)
    out_u8 = np.rint(out_hwc * 255.0).astype(np.uint8)
    out_img = Image.fromarray(out_u8, mode="RGB")

    res_path = args.out_dir / "result.png"
    cmp_path = args.out_dir / "comparison.png"
    rec_path = args.out_dir / "receipt.json"

    role = "ZCU102 Silicon SR" if not args.mock else "Mock AArch64 SR"
    res_sha = save_png_atomic(res_path, out_img)
    cmp_sha = save_png_atomic(cmp_path, make_comparison_image(in_img, out_img, scale, role))

    ref_metrics = None
    if args.ref_image is not None:
        ref_arr = np.asarray(Image.open(args.ref_image).convert("RGB"), dtype=np.float32) / 255.0
        if ref_arr.shape != out_hwc.shape:
            raise ValueError(f"--ref-image shape {ref_arr.shape} != output shape {out_hwc.shape}")
        ref_metrics = image_metrics(out_hwc, ref_arr)

    total_cycles = sum(tile_cycles)
    freq_mhz = CLOCKS[args.profile]
    total_pl_ms = total_cycles / (freq_mhz * 1e3)
    ina = aggregate_ina226(worker.dispatches)

    receipt = dict(
        schema="opennpu.zcu102.tiled_sr_receipt.v1",
        generated_utc=dt.datetime.now(dt.timezone.utc).isoformat(),
        bundle_name=contract["name"],
        bundle_inventory_sha256=bundle.inventory_sha256,
        tile_contract=contract,
        profile=args.profile,
        frequency_mhz=freq_mhz,
        bitstream_sha256=args.bitstream_sha256,
        bitstream_live_verified=bitstream_live_verified,
        deployment_boot_id=boot_id,
        mock=args.mock,
        qemu=args.qemu,
        chain_bin_sha256=chain_sha,
        worker_pid=worker.pid,
        worker_rc=worker.worker_rc,
        input_png_sha256=sha256_file(args.input),
        input_hw=[h_orig, w_orig],
        output_hw=[h_orig * scale, w_orig * scale],
        tile_grid=dict(
            tile_in=tile_in,
            tile_out=tile_out,
            overlap_in=overlap,
            tiles_y=len(ys),
            tiles_x=len(xs),
            total_tiles=total_tiles,
        ),
        total_dispatches=len(worker.dispatches),
        total_hw_cycles=total_cycles,
        mean_cycles_per_tile=total_cycles / float(total_tiles),
        total_pl_ms=total_pl_ms,
        mean_pl_ms_per_tile=total_pl_ms / float(total_tiles),
        dispatch_wall_s=t_disp_total,
        total_wall_s=total_wall_s,
        resident_stats=worker.resident_stats,
        ina226=ina,
        ref_image_metrics=ref_metrics,
        result_png="result.png",
        result_png_sha256=res_sha,
        comparison_png="comparison.png",
        comparison_png_sha256=cmp_sha,
        passed=bool(worker.worker_rc == 0 and len(worker.dispatches) == total_tiles * len(bundle.ids)),
    )
    atomic_write(rec_path, receipt)
    if hasattr(os, "sync"):
        os.sync()

    print(
        f"DONE [{contract['name']}]: {w_orig}x{h_orig} -> {w_orig*scale}x{h_orig*scale} "
        f"({total_tiles} tiles, {len(worker.dispatches)} dispatches, "
        f"PL={total_pl_ms:.2f} ms, wall={total_wall_s:.2f} s, "
        f"power_w={ina['power_w']}, result_sha256={res_sha[:16]}...)",
        flush=True,
    )
    if not receipt["passed"]:
        sys.exit(1)


if __name__ == "__main__":
    main()
