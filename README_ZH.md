<p align="center">
  <img src="docs/assets/opennpu_banner.svg" alt="OpenNPU v1.0 — 复旦大学 VIPLAB × StarSilicon" width="100%"/>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache--2.0%20%2F%20GPL--2.0--only-2563eb.svg" alt="License"/></a>
  <img src="https://img.shields.io/badge/ZCU102_%E7%9C%9F%E7%A1%85%E7%89%87-139.99%20%2F%20279.97%20MHz-059669.svg" alt="ZCU102 Silicon"/>
  <img src="https://img.shields.io/badge/%E5%8D%95%E4%BD%8D%E6%B5%81%E9%80%9A%E7%94%A8%E6%80%A7-12_%E6%A8%A1%E5%9E%8B_%C2%B7_8_%E5%A4%A7%E5%AE%B6%E6%97%8F-7c3aed.svg" alt="12 Models 8 Families"/>
  <img src="https://img.shields.io/badge/DSP_%E5%8D%A0%E7%94%A8-342_DSPs_(13.6%25)-d97706.svg" alt="342 DSPs"/>
  <a href="https://huggingface.co/datasets/yanxi-lin/OpenNPU-v1.0-prebuilt"><img src="https://img.shields.io/badge/HuggingFace-7--Pack_%E9%A2%84%E7%BC%96%E8%AF%91%E5%8C%85_(4.76_GiB)-f59e0b.svg" alt="HuggingFace Prebuilt"/></a>
</p>

<p align="center">
  <b>由复旦大学 VIPLAB 与 StarSilicon 联合开发</b> · 主要作者：林言熙（<code>linyx0714@gmail.com</code>）<br/>
  <a href="README.md">English README</a> ·
  <a href="https://yanxi-lin.github.io/OpenNPU/">交互官网与帕累托榜单</a> ·
  <a href="docs/architecture.md">微架构规范</a> ·
  <a href="docs/model_zoo.md">模型库</a> ·
  <a href="docs/zcu102.md">ZCU102 上板指南</a> ·
  <a href="https://huggingface.co/datasets/yanxi-lin/OpenNPU-v1.0-prebuilt">预编译模型全家桶 (HF)</a>
</p>

---

**OpenNPU v1.0** 在 Xilinx ZCU102 的**单一冻结比特流**上，以**零模型特化**的硬件与编译栈实测运行了覆盖 **8 大模型家族的 12 款真实权重整网**——包括 CNN、ViT、语音（Whisper）、多模态 VLM（TinyCLIP / SmolVLM2）、W4 量化大语言模型（Qwen3）、状态空间模型（Mamba-2 / Gated-DeltaNet）与扩散生图（Visage-Image）。

<p align="center">
  <img src="docs/assets/architecture.svg" alt="OpenNPU v1.0 系统与微架构图" width="100%"/>
</p>

---

## 核心特性

- **单冻结位流通吃多架构**：0 周期三态变形 256-DSP 阵列（`16×16` 卷积/Prefill · `4×64` 宽-N 解码与 `M=1 W4` 折叠 · `4×16×4K` 宽-K 归约，集成零 DSP `W4-g32` 解压），搭配可编程 8-Lane SIMD VPU 与 6 口 40-bit DMA（`4×HP + 2×HPC`，16 GiB Seg-MMU）。
- **零特化 PyTorch / ONNX 统一编译器**：一条 `opennpu compile` 命令编译任意支持的 PyTorch `nn.Module` 或 ONNX（Opset 14–18）模型，内置自动多阶段图切分、三引擎交叠调度（`DMA ‖ PE ‖ VPU`）与非循环二进制符号内存验证器（`opennpu verify`）。
- **极速 C11 单进程常驻运行时**：全栈共享唯一 `libopennpu_hal` 状态机、Linux 40-bit 三池 CMA 驱动（`opennpu_mem.ko`）与单进程常驻执行器（`opennpu-chain`），权重一次加载常驻，消除多阶段与扩散模型反复冷重载开销。
- **开箱即用 & 极易魔改**：既可直接拉取经真硅片验证的预编译模型包在 ZCU102 上几分钟跑出真实分类/文本/人像结果，也可轻松修改算子降级、调度策略乃至 SystemVerilog RTL，并提交成绩至公开的 [ZCU102 帕累托榜单](benchmarks/README.md)。

---

## 5 分钟快速开始

[无板卡仿真指南：编译自己的模型并与 PyTorch FP32 对比](docs/simulation.md)

### 1. 安装、验证与无板卡仿真（无需 FPGA）

