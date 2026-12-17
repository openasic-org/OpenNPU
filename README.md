<p align="center">
  <img src="docs/assets/opennpu_banner.svg" alt="OpenNPU v1.0 — VIPLAB, Fudan University × StarSilicon" width="100%"/>
</p>

<p align="center">
  <a href="README_ZH.md">中文</a> ·
  <a href="https://yanxi-lin.github.io/OpenNPU/">Website</a> ·
  <a href="https://yanxi-lin.github.io/OpenNPU/#leaderboard">Pareto leaderboard</a> ·
  <a href="#5-minute-quickstart">Quickstart</a> ·
  <a href="LICENSE">Apache-2.0</a> ·
  <a href="LICENSES/GPL-2.0-only.txt">GPL-2.0-only</a>
</p>

**OpenNPU v1.0** is an open-source FPGA accelerator and software stack. VIPLAB at Fudan University and StarSilicon ran **12 real-weight models across eight families** on one frozen ZCU102 bitstream. Switching between convolutional networks, language models and diffusion models requires no RTL changes or hardware resynthesis.

[Simulate without a board](docs/simulation.md) · [Architecture](docs/architecture.md) · [Compiler](docs/compiler.md) · [Model zoo](docs/model_zoo.md) · [ZCU102 guide](docs/zcu102.md) · [Prebuilt packs](https://huggingface.co/datasets/yanxi-lin/OpenNPU-v1.0-prebuilt)

## How one bitstream runs many models

The PyTorch and ONNX frontends lower models to a shared graph IR. The compiler partitions the graph and schedules DMA, matrix and vector operations concurrently. A symbolic verifier checks the resulting stream of 64-byte instructions. The PE array switches between three geometries while the vector unit runs microcode for normalization and activation.

<p align="center">
  <a href="docs/assets/architecture.svg"><img src="docs/assets/architecture.svg" alt="Control and memory paths, clock domains, matrix and vector engines" width="100%"/></a>
</p>

## Why OpenNPU?

- **Hardware data path**: A 0-cycle morphable 256-DSP PE array (`16×16` prefill/conv · `4×64` wide-N decode · `4×16×4K` K-reduction with zero-DSP `W4-g32` dequantization) paired with a programmable 8-lane SIMD VPU and 6-port 40-bit DMA (`4×HP + 2×HPC`, 16 GiB Seg-MMU).
- **Zero-Specialization PyTorch & ONNX Compiler**: Compile standard PyTorch `nn.Module` or ONNX (Opset 14–18) graphs via one command (`opennpu compile`), with automatic multi-stage graph partitioning, 3-engine overlap scheduling (`DMA ‖ PE ‖ VPU`), and a non-circular binary symbolic memory verifier (`opennpu verify`).
- **Fast Single-Process C11 Resident Runtime**: Unified `libopennpu_hal` hardware abstraction, Linux 40-bit CMA driver (`opennpu_mem.ko`), and single-process resident execution (`opennpu-chain`) that loads weights once and runs multi-stage/diffusion loops without Python cold-reload overhead.
- **Turnkey & Hackable**: Run silicon-verified prebuilt models on ZCU102 in minutes, compile your own custom models without touching RTL, or customize operators, schedules, and SystemVerilog RTL with deterministic Verilator verification — and submit your design to the open [ZCU102 Pareto Leaderboard](benchmarks/README.md).

---

## 5-Minute Quickstart

[Run your own model without an FPGA](docs/simulation.md)

### 1. Install, Verify & Simulate (No FPGA Required)

> **Platform Note**: Linux (Ubuntu 22.04/24.04) is natively supported for the full stack. On **Windows**, `opennpu compile` and `opennpu verify` run natively, while C11 runtime builds (`make build`), `--backend mock`, and cycle-accurate Verilator RTL simulation run seamlessly inside **WSL2 (Ubuntu)** or Docker.

```bash
git clone https://github.com/yanxi-lin/OpenNPU.git && cd OpenNPU
pip install -e ".[host]"
make build

# 1) Non-circular binary verification & mock resident execution (zero hardware)
opennpu verify examples/offline_demo --strict
opennpu run examples/offline_demo --backend mock --out-dir build/demo_resident

# 2) Cycle-accurate SystemVerilog RTL simulation via Verilator (no FPGA needed)
make -C rtl/sim lint smoke
opennpu verify examples/offline_demo --strict --rtl rtl/sim/build/opennpu_sim
python3 -B examples/quickstart/compare_pytorch_vs_rtl.py --sim rtl/sim/build/opennpu_sim
```

### 2. Compile Your Own PyTorch or ONNX Model

```bash
# Compile any supported ONNX model with automatic multi-stage partitioning
opennpu compile --onnx my_model.onnx --quant bf16 --partition auto --out ./my_bundle

# Or compile a PyTorch nn.Module directly
opennpu compile --torch examples/quickstart/model.py:build_model --input-shape 1,64 --out ./my_bundle

# Or inspect any of the 12 Model Zoo recipes (pass --weights-dir DIR --out ./r18 for full build)
opennpu compile --recipe resnet18 --dry-run
```

### 3. Deploy & Run on Physical ZCU102 (Zero-Reboot)

```bash
# On ZCU102 (Ubuntu / Linux 5.15+ ARM64):
pip install -e ".[board]"
make build && make driver

# Fetch the verified 140/280 MHz bitstream and starter prebuilt packs (using SHA256SUMS from GitHub Releases)
opennpu fetch --source github --repo yanxi-lin/OpenNPU --pack hardware --sums SHA256SUMS --packs-dir ./prebuilt_packs
opennpu fetch --source github --repo yanxi-lin/OpenNPU --pack starter --sums SHA256SUMS --packs-dir ./prebuilt_packs
sudo ./fpga/zcu102/scripts/board_up.sh --execute --owner "$USER"
opennpu doctor --backend zcu102

# Execute a compiled bundle in fast resident mode with 18-rail INA226 board power telemetry
opennpu run ./my_bundle --backend zcu102 --mode resident --power --out-dir ./results_zcu102

# Clean zero-reboot teardown
sudo ./fpga/zcu102/scripts/board_down.sh --execute
```

---

## ZCU102 measurements and kernel projections (139.986 / 279.972 MHz)

All measurements below come directly from raw hardware receipts stored in [`benchmarks/receipts/`](benchmarks/receipts/) on a physical ZCU102 (`XCZU9EG`, `207,885 LUT [75.9%]`, `636.5 BRAM36 [69.8%]`, `342 DSP48E2 [13.6%]`, 6-port 40-bit `4×HP + 2×HPC`):

| Workload / Family | Precision | Silicon Cycles | Pure PL Latency | Board Power (18-rail) | Verification / Output |
| :--- | :---: | ---: | ---: | ---: | :--- |
| **ResNet-18** (CNN, 10 stages) | BF16 | 6,629,435 | 47.36 ms | 4.39 W | Exact Top-1 ImageNet class |
| **ResNet-50** (CNN, 18 stages) | BF16 | 15,683,910 | 112.04 ms | 4.41 W | Exact Top-1 ImageNet class |
| **Whisper-Tiny** (Audio, 11 stages) | BF16 | 3,786,870 | 27.05 ms | 4.33 W | Qualified whole-network |
| **TinyCLIP ViT-8M** (Vision-Lang, 24 stages) | BF16 | 6,030,705 | 43.08 ms | 4.30 W | Text cos 0.99999 / Img 0.986 |
| **Mamba-2 370M** (SSM, 145 stages) | W4-g32 | 16,719,906 | 119.44 ms | 4.25 W | Qualified whole-network |
| **Gated-DeltaNet 340M** (Linear Attn, 73 stages) | W4-g32 | 16,779,424 | 119.87 ms | 4.27 W | Qualified whole-network |
| **Qwen3-0.6B** (LLM, 29 stages) | W4-g32 | 22,368,584 | 159.79 ms | 4.37 W | Qualified whole-network |
| **Qwen3-1.7B** (LLM, 29 stages) | W4-g32 | 64,615,358 | 461.58 ms | 4.73 W | Qualified whole-network |
| **SmolVLM2-256M** (VLM, vision / text) | BF16/W4 | 57.79M / 5.91M | 412.9 / 42.2 ms | 5.05 / 4.26 W | Branches pass; combined 46-stage text cos 0.891 vs 0.90 gate |
| **Visage-Image** (Diffusion, `all-77-chain`) | BF16 | 372,019,202 | 2.66 s | 4.99 W | **59.48 dB** tensor PSNR (`256×256` portrait) |
| **Qwen3-0.6B Decode Kernels** (7-Bin W4 Fold) | W4-g32 | 148,523 / layer | **33.66 tok/s** (T=1 proj.) · **101.52 nodes/s** (T=4) | 4.25 W | `1.305×` fold speedup · `8.34 GB/s` effective |
| **SmolVLM2 Text Decode Kernels** (7-Bin W4 Fold) | W4-g32 | 40,535 / layer | **115.12 tok/s** (T=1 proj.) · **358.96 nodes/s** (T=4) | 4.25 W | `1.258×` fold speedup · `6.88 GB/s` effective |

> **Evidence Transparency**: Layer-based decode tok/s projections come from measured 7-Bin hardware kernels (excluding host sampling/unrepresented attention). See [`docs/model_zoo.md`](docs/model_zoo.md) and [`benchmarks/README.md`](benchmarks/README.md) for exact measurement scopes, prebuilt pack availability, and third-party weight licenses.

<p align="center">
  <img src="docs/assets/fig1_llm_decode_efficiency.png" alt="OpenNPU v1.0 W4-g32 LLM/VLM decode kernel projections and Fold efficiency on ZCU102" width="100%"/>
</p>

<p align="center">
  <img src="docs/assets/fig4_silicon_footprint_accuracy.png" alt="XCZU9EG resources and 1.017× median board-to-simulator cycle ratio" width="100%"/>
</p>

<p align="center">
  <img src="docs/assets/visage_silicon_gallery.png" alt="ZCU102 Silicon Visage-Image Output vs PyTorch FP32 Reference" width="100%"/>
</p>

---

## Repository Structure

```text
OpenNPU/
├── rtl/                 # Clean, unified SystemVerilog hardware (top, pe, vpu, dma, memory, control, arith, sim)
├── fpga/zcu102/         # ZCU102 Vivado build flows, 6-port 40-bit DTSI, XDC, and zero-reboot board scripts
├── runtime/             # C11/C++17 HAL, 40-bit Linux CMA driver (GPL-2.0-only), resident runner, ggml backend
├── python/opennpu/      # Unified Python package (`opennpu` CLI): frontends, IR, scheduler, verifier, 12 recipes
├── examples/            # 5-minute quickstart, built-in offline demo, and custom operator tutorial
├── benchmarks/          # Open ZCU102 Pareto leaderboard, anti-spoofing verifier, and raw silicon receipts
├── docs/                # Interactive static website (GitHub Pages), high-res figures, and technical guides
├── tests/               # Full-stack unit, integration, Verilator, ARM64 QEMU, and release checks
└── release/             # Release bundling and detached offline Ed25519 signing helpers
```

---

## Community ZCU102 Pareto Leaderboard

Building an FPGA NPU on ZCU102? OpenNPU hosts an open, anti-spoofing **Pareto Leaderboard** comparing throughput, efficiency, resource footprint, and architectural generality across verified hardware submissions.

- Explore the [interactive leaderboard](https://yanxi-lin.github.io/OpenNPU/#leaderboard) and generate a JSON draft.
- Read the rules & verify locally: `python3 benchmarks/verify_submission.py benchmarks/submissions/<your_entry>.json`
- Open a PR to [`benchmarks/submissions/`](benchmarks/submissions/) — see [`benchmarks/README.md`](benchmarks/README.md).

---

<b>Jointly developed by VIPLAB (Fudan University) &amp; StarSilicon</b> · Lead Author: Yanxi Lin (<code>linyx0714@gmail.com</code>)

## License & Citation

- **Hardware RTL, Compiler, User-Space Runtime, Docs & Benchmarks**: [Apache-2.0](LICENSE)
- **Linux Kernel Memory Driver (`runtime/driver/`)**: [GPL-2.0-only](LICENSES/GPL-2.0-only.txt)
- **Prebuilt Model Weights (GitHub Releases / Hugging Face Hub)**: Subject to original upstream licenses — see [`docs/third_party_licenses.md`](docs/third_party_licenses.md).

```bibtex
@software{opennpu2026,
  title       = {OpenNPU v1.0: Open-Source General-Purpose FPGA NPU, Zero-Specialization Compiler, and C11 Resident Runtime},
  author      = {Lin, Yanxi and {VIPLAB, Fudan University} and {StarSilicon}},
  institution = {VIPLAB, Fudan University and StarSilicon},
  version     = {1.0.0},
  year        = {2026}
}
```
