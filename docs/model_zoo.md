# OpenNPU v1.0 Model Zoo

All 12 models below were compiled by the **same zero-specialization OpenNPU compiler** and executed on the **same frozen 139.986 / 279.972 MHz ZCU102 bitstream**. Sanitized silicon receipts live in [`benchmarks/receipts/`](https://github.com/yanxi-lin/OpenNPU/tree/main/benchmarks/receipts/).

| Model | Family | Precision | Stages | Silicon Cycles | Pure PL Time | Board Power | Prebuilt Distribution | Inspect Recipe Plan (`--dry-run`) |
| :--- | :--- | :---: | ---: | ---: | ---: | ---: | :--- | :--- |
| **ResNet-18** | CNN | BF16 | 10 | 6,629,435 | 47.36 ms | 4.39 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet18 --dry-run` |
| **ResNet-50** | CNN | BF16 | 18 | 15,683,910 | 112.04 ms | 4.41 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe resnet50 --dry-run` |
| **Whisper-Tiny** | Audio | BF16 | 11 | 3,786,870 | 27.05 ms | 4.33 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe whisper_tiny --dry-run` |
| **TinyCLIP ViT-8M** | Vision-Language | BF16 | 16 unique images / 24 dispatches | 6,030,705 | 43.08 ms | 4.30 W | GitHub + HF (`vision-audio`) | `opennpu compile --recipe tinyclip --dry-run` |
| **Qwen3-0.6B** | LLM | W4-g32 | 29 | 22,368,584 | 159.79 ms | 4.37 W | GitHub + HF (`qwen3`) | `opennpu compile --recipe qwen3_0p6b_w4 --dry-run` |
| **Qwen3-1.7B** | LLM | W4-g32 | 29 | 64,615,358 | 461.58 ms | 4.73 W | HF Hub (`llm-open`) | `opennpu compile --recipe qwen3_1p7b_w4 --dry-run` |
| **SmolVLM2-256M** | Multimodal VLM | BF16/W4 | 15V / 31T | 57.79M / 5.91M | 412.9 / 42.2 ms | 5.05 / 4.26 W | HF Hub (`llm-open`) | `opennpu compile --recipe smolvlm2_256m --dry-run` |
| **Mamba-2 370M** | State-Space | W4-g32 | 145 | 16,719,906 | 119.44 ms | 4.25 W | HF Hub (`llm-open`) | `opennpu compile --recipe mamba2_370m --dry-run` |
| **Gated-DeltaNet 340M** | Linear Attention | W4-g32 | 73 | 16,779,424 | 119.87 ms | 4.27 W | HF Hub (`llm-open`) | `opennpu compile --recipe gated_deltanet_340m --dry-run` |
| **Visage-Image** | Diffusion | BF16 | 77 unique images / 107 dispatches | 372,019,202 | 2.66 s | 4.99 W | HF Hub (`visage`) | `opennpu compile --recipe visage_image --dry-run` |
| **MobileNetV2** | CNN | BF16 | 19 | 8,589,566 | 61.36 ms | 4.31 W | Compile via `--recipe` only* | `opennpu compile --recipe mobilenetv2 --dry-run` |
| **ConvNeXt V2 Tiny** | CNN | BF16 | 23 | 54,112,467 | 386.56 ms | 4.54 W | Compile via `--recipe` only* | `opennpu compile --recipe convnextv2_tiny --dry-run` |

The 12 executed models include **SmolVLM2**. Its vision and text branches pass separately (cosines 0.999345 and 0.933801). Combined execution across 46 stages fails the text gate at **0.891 vs 0.90**.

**Visage all-77** covers text, one conditional DiT step and VAE decoding of a pinned final latent. The 2.66 s and 59.48 dB tensor PSNR apply to that scope. The separate 20-step resident demonstration has no tracked timing receipt. TinyCLIP uses 16 unique images across 24 dispatches.

> **Full Checkpoint Compilation**. For Visage use the [local three-checkpoint layout](third_party_licenses.md). For other models replace `--dry-run` with `--weights-dir "$WEIGHTS" --out ./bundle` (or `--hf-repo <owner/repo> [--hf-endpoint https://hf-mirror.com] --out ./bundle`), or `--tiny --out ./bundle` for a deterministic weightless fragment.

> \* **Weight Redistribution Policy**: MobileNetV2 (`other` upstream license metadata) and ConvNeXt V2 Tiny (non-commercial upstream ImageNet terms) are intentionally excluded from redistributed prebuilt weight packs and can be compiled locally from upstream checkpoints via `opennpu compile --recipe`. See [`third_party_licenses.md`](third_party_licenses.md).

## Kernel-Level Silicon Decode Suite (7-Bin W4-g32 Fold)

Measured on ZCU102 at `139.986 MHz` (`benchmarks/receipts/silicon_7bin_decode.json`):
- **Qwen3-0.6B (28 layers)**: `193,834 → 148,523` cycles/layer (`1.3051×` fold speedup), projecting **`33.66 tok/s`** (`T=1`) and **`101.52 nodes/s`** (`T=4`), `8.339 GB/s` effective weight bandwidth, `4.25 W` pooled decode power.
- **SmolVLM2 Text (30 layers)**: `50,988 → 40,535` cycles/layer (`1.2579×` fold speedup), projecting **`115.12 tok/s`** (`T=1`) and **`358.96 nodes/s`** (`T=4`), `6.87 GB/s` effective bandwidth, `4.25 W` pooled decode power.

## Reading the pre-silicon roofline

The [plot](assets/roofline_efficiency.svg) assumes six ports, R16+B12 delays, 166.65 MHz, 170.65 GOPS peak and 15.6 GB/s sustained bandwidth (81.25% of the 19.2 GB/s pin ceiling). With intensity I in operations per compulsory byte the modeled limit is min(170.65, 15.6 × I) GOPS. The table reconstructs approximate coordinates from the SVG log axes and transcribes the published attainment bars. A dash indicates no bar. Raw traffic traces and unrounded calibration inputs are unavailable in this checkout. The points describe a model, separate from the 139.986 MHz silicon measurements.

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