> **运行环境说明**：Linux（Ubuntu 22.04/24.04）原生支持全栈流程。**Windows 用户**可在原生 PowerShell 直接运行 `opennpu compile` 与 `opennpu verify`；如需运行 C11 运行时（`make build`）、`--backend mock` 与 Verilator RTL 周期精确仿真，推荐使用 **WSL2（Ubuntu）** 或 Linux Docker 容器，体验与 Linux 完全一致。

```bash
git clone https://github.com/yanxi-lin/OpenNPU.git && cd OpenNPU
pip install -e ".[host]"
make build

# 1) 非循环二进制验证 + 软件 Mock 常驻演练（零下载、零硬件）
opennpu verify examples/offline_demo --strict
opennpu run examples/offline_demo --backend mock --out-dir build/demo_resident

# 2) 无板卡 Verilator SystemVerilog RTL 周期精确硬件仿真（并自动与 PyTorch CPU/GPU 对拍）
make -C rtl/sim lint smoke
opennpu verify examples/offline_demo --strict --rtl rtl/sim/build/opennpu_sim
python3 -B examples/quickstart/compare_pytorch_vs_rtl.py --sim rtl/sim/build/opennpu_sim
```

### 2. 编译你自己的 PyTorch / ONNX 模型

```bash
# 编译任意支持的 ONNX 模型（自动多阶段切分）
opennpu compile --onnx my_model.onnx --quant bf16 --partition auto --out ./my_bundle

# 或直接编译自定义 PyTorch nn.Module
opennpu compile --torch examples/quickstart/model.py:build_model --input-shape 1,64 --out ./my_bundle

# 或查看模型库 12 款实权整网编译计划（完整构建加 --weights-dir DIR --out ./r18）
opennpu compile --recipe resnet18 --dry-run
```

### 3. 一键部署并实跑 ZCU102 真板（零重启）

```bash
# 在 ZCU102 开发板（Ubuntu / Linux 5.15+ ARM64）上执行：
pip install -e ".[board]"
make build && make driver

# 拉取经真板签核的 140/280 MHz 比特流与精选预编译包（使用 GitHub Releases 的 SHA256SUMS）
opennpu fetch --source github --repo yanxi-lin/OpenNPU --pack hardware --sums SHA256SUMS --packs-dir ./prebuilt_packs
opennpu fetch --source github --repo yanxi-lin/OpenNPU --pack starter --sums SHA256SUMS --packs-dir ./prebuilt_packs
sudo ./fpga/zcu102/scripts/board_up.sh --execute --owner "$USER"
opennpu doctor --backend zcu102

# 常驻模式实跑编译包并采集 18 路 INA226 整板功耗
opennpu run ./my_bundle --backend zcu102 --mode resident --power --out-dir ./results_zcu102

# 零重启无损退场
sudo ./fpga/zcu102/scripts/board_down.sh --execute
```

---

## ZCU102 真硅片实测总览（139.986 / 279.972 MHz）

以下全部数据均直接对应 [`benchmarks/receipts/`](benchmarks/receipts/) 中的 ZCU102 原始硅片回执（`XCZU9EG`：`207,885 LUT [75.9%]`、`636.5 BRAM36 [69.8%]`、`342 DSP48E2 [13.6%]`，6 口 40-bit `4×HP + 2×HPC`）：

| 模型 / 负载家族 | 精度 | 实测硅片周期 | 纯 PL 耗时 | 18 路整板功耗 | 验证结果 / 直观输出 |
| :--- | :---: | ---: | ---: | ---: | :--- |
| **ResNet-18**（CNN，10 阶段） | BF16 | 6,629,435 | 47.36 ms | 4.39 W | ImageNet Top-1 类别精确一致 |
| **ResNet-50**（CNN，18 阶段） | BF16 | 15,683,910 | 112.04 ms | 4.41 W | ImageNet Top-1 类别精确一致 |
| **Whisper-Tiny**（语音，11 阶段） | BF16 | 3,786,870 | 27.05 ms | 4.33 W | 整网数值达标 |
| **TinyCLIP ViT-8M**（图文，24 阶段） | BF16 | 6,030,705 | 43.08 ms | 4.30 W | 文本 cos 0.99999 / 图像 0.986 |
| **Mamba-2 370M**（SSM，145 阶段） | W4-g32 | 16,719,906 | 119.44 ms | 4.25 W | 整网数值达标 |
| **Gated-DeltaNet 340M**（线性注意力，73 阶段） | W4-g32 | 16,779,424 | 119.87 ms | 4.27 W | 整网数值达标 |
| **Qwen3-0.6B**（大语言模型，29 阶段） | W4-g32 | 22,368,584 | 159.79 ms | 4.37 W | 整网数值达标 |
| **Qwen3-1.7B**（大语言模型，29 阶段） | W4-g32 | 64,615,358 | 461.58 ms | 4.73 W | 整网数值达标 |
| **SmolVLM2-256M**（多模态，视觉 / 文本分支） | BF16/W4 | 57.79M / 5.91M | 412.9 / 42.2 ms | 5.05 / 4.26 W | 双分支达标；46 阶段联合文本 cos 0.891（阈值 0.90） |
| **Visage-Image**（扩散生图，`all-77-chain`） | BF16 | 372,019,202 | 2.66 s | 4.99 W | 张量 **59.48 dB PSNR**（真实 `256×256` 人像） |
| **Qwen3-0.6B 解码核**（7-Bin W4 Fold） | W4-g32 | 148,523 / 层 | **33.66 tok/s**（T=1 逐层投影）· **101.52 nodes/s**（T=4） | 4.25 W | Fold 加速 `1.305×` · 有效 `8.34 GB/s` |
| **SmolVLM2 文本解码核**（7-Bin W4 Fold） | W4-g32 | 40,535 / 层 | **115.12 tok/s**（T=1 逐层投影）· **358.96 nodes/s**（T=4） | 4.25 W | Fold 加速 `1.258×` · 有效 `6.88 GB/s` |

