# OpenNPU v1.1 Model Zoo & 13-Domain Compilable Taxonomy

All **38 silicon-verified workloads (26 real-weight whole networks + 12 zero-modification unseen/op chains) across 13 domains** below were compiled by the **same zero-specialization OpenNPU compiler** and executed on physical Xilinx ZCU102 silicon (`139.986 / 279.972 MHz` baseline `rtl/` and hot-swapped `159.984 / 319.968 MHz` high-frequency `rtl_160m/` with **zero model recompilation**). Sanitized silicon receipts live in [`benchmarks/receipts/`](../benchmarks/receipts/).

---

## 1. 13 Silicon-Verified Domains + Arbitrary User Custom Graphs

Status tags distinguish exact evidence levels honestly:
- **`Silicon-Verified`**: Executed end-to-end on physical ZCU102 FPGA with 18-rail INA226 power telemetry and SHA-256 receipts (`benchmarks/receipts/`).
- **`RTL-Simulated`**: Verified cycle-accurately on Verilator RTL (`opennpu_sim`) vs PyTorch FP32 reference.
- **`Compiler Op-Complete`**: All required operators lower through the standard PyTorch/ONNX graph IR without model-specific code; ready for user compilation via `opennpu compile`.

| # | Domain | Verified Workloads & Representative Architectures | Evidence Status | Notes |
|---:|---|---|---|---|
| 1 | **Image Classification (CNNs)** | `ResNet-18`, `ResNet-50`, `MobileNetV2`, `ConvNeXt V2 Tiny`, `DenseNet-121`, `MobileNetV3-Large`, `MobileNetV3-Small`, `SqueezeNet-1.1` | `Silicon-Verified` (`8/8` Top-1 exact across L1+L3) | `ResNet-50` also verified at `160 MHz` (`1.131×` PL) |
| 2 | **Object Detection** | `YOLOv8n` (`COCO-80, 320×320`, 11 stages, `176 MiB` resident, `0` evictions; external AGPL-3.0 eval weights) | `Silicon-Verified` (`26.43 ms` PL / `486.7 ms` warm E2E) | `37.84 FPS` PL-only / `2.06 FPS` E2E, `4.555 W`, `bus` `5/5` matched (`IoU >= 0.995`, Mean `0.9983`), closed-loop Visage→YOLO `person 0.94` |
| 3 | **Super-Resolution (Photo / Anime / ViT)** | `Real-ESRGAN x2plus` (`32→64` & `64→128`), `Real-ESRGAN x4plus` (`48→192`), `Real-ESRGAN x4plus_anime_6b` (`32→128`), `Real-ESRGAN animevideov3` (`32→128` & `64→256`), `Swin2SR-Lightweight x2` (313 stages) | `Silicon-Verified` (`55.8–63.2 dB` PSNR) | End-to-end 1K (`256→1024`) verified at `160 MHz` (`136.42 s` PL / `741.3 s` total orchestrator wall) |
| 4 | **Diffusion & Generative Vision** | `Visage-Image` (all-77: Qwen3-8L + DiT-18 + VAE-47, 50-step CFG=3.0), `UViT-Small` (`64.32 dB` PSNR) | `Silicon-Verified` | `1.925×` wall speedup & `-36.3%` energy with B13 + C11 resident |
| 5 | **Large Language Models (W4-g32)** | `Qwen3-0.6B`, `Qwen3-1.7B`*, `SmolLM2-135M`, `opennpu-llama` (`q4_0_gemv_t1/t4`, `q4_0_decode_block_t1`) | `Silicon-Verified` | `Qwen3-0.6B` & `opennpu-llama` 9/9 verified at both `140` & `160 MHz` |
| 6 | **Vision-Language & Multimodal** | `CLIP ViT-B/32` (`cos 0.999986`), `TinyCLIP ViT-8M`, `SmolVLM2-256M` | `Silicon-Verified` | `CLIP ViT-B/32` verified at `160 MHz` (`1.140×`); TinyCLIP/SmolVLM2 gates disclosed below |
| 7 | **State-Space Models (SSM)** | `Mamba-2 370M` (145 stages, W4-g32) | `Silicon-Verified` | Verified at both `140` & `160 MHz` (`1.134×` PL, Top-1 `15=15`) |
| 8 | **Linear Attention** | `Gated-DeltaNet 340M` (73 stages, W4-g32) | `Silicon-Verified` | Top-1 `9702=9702` on ZCU102 silicon |
| 9 | **Speech & Audio** | `Whisper-Tiny` (11 stages, BF16) | `Silicon-Verified` | Verified at both `140` & `160 MHz` (`1.134×` PL, Top-1 `542=542`) |
| 10 | **Bidirectional NLP Encoders** | `ModernBERT-base` (`cos 0.999898`, 42 zero-copy `stage_copies`) | `Silicon-Verified` | RoPE + GeGLU + RMSNorm lowered generically |
| 11 | **Image Restoration & Denoising** | `DnCNN Color Blind` (`51.06 dB` PSNR, `28.42 ms` PL) | `Silicon-Verified` | 20-layer residual denoising CNN |
| 12 | **Unseen Emerging Micro-Architectures** | 8 zero-modification unseen blocks (`u01`–`u08`, incl. Low-Rank MLA, SwiGLU-MoE router, ConvNeXt-SE, Depthwise-Separable ViT, Gated MLP) | `Silicon-Verified` (`8/8` PASS) | `cos = 0.999995–1.000000`, `PSNR = 62.75–81.20 dB`, `0` compiler edits |
| 13 | **New-Op Verification Chains** | 4 multi-op chains (`op01`–`op04`: `ConvTranspose`, `PixelShuffle`, `GroupNorm`, `InstanceNorm`, `HardSwish/Sigmoid`, `Mish`, `SiLU`, `GELU`, `Bilinear/Nearest Upsample`) | `Silicon-Verified` (`4/4` PASS) | Bit-exact vs Verilator RTL |
| — | **User Custom Static PyTorch / ONNX Graphs** | Arbitrary static `nn.Module` or ONNX (Opset 14–18) graphs composed of supported Conv/Linear/MatMul/Attention/Norm/Activation/Pool/Resize/Elementwise ops | `Compiler Op-Complete` + `RTL-Simulated` | Compile via `opennpu compile --torch` or `--onnx` |

