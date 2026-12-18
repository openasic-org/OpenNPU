# Third-Party Code & Model Weight Licenses

## Repository Code Licenses

- **RTL (`rtl/`), FPGA Build Flows (`fpga/`), Compiler (`python/opennpu/`), User-Space Runtime (`runtime/{hal,runner,llama_backend}/`), Benchmarks & Docs**: [Apache License 2.0](https://github.com/yanxi-lin/OpenNPU/blob/main/LICENSE).
- **Linux Kernel Memory Driver (`runtime/driver/opennpu_mem.c`, `opennpu_mem_uapi.h`)**: [GNU General Public License v2.0 only](https://github.com/yanxi-lin/OpenNPU/blob/main/LICENSES/GPL-2.0-only.txt).

## Prebuilt Model Weight Pack Policy

No third-party pretrained model weights are committed to this Git repository. Compiled binary packs distributed separately through GitHub Releases or Hugging Face Hub carry upstream terms. See the pinned sources below.

| Model | Upstream Source / Revision | Upstream License | Prebuilt Pack Status |
| :--- | :--- | :--- | :--- |
| ResNet-18 / ResNet-50 | `microsoft/resnet-18`, `microsoft/resnet-50` | Apache-2.0 | Included (`vision-audio`) |
| Whisper-Tiny | [openai/whisper-tiny](https://huggingface.co/openai/whisper-tiny/tree/169d4a4341b33bc18d8881c4b69c2e104e1cc0af) | Apache-2.0 conversion, [original MIT notice](https://github.com/openai/whisper#license) | Included (`vision-audio`) |
| TinyCLIP ViT-8M | `wkcn/TinyCLIP-ViT-8M-16-Text-3M-YFCC15M` | MIT | Included (`vision-audio`) |
| Qwen3-0.6B / Qwen3-1.7B | `Qwen/Qwen3-0.6B`, `Qwen/Qwen3-1.7B` | Apache-2.0 | Included (`qwen3`, `llm-open`) |
| SmolVLM2-256M | `HuggingFaceTB/SmolVLM2-256M-Video-Instruct` | Apache-2.0 | Included (`llm-open`) |
| Mamba-2 370M | `state-spaces/mamba2-370m` | Apache-2.0 | Included (`llm-open`) |
| Gated-DeltaNet 340M | [linear-moe-hub/Gated-Deltanet-340M](https://huggingface.co/linear-moe-hub/Gated-Deltanet-340M/tree/c83bdada453cde56932f37be71338df22ca29b7d) | Apache-2.0 | Included (`llm-open`) |
| Visage-Image | `Sherstnev/Visage-Image` (`019d43b0...`) | Apache-2.0 (code & weights) | Included (`visage`, HF Hub) |
| Swin Tiny | `microsoft/swin-tiny-patch4-window7-224` (`d00d478b`) | Apache-2.0 | Representative block (`4wave`) |
| SmolLM2 | `HuggingFaceTB/SmolLM2-135M-Instruct` (`12fd25f7`) | Apache-2.0 | Representative block (`4wave`) |
| GGML Demo Fixtures | Seeded deterministic synthetic tensors | Apache-2.0 | Included (`runtime/llama_backend/fixtures/`) |
| ConvNeXt V2 Tiny | Upstream ImageNet checkpoint | Non-commercial terms | **Excluded** (compile locally via `--recipe`) |
| MobileNetV2 | `google/mobilenet_v2_1.0_224` (`75e607b0...`) | `other` (unclear terms) | **Excluded** (compile locally via `--recipe`) |

Visage requires three local checkpoints under `--weights-dir`, each in its own `model_id` subdirectory, plus the wheel and reference data listed by `opennpu compile --recipe visage_image --dry-run`. The DiT and VAE pins identify [the upstream release](https://huggingface.co/Sherstnev/Visage-Image/tree/019d43b0732760d900b1f23f64b38d8663f25efc). The compiler checks each file digest separately.
