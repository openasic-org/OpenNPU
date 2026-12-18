# OpenNPU v1.0 Compiler, Verifier & Extension Guide

OpenNPU ships a **zero-model-specialization** compiler (`python/opennpu/`) that lowers standard PyTorch and ONNX (Opset 14–18) computation graphs directly to verified 64-byte OpenNPU instruction streams.

## 1. CLI Reference (`opennpu`)

Install once on your development machine:

```bash
pip install -e ".[host]"          # Core compiler + PyTorch/ONNX frontends
pip install -e ".[host,recipes]"  # Optional: add Hugging Face / TorchVision recipe downloads
```

| Command | Purpose |
| :--- | :--- |
| `opennpu compile --onnx model.onnx --quant bf16\|int8\|w4g32 --partition auto --out ./bundle` | Compile an ONNX graph (auto-partitioning large graphs into multi-stage bundles) |
| `opennpu compile --torch mod.py:build_model --input-shape 1,3,224,224 --out ./bundle` | Compile a PyTorch `nn.Module` directly |
| `opennpu compile --recipe <name> --dry-run` | Inspect the recipe compilation plan without downloading weights |
| `opennpu compile --recipe <name> --weights-dir <dir> --out ./bundle` | Compile a Model Zoo recipe from local weights (or pass `--hf-repo <owner/repo> [--hf-endpoint https://hf-mirror.com]`) |
| `opennpu verify ./bundle [--strict]` | Run the non-circular binary symbolic memory verifier across all stages |
| `opennpu run ./bundle [--input <file>] --mode resident\|audit --backend zcu102\|mock --out-dir ./results [--power]` | Execute a compiled bundle on ZCU102 or offline mock |
| `opennpu fetch --source github\|hf\|hf-mirror --repo <owner/repo> --pack <id> --sums <SHA256SUMS> --packs-dir ./prebuilt_packs` | Download and SHA-256 verify prebuilt bitstreams and model packs |
| `opennpu doctor [--backend zcu102]` | Check Python dependencies, compiled C11 binaries, and (with `--backend zcu102`) UIO device discovery |

## 2. Compilation Pipeline

1. **Zero-Specialization Frontends (`opennpu/frontend/`)**: Canonicalizes PyTorch and ONNX (Opset 14–18) into a unified typed Graph IR. Unsupported casts (`FLOAT → INT64 → FLOAT`), non-unit `alpha` mismatches, Boolean attention masks, and training-mode Dropout are rejected explicitly rather than silently miscompiled.
2. **Automatic Multi-Stage Partitioner (`opennpu/scheduler/partitioner.py`)**: Splits graphs exceeding single-page scratchpad capacity into topological stages with peak live-set accounting and pre-lowering source reference checks.
3. **3-Engine Overlap Scheduler & Bank Coloring (`opennpu/scheduler/`)**: Assigns disjoint weight/activation banks (`W0/W1`, `X0/X1`), promotes cross-page SRAM residency, packs 2D Micro-Loops, and schedules concurrent `DMA ‖ PE ‖ VPU` issue.
4. **Non-Circular Binary Symbolic Memory Verifier (`opennpu/verifier/symmem.py`)**: Independently decodes emitted binary streams (`image.bin`), checks byte-level SRAM/DDR/IMEM liveness (distinguishing strided hulls from definite row writes), verifies alignment, 40-bit bounds, and M=1 W4 fold legality, and intercepts injected faults before hardware execution.

## 3. Adding a Custom Operator or Customizing a Schedule

See [`examples/custom_op/`](https://github.com/yanxi-lin/OpenNPU/tree/main/examples/custom_op/) for a hands-on guide covering:
- Mapping a new PyTorch/ONNX op in `python/opennpu/frontend/`
- Emitting a parameterized 64-bit VPU microprogram in `python/opennpu/lowering/vpu_microcode.py`
- Verifying against an independent pre-lowering source oracle + `opennpu verify ./bundle --strict` + Verilator (`make sim`).

## Numeric limits

The FP32 Sin and Cos kernels use split-period range reduction for finite arguments up to `|x| = 2^27` radians. Inputs beyond that bound saturate to the nearest endpoint before reduction. Results are clamped to [−1, 1]. Reduce larger angles upstream if phase matters. Static additive softmax masks accept finite biases and negative infinity, with at least one visible key per row. Batch-one audio time reductions use an explicit FP32 transpose. Unsupported alignments or scratch sizes fail compilation.