*\*Workload Accounting Note: The 38 silicon workloads comprise the 37 workloads of the `2026-12-18` `140 MHz` campaign (11 L1 whole-nets + 5 L2 SR + 9 L3 classics + 12 L4 unseen/op chains) plus `YOLOv8n` (`2026-12-19` `160 MHz`). `Qwen3-1.7B` was additionally silicon-verified on the same frozen `140 MHz` bitstream in the `v1.0.0` `2026-12-16` campaign (`benchmarks/receipts/wholenet_qwen3_1p7b_w4.json`).*

### Static-Graph Boundaries & Reproducibility Scope (`v1.1.0`)
- OpenNPU targets **static-shape inference graphs** compiled ahead of time into Program v2 command buffers. Dynamic data-dependent control flow (`if/while` on runtime values), dynamic output shapes (e.g. variable-box NMS or dynamic sparse scatter), 3D/ND convolutions (`Conv3d`), and training/autograd backward passes remain outside v1.1 static compiler scope and execute on the ARM64 host PS when needed.
- Recurrent scalar-exponential state updates (`Mamba-2` SSD scan, `Gated-DeltaNet` delta-rule state update) and multi-step diffusion loops execute dense projections/attention/conv stages on the NPU while keeping lightweight scalar state updates on the host bridge.
- **Reproducibility Disclosure**: `v1.1.0` includes all 12 built-in `--recipe` compilers, the board-side tiled SR runner (`examples/photoreal_1k_sr/`), and all sanitized silicon receipts; automated `tile_contract.json` construction for Real-ESRGAN and an external-weight YOLOv8n export/NMS recipe (preserving strict Ultralytics AGPL-3.0 isolation) are planned for a follow-up guide/release.

---

## 2. Built-In 12 Model Zoo Recipes (`opennpu compile --recipe`)