> **口径说明**：解码 `tok/s` 为实测 7-Bin 硬件核按层数外推投影（不含主机采样与未建图注意力开销）；各模型预编译包分布与上游权重许可详见 [`docs/model_zoo.md`](docs/model_zoo.md) 与 [`docs/third_party_licenses.md`](docs/third_party_licenses.md)。

<p align="center">
  <img src="docs/assets/fig1_llm_decode_efficiency.png" alt="OpenNPU v1.0 ZCU102 W4-g32 大模型解码吞吐与折叠加速实测" width="96%"/>
</p>

<p align="center">
  <img src="docs/assets/fig4_silicon_footprint_accuracy.png" alt="OpenNPU v1.0 13.6% 超低 DSP 占用与 1.017x 真板周期精度" width="96%"/>
</p>

<p align="center">
  <img src="docs/assets/visage_silicon_gallery.png" alt="ZCU102 真硅片 Visage-Image 生成人像与 PyTorch FP32 对比" width="84%"/>
</p>

---

## 仓库目录总览

```text
OpenNPU/
├── rtl/                 # 唯一权威洁净 SystemVerilog 硬件源码（top/pe/vpu/dma/memory/control/arith/sim）
├── fpga/zcu102/         # ZCU102 Vivado 构建流、6口 40-bit DTSI、XDC 与零重启上下板脚本
├── runtime/             # C11/C++17 HAL、40-bit Linux CMA 驱动（GPL-2.0-only）、常驻运行器与 ggml 后端
├── python/opennpu/      # 统一 Python 包（`opennpu` CLI）：双前端、IR、三引擎调度、非循环验证与 12 模型配方
├── examples/            # 5 分钟上手、内置离线 Demo 与自定义算子教程
├── benchmarks/          # 开放 ZCU102 帕累托刷榜体系、防作弊校验器与唯一权威原始硅片回执
├── docs/                # 现代交互式静态官网（GitHub Pages）、出版级矢量/高清图表与精炼技术文档
├── tests/               # 全栈单测、集成测试、Verilator、ARM64 QEMU 与发版检查
└── release/             # 发版打包与离线 Ed25519 签名脚本（校验清单随 Release 发布，不污染源码根）
```

---

## 开放 ZCU102 帕累托刷榜社区

欢迎全球高校与团队将你在 ZCU102（或其他 FPGA）上的开源或可复现 NPU 成果提交至 **OpenNPU Pareto Leaderboard**：
- 在 [`docs/index.html`](docs/index.html) 查看交互式帕累托前沿，并用内置提交表单一键生成合规 JSON；
- 本地运行 `python3 benchmarks/verify_submission.py benchmarks/submissions/<your_id>.json`；
- 提交 PR 至 [`benchmarks/submissions/`](benchmarks/submissions/)（规则详见 [`benchmarks/README.md`](benchmarks/README.md)）。

---

## 开源许可与引用

- **硬件 RTL、编译器、用户态运行时、文档与榜单**：[Apache-2.0](LICENSE)
- **Linux 内核内存驱动（`runtime/driver/`）**：[GPL-2.0-only](LICENSES/GPL-2.0-only.txt)
- **预编译模型权重（GitHub Releases / Hugging Face Hub）**：遵循原上游许可，见 [`docs/third_party_licenses.md`](docs/third_party_licenses.md)。
