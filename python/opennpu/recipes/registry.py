"""Public recipe API. All model and ML-library imports are lazy."""
from __future__ import annotations

from contextvars import ContextVar
import hashlib
import json
from pathlib import Path
import re
import os
from urllib.parse import urlsplit

_CATALOG = json.loads(Path(__file__).with_name("catalog.json").read_text(encoding="utf-8"))
_IMAGE = ContextVar("calibration_image", default=None)
_VISAGE = {
    "reference/RESULT.json": "db868897e2067d3f1b907abeb087a4ee09ac62ce826ddd036e0b988f5185a6c5",
    "reference/INPUT.json": "915e01674067a16d98de16ac8f7ee2c381660a5a3a32547255af7a471a990b4c",
    "reference/TRAJECTORY.npz": "d65a5db190484703c8027eca3a883e26d9f74a2484df5e212f84e360434386dd",
    "visage_image-1.0.1-py3-none-any.whl": "f2c02a5ffee4f1625593326e4889d13d7e0a579f5ca7c570237df75925a5e1db",
}
_DOG_SHA256 = "f3f87bb8ab3c26c7ecfd3ac60421d7f32b0503d1d6c5baf8bac42ed93d86351a"


def digest(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def names():
    return list(_CATALOG)


def plan(name):
    """Describe one build without accessing model weights, ML frameworks or the network."""
    from copy import deepcopy

    if name not in _CATALOG:
        raise ValueError("Unknown recipe. Run opennpu list-recipes")
    row = deepcopy(_CATALOG[name])
    vision = row["family"] == "vision_audio"
    llm = row["family"] == "llm_vlm_ssm"
    row.update(
        host_requires=["numpy", "torch", "transformers", "safetensors", "Pillow"],
        hf_requires=["huggingface_hub"] if name != "visage_image" else [],
        precision="BF16 + W4-g32 on selected projections" if llm else "BF16",
        download_note="weight_bytes excludes tokenizer/config metadata and local calibration assets",
        input_directory="HF snapshot with config and applicable tokenizer/image processor files",
        provenance="Historical whole-network receipt. Regenerated stages need separate validation.",
        tiny="BF16 synthetic residual feed-forward fragment, no checkpoint or hardware measurement",
    )
    if name in ("resnet18", "resnet50", "mobilenetv2"):
        row["tiny"] = "BF16 synthetic residual CNN block, no checkpoint or hardware measurement"
    if (vision and name != "whisper_tiny") or name == "smolvlm2_256m":
        row["calibration"] = {
            "optional": "Set OPENNPU_SAMPLE_IMAGE or place sample.jpg in the checkpoint folder. Otherwise use a generated color ramp.",
            "original_image_sha256": _DOG_SHA256,
        }
    if name == "mobilenetv2":
        row["calibration"]["warning"] = ("Stride-2 padding differs from upstream. Top-1 agreement is required. "
                                         "Supply the original sample image. The generated ramp fails this check.")
    if name == "whisper_tiny":
        row["calibration"] = "Seeded synthetic spectrogram and a fixed English decoder prefix"
    if llm:
        row["scope"] = "Fixed inputs and a reference-selected top-256 vocabulary subset for validation"
    if name == "visage_image":
        row["input_directory"] = "Local only. Put each model in its model_id subdirectory."
        row["extra_files_sha256"] = dict(_VISAGE)
    return row


def sample_image():
    import numpy as np
    from PIL import Image

    if _IMAGE.get() is not None:
        with Image.open(_IMAGE.get()) as im:
            return im.convert("RGB")
    y, x = np.indices((256, 256), dtype=np.uint8)
    return Image.fromarray(np.stack((x, y, x ^ y), axis=-1))


def plan_build(name, weights_dir, hf_repo, hf_endpoint, tiny, *, dry_run=False):
    """Check the requested sources without opening or downloading any weights."""
    row = plan(name)
    if tiny:
        if weights_dir or hf_repo:
            raise ValueError("Tiny mode never consumes weights. Omit --hf-repo and --weights-dir")
        return row
    if dry_run and not (weights_dir or hf_repo):
        return row
    if bool(weights_dir) == bool(hf_repo):
        raise ValueError("Select exactly one of --weights-dir or --hf-repo, or use a tiny fragment")
    if hf_repo:
        if name == "visage_image":
            raise ValueError("Visage needs three checkpoints, wheel and reference data. Use --weights-dir")
        if hf_endpoint:
            url = urlsplit(hf_endpoint)
            if (url.scheme != "https" or not url.hostname or url.username is not None
                    or url.password is not None or url.fragment or url.query):
                raise ValueError("Use an HTTPS HF endpoint without credentials, query or fragment")
    return row


def _resolve_weights(row, weights_dir, hf_repo, hf_endpoint):
    multi = row["name"] == "visage_image"
    if hf_repo:
        # Restrict downloads to the inventory and inert config/tokenizer assets.
        # Mirror repositories must expose the same revision and weight hashes.
        from huggingface_hub import snapshot_download
        revision = row["weights"][0]["revision"]
        root = Path(snapshot_download(
            repo_id=hf_repo, endpoint=hf_endpoint, token=False, max_workers=1,
            revision=revision if re.fullmatch("[0-9a-f]{40}", revision) else "main",
            allow_patterns=[w["weight_file"] for w in row["weights"]] + [
                "*.json", "merges.txt", "vocab.txt", "tokenizer.model", "*.spm"],
        ))
    else:
        root = Path(weights_dir).expanduser().resolve()
        if not multi and (root / row["weights"][0]["model_id"]).is_dir():
            root = root / row["weights"][0]["model_id"]
    for f in row["weights"]:
        base = root / f["model_id"] if multi else root
        path = base / f["weight_file"]
        if not path.is_file():
            raise FileNotFoundError(f"Missing {f['model_id']}/{path.name}. Check opennpu compile --recipe {row['name']} --dry-run")
        if path.stat().st_size != f["bytes"] or digest(path) != f["sha256"]:
            raise ValueError(f"Weight mismatch for {f['model_id']}/{path.name}")
    for rel, sha in row.get("extra_files_sha256", {}).items():
        if not (root / rel).is_file() or digest(root / rel) != sha:
            raise ValueError(f"Missing or mismatched Visage dependency {rel}")
    return root


def build(name, weights_dir=None, hf_repo=None, hf_endpoint=None, tiny=False, work_dir=None):
    """Return a custom ONNX compile request, or a directory containing a compiled WholeNet bundle."""
    row = plan_build(name, weights_dir, hf_repo, hf_endpoint, tiny)
    work = Path(work_dir)
    work.mkdir(parents=True, exist_ok=True)
    if tiny:
        from .tiny import export
        return export(name, work)

    root = _resolve_weights(row, weights_dir, hf_repo, hf_endpoint)
    from .whole import emit
    target = work / "whole_bundle"
    sample = root / "sample.jpg"
    if isinstance(row.get("calibration"), dict) and os.getenv("OPENNPU_SAMPLE_IMAGE"):
        sample = Path(os.environ["OPENNPU_SAMPLE_IMAGE"])
        if not sample.is_file():
            raise ValueError("OPENNPU_SAMPLE_IMAGE does not name a readable file")
    token = _IMAGE.set(sample if sample.is_file() else None)
    try:
        emit(row, root, target)
    finally:
        _IMAGE.reset(token)
    return {"wholenet": str(target)}


def verify(root):
    from .whole import verify_bundle
    return verify_bundle(Path(root))