| Model | Family | Precision | Stages | 140M v1.0 Cycles | 140M B13 Cycles | 140M B13 PL Time | 160M PL Time | Board Power (140M) | Prebuilt Distribution | Inspect Plan (`--dry-run`) |
| :--- | :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- | :--- |
| **ResNet-18** | CNN | BF16 | 10 | 6,629,435 | 6,256,920 | 44.70 ms | — | 4.41 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet18 --dry-run` |
| **ResNet-50** | CNN | BF16 | 18 | 15,683,910 | 14,594,794 | 104.26 ms | **92.16 ms** | 4.47 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet50 --dry-run` |
| **Whisper-Tiny** | Audio | BF16 | 11 | 3,786,870 | 3,587,740 | 25.63 ms | **22.60 ms** | 4.37 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe whisper_tiny --dry-run` |
| **TinyCLIP ViT-8M** | Vision-Lang | BF16 | 16 / 24 disp | 6,030,705 | 5,733,930 | 40.96 ms | — | 4.34 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe tinyclip --dry-run` |
| **Qwen3-0.6B** | LLM | W4-g32 | 29 | 22,368,584 | 22,781,055 | 162.74 ms | **144.66 ms** | 4.38 W | GitHub + HF (`qwen3`) | `opennpu compile --recipe qwen3_0p6b_w4 --dry-run` |
| **Qwen3-1.7B*** | LLM | W4-g32 | 29 | 64,615,358 | — | 461.58 ms (v1.0) | — | 4.73 W | HF Hub (`llm-open`) | `opennpu compile --recipe qwen3_1p7b_w4 --dry-run` |
| **SmolVLM2-256M** | Multimodal VLM | BF16/W4 | 46 | 63,708,168 | 62,188,093 | 444.25 ms | — | 4.97 W | HF Hub (`llm-open`) | `opennpu compile --recipe smolvlm2_256m --dry-run` |
| **Mamba-2 370M** | State-Space | W4-g32 | 145 | 16,719,906 | 16,918,107 | 120.86 ms | **106.55 ms** | 4.34 W | HF Hub (`llm-open`) | `opennpu compile --recipe mamba2_370m --dry-run` |
| **Gated-DeltaNet 340M** | Linear Attn | W4-g32 | 73 | 16,779,424 | 16,920,062 | 120.87 ms | — | 4.36 W | HF Hub (`llm-open`) | `opennpu compile --recipe gated_deltanet_340m --dry-run` |
| **Visage-Image** | Diffusion | BF16 | 77 / 107 disp | 372,019,202 | 357,657,064 | **2.55 s** | — | 5.36 W | HF Hub (`visage`) | `opennpu compile --recipe visage_image --dry-run` |
| **MobileNetV2** | CNN | BF16 | 19 | 8,589,566 | 7,797,645 | 55.70 ms | — | 4.39 W | Compile via `--recipe` only† | `opennpu compile --recipe mobilenetv2 --dry-run` |
| **ConvNeXt V2 Tiny** | CNN | BF16 | 23 | 54,112,467 | 53,139,569 | 379.61 ms | — | 4.68 W | Compile via `--recipe` only† | `opennpu compile --recipe convnextv2_tiny --dry-run` |

> **Accuracy Disclosures**:
> - **SmolVLM2-256M**: Vision and text branches pass individually (`cos 0.9994` / `0.9338`) and Top-1 token matches (`1055=1055`), while combined 46-stage 16-token hidden cosine is `0.8680` (B13) / `0.891` (v1.0) vs the `0.90` gate — bit-exact to Verilator RTL.
> - **TinyCLIP ViT-8M (B13)**: Text cos `0.999993`, image cos `0.9840`, bit-exact to Verilator RTL; an unrelated portrait prompt exhibits a narrow prompt-ranking flip.
> - **Visage all-77 vs 50-Step Full Generation**: `all-77` covers text + 1 conditional DiT step + VAE decode (`2.55 s` PL, `112.3 s` wall with B13 + C11 resident, `58.93 dB` PSNR). Full **50-step CFG=3.0** generation (`2,087` dispatches) was separately measured on `160 MHz` silicon at `95.28 s` PL (`350.6 s` stage wall, `0` evictions, `6.05 W`) and chained directly into 2× (`512×512`) and 4× (`1024×1024`) SR (`136.42 s` combined pure PL / `741.3 s` total orchestrator E2E wall; `benchmarks/receipts/silicon_160m_photoreal_1k_showcase_20261219.json`).

---

## 3. Additional 27 Silicon-Verified Workloads (Object Detection, L2 Super-Resolution, L3 Classics, L4 Unseen/Ops)

Full per-workload cycle, latency, PSNR/cosine, RTL-parity, and 18-rail INA226 power records are stored in [`benchmarks/receipts/silicon_140m_37model_campaign_20261218.json`](../benchmarks/receipts/silicon_140m_37model_campaign_20261218.json) and [`benchmarks/receipts/silicon_160m_yolov8n_20261219.json`](../benchmarks/receipts/silicon_160m_yolov8n_20261219.json).

### COCO-80 Object Detection (`160 MHz` Silicon — `26.43 ms` PL / `486.7 ms` Warm Board E2E, `4.555 W`)

