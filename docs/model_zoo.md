# OpenNPU v1.0 Model Zoo

All 12 models below were compiled by the **same zero-specialization OpenNPU compiler** and executed on the **same frozen 139.986 / 279.972 MHz ZCU102 bitstream**. Raw silicon receipts live in [`benchmarks/receipts/`](../benchmarks/receipts/).

| Model | Family | Precision | Stages | Silicon Cycles | Pure PL Time | Board Power | Prebuilt Distribution | Inspect Recipe Plan (`--dry-run`) |
| :--- | :--- | :---: | ---: | ---: | ---: | ---: | :--- | :--- |
| **ResNet-18** | CNN | BF16 | 10 | 6,629,435 | 47.36 ms | 4.39 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet18 --dry-run` |
| **ResNet-50** | CNN | BF16 | 18 | 15,683,910 | 112.04 ms | 4.41 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet50 --dry-run` |
| **Whisper-Tiny** | Audio | BF16 | 11 | 3,786,870 | 27.05 ms | 4.33 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe whisper_tiny --dry-run` |
| **TinyCLIP ViT-8M** | Vision-Lang | BF16 | 24 | 6,030,705 | 43.08 ms | 4.30 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe tinyclip --dry-run` |
| **Qwen3-0.6B** | LLM | W4-g32 | 29 | 22,368,584 | 159.79 ms | 4.37 W | GitHub + HF (`qwen3`) | `opennpu compile --recipe qwen3_0p6b_w4 --dry-run` |
| **Qwen3-1.7B** | LLM | W4-g32 | 29 | 64,615,358 | 461.58 ms | 4.73 W | HF Hub (`llm-open`) | `opennpu compile --recipe qwen3_1p7b_w4 --dry-run` |
| **SmolVLM2-256M** | Multimodal VLM | BF16/W4 | 15V / 31T | 57.79M / 5.91M | 412.9 / 42.2 ms | 5.05 / 4.26 W | HF Hub (`llm-open`) | `opennpu compile --recipe smolvlm2_256m --dry-run` |
| **Mamba-2 370M** | State-Space | W4-g32 | 145 | 16,719,906 | 119.44 ms | 4.25 W | HF Hub (`llm-open`) | `opennpu compile --recipe mamba2_370m --dry-run` |
| **Gated-DeltaNet 340M** | Linear Attention | W4-g32 | 73 | 16,779,424 | 119.87 ms | 4.27 W | HF Hub (`llm-open`) | `opennpu compile --recipe gated_deltanet_340m --dry-run` |
| **Visage-Image** | Diffusion | BF16 | 77 (`all-77`) | 372,019,202 | 2.66 s | 4.99 W | HF Hub (`visage`) | `opennpu compile --recipe visage_image --dry-run` |
| **MobileNetV2** | CNN | BF16 | 19 | 8,589,566 | 61.36 ms | 4.31 W | Compile via `--recipe` only* | `opennpu compile --recipe mobilenetv2 --dry-run` |
| **ConvNeXt V2 Tiny** | CNN | BF16 | 23 | 54,112,467 | 386.56 ms | 4.54 W | Compile via `--recipe` only* | `opennpu compile --recipe convnextv2_tiny --dry-run` |

> **Full Checkpoint Compilation**: Replace `--dry-run` with `--weights-dir "$WEIGHTS" --out ./bundle` (or `--hf-repo <owner/repo> [--hf-endpoint https://hf-mirror.com] --out ./bundle`), or `--tiny --out ./bundle` for a deterministic weightless fragment.

> \* **Weight Redistribution Policy**: MobileNetV2 (`other` upstream license metadata) and ConvNeXt V2 Tiny (non-commercial upstream ImageNet terms) are intentionally excluded from redistributed prebuilt weight packs and can be compiled locally from upstream checkpoints via `opennpu compile --recipe`. See [`third_party_licenses.md`](third_party_licenses.md).

## Kernel-Level Silicon Decode Suite (7-Bin W4-g32 Fold)

Measured on ZCU102 at `139.986 MHz` (`benchmarks/receipts/silicon_7bin_decode.json`):
- **Qwen3-0.6B (28 layers)**: `193,834 → 148,523` cycles/layer (`1.3051×` fold speedup), projecting **`33.66 tok/s`** (`T=1`) and **`101.52 nodes/s`** (`T=4`), `8.339 GB/s` effective weight bandwidth, `4.25 W` board power.
- **SmolVLM2 Text (30 layers)**: `50,988 → 40,535` cycles/layer (`1.2579×` fold speedup), projecting **`115.12 tok/s`** (`T=1`) and **`358.96 nodes/s`** (`T=4`), `6.875 GB/s` effective bandwidth, `4.25 W` board power.
