# Third-Party Code & Model Weight Licenses

## Repository Code Licenses

- **RTL (`rtl/`), FPGA Build Flows (`fpga/`), Compiler (`python/opennpu/`), User-Space Runtime (`runtime/{hal,runner,llama_backend}/`), Benchmarks & Docs**: [Apache License 2.0](../LICENSE).
- **Linux Kernel Memory Driver (`runtime/driver/opennpu_mem.c`, `opennpu_mem_uapi.h`)**: [GNU General Public License v2.0 only](../LICENSES/GPL-2.0-only.txt).

## Prebuilt Model Weight Pack Policy

No third-party pretrained model weights are committed to this Git repository. Compiled binary packs distributed separately through GitHub Releases or Hugging Face Hub contain only upstream models with verified permissive licenses:

| Model | Upstream Source / Revision | Upstream License | Prebuilt Pack Status |
| :--- | :--- | :--- | :--- |
| ResNet-18 / ResNet-50 | TorchVision / `microsoft/resnet-*` | Apache-2.0 / BSD-3-Clause | Included (`vision-audio`) |
| Whisper-Tiny | `openai/whisper-tiny` | MIT | Included (`vision-audio`) |
| TinyCLIP ViT-8M | `wkcn/TinyCLIP-ViT-8M-16-Text-3M-YFCC15M` | MIT | Included (`vision-audio`) |
| Qwen3-0.6B / Qwen3-1.7B | `Qwen/Qwen3-0.6B`, `Qwen/Qwen3-1.7B` | Apache-2.0 | Included (`qwen3`, `llm-open`) |
| SmolVLM2-256M | `HuggingFaceTB/SmolVLM2-256M-Video-Instruct` | Apache-2.0 | Included (`llm-open`) |
| Mamba-2 370M | `state-spaces/mamba2-370m` | Apache-2.0 | Included (`llm-open`) |
| Gated-DeltaNet 340M | `fla-hub/gla` / `Gated-DeltaNet-340M` | MIT / Apache-2.0 | Included (`llm-open`) |
| Visage-Image | `Sherstnev/Visage-Image` (`019d43b0...`) | Apache-2.0 (code & weights) | Included (`visage`, HF Hub) |
| GGML Demo Fixtures | Seeded deterministic synthetic tensors | Apache-2.0 | Included (`runtime/llama_backend/fixtures/`) |
| ConvNeXt V2 Tiny | Upstream ImageNet checkpoint | Non-commercial terms | **Excluded** (compile locally via `--recipe`) |
| MobileNetV2 | `google/mobilenet_v2_1.0_224` (`75e607b0...`) | `other` (unclear terms) | **Excluded** (compile locally via `--recipe`) |