| Model & Input | Stages / Resident | 160 MHz Cycles | Pure PL Time (PL-only FPS) | Warm Board E2E (E2E FPS) | Accuracy vs FP32 | Board Power |
| :--- | :--- | ---: | ---: | ---: | :--- | ---: |
| **YOLOv8n** (`bus.jpg`, `320×320`) | 11 stg / `176 MiB`, `0` evict | 4,227,817 | **26.43 ms (37.84 FPS)** | 486.7 ms (2.06 FPS) | `5/5` matched (`IoU >= 0.995`, Mean `0.9983`) | 4.55 W |
| **YOLOv8n** (`zidane.jpg`, `320×320`) | 11 stg / `176 MiB`, `0` evict | 4,229,826 | **26.44 ms (37.82 FPS)** | 484.9 ms (2.06 FPS) | `2/2` matched (`Mean IoU = 0.9976`) | 4.55 W |
| **YOLOv8n** (`visage_portrait.png`) | 11 stg / `176 MiB`, `0` evict | 4,228,941 | **26.43 ms (37.83 FPS)** | 483.6 ms (2.07 FPS) | `1/1` matched (`IoU = 0.9992`) | 4.57 W |
| **Closed-Loop Visage-50 → YOLOv8n** | Same `160 MHz` bitstream | 4,230,404 | **26.44 ms (37.82 FPS)** | 496.9 ms (2.01 FPS) | `person 0.94` detected on FPGA-generated portrait | 4.55 W |

### Tier L2 — 5 Real-Weight Super-Resolution Models (`5/5 PASS`, `5/5` RTL Bit-Exact)

| Model | Tile Contract | 140 MHz Cycles | 140 MHz PL ms | 160 MHz PL ms | FP32 Cos | PSNR (dB) | Power (140M) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Real-ESRGAN `animevideov3`** (`4×`) | `32×32 → 128×128` | 2,453,762 | 17.53 ms | **15.69 ms** | 0.999999 | **62.36 dB** | 4.36 W |
| **Real-ESRGAN `animevideov3`** (`4×`) | `64×64 → 256×256` | 9,293,829 | 66.39 ms | — | 0.999999 | **63.21 dB** | 4.80 W |
| **Real-ESRGAN `x2plus`** (`2×`, 71 stg) | `32×32 → 64×64` | 12,769,792 | 91.22 ms | **80.98 ms** | 0.999997 | **59.24 dB** | 4.35 W |
| **Real-ESRGAN `x4plus_anime_6b`** (`4×`) | `32×32 → 128×128` | 16,393,247 | 117.11 ms | — | 0.999996 | **55.77 dB** | 4.56 W |
| **Swin2SR-Lightweight `x2`** (313 stg) | `32×32 → 64×64` | 13,718,742 | 98.00 ms | — | 0.999999 | **62.30 dB** | 4.31 W |

*(Plus large-tile `Real-ESRGAN x2plus 64→128` [25 tiles, `7.62 s` PL / `78.51 s` wall] and `Real-ESRGAN x4plus 48→192` [49 tiles, `33.52 s` PL / `207.47 s` wall] verified end-to-end on `160 MHz` silicon in the 1K showcase.)*

### Tier L3 — 9 Brand-New Real-Weight Classics (`9/9 PASS`, `9/9` RTL Bit-Exact)

| Model | Family | 140 MHz PL ms | 160 MHz PL ms | Accuracy vs PyTorch FP32 | Power (140M) |
| :--- | :--- | ---: | ---: | :--- | ---: |
| **CLIP ViT-B/32** | Vision-Lang | 89.11 ms | **78.16 ms** | cos `0.999986` | 4.45 W |
| **DenseNet-121** | CNN | 99.89 ms | — | Exact Top-1, cos `0.999954` (`431` zero-copy) | 4.37 W |
| **DnCNN Color Blind** | Denoising | 28.42 ms | — | PSNR `51.06 dB` | 4.52 W |
| **MobileNetV3-Large** | CNN | 55.70 ms | — | Exact Top-1, cos `0.999422` | 4.46 W |
| **MobileNetV3-Small** | CNN | 24.44 ms | — | Exact Top-1, cos `0.998177` | 4.37 W |
| **ModernBERT-base** | NLP Encoder | 38.03 ms | — | cos `0.999898` (`42` zero-copy) | 4.39 W |
| **SmolLM2-135M (W4)** | LLM | 42.26 ms | — | cos `0.932857` | 4.34 W |
| **SqueezeNet-1.1** | CNN | 21.39 ms | — | Exact Top-1, cos `0.999995` | 4.48 W |
| **UViT-Small** | Diffusion ViT | 260.22 ms | — | cos `0.999998`, PSNR `64.32 dB` | 5.07 W |

