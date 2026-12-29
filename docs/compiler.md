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

See [`examples/custom_op/`](https://github.com/openasic-org/OpenNPU/tree/main/examples/custom_op/) for a hands-on guide covering:
- Mapping a new PyTorch/ONNX op in `python/opennpu/frontend/`
- Emitting a parameterized 64-bit VPU microprogram in `python/opennpu/lowering/vpu_microcode.py`
- Verifying against an independent pre-lowering source oracle + `opennpu verify ./bundle --strict` + Verilator (`make sim`).

## Numeric limits

The FP32 Sin and Cos kernels use split-period range reduction for finite arguments up to `|x| = 2^27` radians. Inputs beyond that bound saturate to the nearest endpoint before reduction. Results are clamped to [−1, 1]. Reduce larger angles upstream if phase matters. Static additive softmax masks accept finite biases and negative infinity, with at least one visible key per row. For eligible unmasked FP32 score matrices the compiler applies scaling before launching the pipelined unit-scale softmax program. A short square attention mask can use the causal instruction when its static bytes prove that each query sees exactly the keys through its own position. Other masks use the explicit visibility rows. The centered LayerNorm stream checks the reciprocal square root against a second estimate with a slightly smaller argument. This avoids a factor-of-two error near the last interpolation bin below powers of four.

Batch-one spatial L2 reductions support the two spatial axes in NCHW and NHWC when the channel count is a multiple of 16. Squared values pass through BF16 before the PE sum. A flattened NCHW image followed by a swap of channels and tokens can reuse the existing pixel rows. Batch-one audio time reductions use an explicit FP32 transpose. Unsupported alignments or scratch sizes fail compilation.

ONNX `Resize` with `mode=nearest` uses pixel repetition on NCHW inputs. Supply constant sizes or scales that preserve batch and channels and enlarge each spatial axis by a positive integer factor. The importer accepts `half_pixel` and `pytorch_half_pixel` with either nearest rounding rule (`round_prefer_floor` or `round_prefer_ceil`). For `asymmetric`, use `floor` or use `round_prefer_floor` with factors of at most two. For unchanged sizes, these coordinate modes and `align_corners` also accept all four rounding rules. Other combinations raise a diagnostic.

## Quantized panels

Static integer powers from 1 through 16 use a view or a sequence of FP32 squares and multiplies. Keep intermediate values in the finite FP32 range. Leading-axis flips and rolls compose as row permutations when the last feature axis stays fixed. Packed images use the spatial axes instead.

For large, unit-stride depthwise filters, the compiler can split a contiguous output into disjoint row bands. The VPU streams shifted planes in one tensor bank. In the other bank a window load feeds a diagonal BF16 matrix with FP32 output. The PE uses shared exponents within a stripe, so a large input can round smaller values in adjacent channels. Aligned row pairs can use a bias. Each bank holds the FP32 bias and applies it once after accumulation. Filters with a large exponent spread within a channel stay on the VPU. The split also requires enough space for the window, weights, output and bias scratch. Live activation ranges still matter for diagonal products.

Batch-one Conv1d supports grouped filters, explicit left and right padding, and static same or valid padding. With an even effective kernel, PyTorch and ONNX SAME_UPPER put the extra zero on the right. ONNX SAME_LOWER puts it on the left.

The matrix engine checks physical dimensions. W4-g32 projections pad both axes to multiples of 32 with zero weights and expose only the logical output columns. Single-output projections stay in BF16 to preserve scalar precision and avoid 31 idle lanes. INT8 calibration includes the zero-filled reduction tail in the convolution weight digest so it matches the packed PE panel. A missing calibration scale or a final 16-column group can still leave BF16 work in a quantized graph. Check the per-stage `final_int8_op2_count`, `final_w4_op2_count` and `final_bf16_op2_count` in `schedule.json` to see which paths ran.

## Reading cycle estimates

With the default v1 S5 scheduler, each stage records two estimates in the `matrix`
section of `schedule.json`.

- `scheduler.model_cycles_after` is the score used to select the order.
  Compare it with `scheduler.model_cycles_before` to evaluate the search.
- `final_model_cycles` evaluates the chosen pages after cross-page moves and
  OP4 fusion. It models dependencies and concurrent engines within each page,
  then sums page durations. The individual `engine_cycle_totals` use the same
  command costs and can overlap. Older bundles may omit the final estimate.

For v1 OP2, the final estimate converts matrix issue steps into shell clocks
and accounts for concurrent activation unpacking and weight loads. For example,
a non-W4 4×64 tile reads four times as many weight lines per K stripe as a
16×16 tile. The separate single-row W4 fold path keeps its existing model.

The per-command fill and drain allowance (48 shell clocks), per-stripe
handoffs (1, 3 or 6) and tile overheads (6 or 18) approximate isolated v1 RTL
timings from PE launch to completion. Short tiles and memory stalls can still
dominate. The model excludes host time and does not simulate page fetch or
DDR backpressure. Use [RTL simulation](simulation.md) to measure task cycles.