### Tier L4 — 8/8 Zero-Modification Unseen Architectures + 4 New-Op Chains (`12/12 PASS`, `12/12` RTL Bit-Exact)

All 12 workloads passed on physical ZCU102 silicon at `0.02–0.29 ms` PL, `FP32 cos = 0.999995–1.000000`, `PSNR = 62.75–81.20 dB`, `4.26–4.32 W` (`u03_lowrank_mla_block` also verified at `160 MHz` with `1.1263×` PL speedup and bit-exact output).

---

## 4. Full Checkpoint Compilation & Weight Policy

> **Full Checkpoint Compilation**: For Visage use the [local three-checkpoint layout](third_party_licenses.md). For other models replace `--dry-run` with `--weights-dir "$WEIGHTS" --out ./bundle` (or `--hf-repo <owner/repo> [--hf-endpoint https://hf-mirror.com] --out ./bundle`), or `--tiny --out ./bundle` for a deterministic weightless fragment.

> † **Weight Redistribution Policy**: MobileNetV2 (`other` upstream license metadata) and ConvNeXt V2 Tiny (non-commercial upstream ImageNet terms) are intentionally excluded from redistributed prebuilt weight packs and can be compiled locally from upstream checkpoints via `opennpu compile --recipe`. External evaluation weights (including Ultralytics AGPL-3.0 YOLOv8n) are never redistributed. See [`third_party_licenses.md`](third_party_licenses.md).

## 5. Kernel-Level Silicon Decode Suite (7-Bin W4-g32 Fold)

Measured on ZCU102 at `139.986 MHz` (`benchmarks/receipts/silicon_7bin_decode.json`):
- **Qwen3-0.6B (28 layers)**: `193,834 → 148,523` cycles/layer (`1.3051×` fold speedup), projecting **`33.66 tok/s`** (`T=1`) and **`101.52 nodes/s`** (`T=4`), `8.339 GB/s` effective weight bandwidth, `4.25 W` pooled decode power.
- **SmolVLM2 Text (30 layers)**: `50,988 → 40,535` cycles/layer (`1.2579×` fold speedup), projecting **`115.12 tok/s`** (`T=1`) and **`358.96 nodes/s`** (`T=4`), `6.87 GB/s` effective bandwidth, `4.25 W` pooled decode power.

## 6. Reading the pre-silicon roofline

The [plot](assets/roofline_efficiency.svg) assumes six ports, R16+B12 delays, 166.65 MHz, 170.65 GOPS peak and 15.6 GB/s sustained bandwidth (81.25% of the 19.2 GB/s pin ceiling). With intensity I in operations per compulsory byte the modeled limit is min(170.65, 15.6 × I) GOPS. The table reconstructs approximate coordinates from the SVG log axes and transcribes the published attainment bars. A dash indicates no bar. Raw traffic traces and unrounded calibration inputs are unavailable in this checkout. The points describe a model, separate from the 139.986 / 159.984 MHz silicon measurements.

| Workload | Ops/byte ≈ | GOPS ≈ | Published attainment |
| --- | ---: | ---: | ---: |
| Visage VAE MLP | 15.54 | 146.6 | 84.8% |
| Visage DiT MLP | 16.16 | 142.3 | 84.4% |
| Whisper Dec FFN | 15.70 | 124.0 | 72.7% |
| Qwen3-0.6B T=4 | 16.01 | 107.4 | 62.9% |
| TinyCLIP MLP | 15.57 | 102.8 | 60.2% |
| SmolVLM2 T=4 | 16.01 | 93.4 | 54.7% |
| Qwen3-1.7B Whole | 56.50 | 97.9 | — |
| SmolVLM2 Whole | 192.56 | 107.5 | — |
| ResNet-18 Blk0 | 113.83 | 94.8 | 55.5% |
| Whisper Whole | 77.79 | 84.0 | — |
| ResNet-50 Blk0 | 71.91 | 61.2 | 35.9% |
| ResNet-18 Whole | 103.21 | 65.1 | — |
| Qwen3-1.7B W4-M1 | 3.54 | 40.1 | 72.5% |
| Qwen3-0.6B W4-M1 | 3.53 | 37.7 | 68.5% |
| Mamba-2 W4-M1 | 3.50 | 37.2 | 68.2% |
| DeltaNet W4-M1 | 3.54 | 36.3 | 65.8% |
