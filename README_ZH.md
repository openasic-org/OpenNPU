<p align="center">
  <img src="docs/assets/opennpu_banner_zh.svg" alt="OpenNPU v1.1 — 复旦大学 VIPLAB × StarSilicon" width="100%"/>
</p>

<p align="center">
  <a href="https://openasic-org.github.io/OpenNPU/?lang=zh"><img src="https://img.shields.io/badge/%E4%BA%A4%E4%BA%92%E5%AE%98%E7%BD%91_%26_%E5%B8%95%E7%B4%AF%E6%89%98%E6%A6%9C%E5%8D%95-openasic--org.github.io-B8563A.svg" alt="交互官网与帕累托榜单"/></a>
  <a href="http://openasic.org/category/11/opennpu"><img src="https://img.shields.io/badge/%E6%8A%80%E6%9C%AF%E6%94%AF%E6%8C%81%E8%AE%BA%E5%9D%9B-OpenASIC_%E7%A4%BE%E5%8C%BA-0ea5e9.svg" alt="OpenASIC 技术支持论坛"/></a>
  <a href="https://huggingface.co/datasets/yanxi-lin/OpenNPU-v1.0-prebuilt"><img src="https://img.shields.io/badge/HuggingFace-%E9%A2%84%E7%BC%96%E8%AF%91%E5%8C%85-f59e0b.svg" alt="HuggingFace 预编译包"/></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache--2.0%20%2F%20GPL--2.0--only-2563eb.svg" alt="License"/></a>
  <img src="https://img.shields.io/badge/Release-v1.1.0-1d4ed8.svg" alt="Release v1.1.0"/>
  <img src="https://img.shields.io/badge/ZCU102_%E7%9C%9F%E7%A1%85%E7%89%87-140_%2F_160_MHz_(280_%2F_320_MHz)-059669.svg" alt="ZCU102 真硅片 140 / 160 MHz"/>
  <img src="https://img.shields.io/badge/%E5%8D%95%E4%BD%8D%E6%B5%81%E9%80%9A%E7%94%A8%E6%80%A7-38_%E9%A1%B9%E8%B4%9F%E8%BD%BD_%C2%B7_13_%E5%A4%A7%E9%A2%86%E5%9F%9F-7c3aed.svg" alt="38 项负载 13 大领域"/>
  <img src="https://img.shields.io/badge/DSP_%E5%8D%A0%E7%94%A8-342_DSPs_(13.6%25)-d97706.svg" alt="342 DSPs"/>
</p>

<p align="center">
  <b>由复旦大学 VIPLAB 与 StarSilicon 联合开发</b> · 主要作者：林言熙（<code>linyx0714@gmail.com</code>）<br/>
  <a href="README.md">English README</a> ·
  <a href="https://openasic-org.github.io/OpenNPU/?lang=zh">交互官网</a> ·
  <a href="https://openasic-org.github.io/OpenNPU/?lang=zh#leaderboard">帕累托榜单</a> ·
  <a href="http://openasic.org/category/11/opennpu">技术支持论坛</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="docs/simulation.md">无板仿真</a> ·
  <a href="https://huggingface.co/datasets/yanxi-lin/OpenNPU-v1.0-prebuilt">预编译模型全家桶 (HF)</a>
</p>

**OpenNPU `v1.1.0`**（基于第一代 OpenNPU v1.0 Wire-ABI 硬件体系）是一套开源单比特流通用 FPGA NPU 全栈，已在物理 Xilinx ZCU102 硅片上完成 **38 项实板负载（26 款真实权重整网 + 12 个零改动未见架构/算子链）、覆盖 13 大领域**的完整验证，并支持通过 `opennpu compile` 与 Verilator 仿真编译验证任意用户自定义静态 PyTorch/ONNX 计算图，全程**零模型特化 RTL**。在完整保留冻结的 **140 / 280 MHz** 基线（`rtl/`）的同时，`v1.1.0` 并存发布 **160 / 320 MHz** 高频 RTL 变体（`rtl_160m/`，**`+14.29%`（`8/7`）主频提升**、Verilator 扣微流水净提速 **`+14.22%`**、实板 PL 实测加速 **`1.117×–1.140×`**、零模型重编译、0-ULP 逐位一致），并在同一张 160 MHz 比特流上跑通端到端 **1K 写实文生图 + 超分管线** 与 **COCO-80 `YOLOv8n` 目标检测（`26.43 ms` 纯 PL 计算 [`37.84 FPS` PL-only] / `486.7 ms` 板上 warm 端到端 [`2.06 FPS` E2E]）**。

[微架构规范](docs/architecture.md) · [统一编译器](docs/compiler.md) · [模型库（13 大领域）](docs/model_zoo.md) · [160 MHz 高频 RTL](rtl_160m/README.md) · [ZCU102 上板指南](docs/zcu102.md) · [1K 超分示例](examples/photoreal_1k_sr/README.md) · [第三方权重与许可](docs/third_party_licenses.md)

---

## 旗舰 `160 MHz` 真硅片展示（`v1.1.0`）

在单张热切换的 **159.984 / 319.968 MHz** ZCU102 比特流上（`rtl_160m/`，`USR_ACCESS=0xF4A7F6C6`，零驱逐、18 路 INA226 整板功耗 `4.56–6.05 W`），OpenNPU 在真板先后跑通两大旗舰闭环展示：
1. **端到端 1K 写实文生图 + 2×/4× 超分**：`Text → 50 步 CFG=3.0 Visage (256×256) → 2× Real-ESRGAN x2plus (512×512) 与 4× Real-ESRGAN x4plus (1024×1024)`（**7,390 次硬件派发**、**218.3 亿硬件周期**、**`136.42 s` 纯 PL 计算 / `741.3 s` 编排总端到端墙钟**、**6,931 次 C11 零拷贝 `stage_copies`**、`4.67–6.05 W`；回执见 [`silicon_160m_photoreal_1k_showcase_20261219.json`](benchmarks/receipts/silicon_160m_photoreal_1k_showcase_20261219.json)）。
2. **COCO-80 目标检测（`YOLOv8n`，`320×320`，11 阶段，`176 MiB` 峰值常驻，零驱逐）**：`bus.jpg` **`26.43 ms` 纯 PL（`37.84 FPS` PL-only）/ `486.7 ms` 板上 warm 端到端（`2.06 FPS` E2E）**（`5/5` 匹配，`IoU >= 0.995`，`Mean IoU = 0.9983`）、`zidane.jpg` **`26.44 ms` PL（`37.82 FPS` PL）/ `484.9 ms` E2E（`2.06 FPS`）**（`2/2`，`Mean IoU = 0.9976`）、`visage_portrait.png` `1/1`（`IoU = 0.9992`），并在同一张 `160 MHz` 比特流上对 50 步 Visage 生成人像完成**同板闭环检测**（`person 0.94`，`26.44 ms` PL / `496.9 ms` warm E2E）——18 路 INA226 整板实测 **`4.555 W`**（回执见 [`silicon_160m_yolov8n_20261219.json`](benchmarks/receipts/silicon_160m_yolov8n_20261219.json)）。

<p align="center">
  <img src="docs/assets/showcase_160m_1k_sr.png" alt="OpenNPU v1.1 ZCU102 160 MHz 真硅片端到端 1K 写实生成与超分效果展示" width="100%"/>
</p>

<p align="center">
  <img src="docs/assets/showcase_160m_yolov8n.png" alt="OpenNPU v1.1 ZCU102 160 MHz YOLOv8n 目标检测同板闭环与双口径实测对比" width="100%"/>
</p>

> **复现范围与许可边界说明（`v1.1.0`）**：本次 `v1.1.0` 提供完整脱敏真硅片回执、140M/160M 双频 RTL 与运行时全栈及板端分块超分运行器（[`examples/photoreal_1k_sr/`](examples/photoreal_1k_sr/README.md)）；1K 超分 `tile_contract.json` 自动构建器与外部权重 YOLOv8n 导出/NMS 指南（严守 Ultralytics AGPL-3.0 隔离边界，本 Apache-2.0 仓库零 AGPL 代码且不再分发第三方 COCO 原图）计划在后续指南/版本中独立提供。

---

## 一份比特流如何运行多种模型

PyTorch 和 ONNX 前端把任意静态计算图转换为统一 Graph IR。零特化编译器自动执行多阶段图切分、三引擎交叠调度（`DMA ‖ PE ‖ VPU`），并由非循环二进制符号内存校验器验证每一条 64 字节指令流。256-DSP 阵列在三种计算形态间零周期切换，8-Lane SIMD VPU 运行可编程微码完成归一化、RoPE、Softmax 与激活函数。

<p align="center">
  <a href="docs/assets/architecture_zh.svg"><img src="docs/assets/architecture_zh.svg" alt="控制、访存、双时钟域和矩阵与向量引擎" width="100%"/></a>
</p>

## 核心特性

- **双频并存硬件架构（`rtl/` 140 MHz + `rtl_160m/` 160 MHz）**：0 周期三态变形 256-DSP 阵列（`16×16` 卷积/Prefill · `4×64` 宽-N 解码与 `M=1 W4` 折叠 · `4×16×4K` 宽-K 归约，集成零 DSP `W4-g32` 解压），搭配 8-Lane SIMD VPU 与 6 口 40-bit DMA（`4×HP + 2×HPC`，16 GiB Seg-MMU）。冻结的 140 MHz `rtl/` 逐字节不动，`rtl_160m/` 以 `201,182 LUT (73.4%)`、`637.5 BRAM36`、`342 DSP` 实现 **159.984 / 319.968 MHz**（`+14.29%` 主频 / `+14.22%` Verilator 净提速，`0` CW / `0` DRC / `0` 豁免），**零模型重编译、0-ULP 逐位等价**。
- **零特化 PyTorch / ONNX 统一编译器**：一条 `opennpu compile` 命令编译标准 PyTorch `nn.Module` 或 ONNX（Opset 14–18）模型，已在 **8/8 零改动未见新架构**上真板通关，内置自动多阶段切分与非循环二进制符号验证器（`opennpu verify`）。
- **PL 优先的 C11 单进程常驻运行时**：全栈共享 `libopennpu_hal`、Linux 5.15+ 40-bit 三池 CMA 驱动（`opennpu_mem.ko`）与常驻执行器（`opennpu-chain serve-resident`），原生支持 `from_stage` DMA 零拷贝阶段接力、4 上下文 Seg-MMU 复用、部署记录 `board_mhz` 自动识别与有界 LRU——在同一 140 MHz 比特流上使 Visage all-77 端到端耗时加速 **`1.925×`（`216.2 s → 112.3 s`）**、派发能耗下降 **`36.3%`**。
- **即开即用且易于扩展**：无 FPGA 即可通过 Verilator 完成周期精确对拍，ZCU102 支持零重启热切换与 [1K 分块超分管线](examples/photoreal_1k_sr/README.md)，欢迎提交成绩至公开的 [ZCU102 帕累托榜单](benchmarks/README.md)。

---

## 快速开始

[无板卡仿真指南：编译自己的模型并与 PyTorch FP32 对比](docs/simulation.md)

### 1. 安装、验证与无板卡仿真（无需 FPGA）

> **运行环境说明**：Linux（Ubuntu 22.04/24.04）原生支持全栈流程（Ubuntu 24.04 建议安装 Verilator `>= 5.026`）。**Windows 用户**可在原生 PowerShell 直接运行 `opennpu compile` 与 `opennpu verify`；如需运行 C11 运行时（`make build`）、`--backend mock` 与 Verilator RTL 仿真，推荐使用 **WSL2（Ubuntu）** 或 Linux Docker 容器。

```bash
git clone https://github.com/openasic-org/OpenNPU.git && cd OpenNPU
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -e ".[host]"
make build

# 1) 非循环二进制验证 + 软件 Mock 常驻演练（零下载、零硬件）
opennpu verify examples/offline_demo --strict
opennpu run examples/offline_demo --backend mock --out-dir build/demo_resident

# 2) Verilator SystemVerilog RTL 周期精确仿真（140 MHz 基线 rtl/ 或 160 MHz rtl_160m/）
make sim JOBS=4 && make -C rtl/sim lint smoke JOBS=4
opennpu verify examples/offline_demo --strict --rtl rtl/sim/build/opennpu_sim
python3 -B examples/quickstart/compare_pytorch_vs_rtl.py --sim rtl/sim/build/opennpu_sim

# 可选：仿真并存的 160 / 320 MHz 高频 RTL 变体
make sim-160m JOBS=4 && make -C rtl_160m/sim lint smoke JOBS=4
opennpu verify examples/offline_demo --strict --rtl rtl_160m/sim/build/opennpu_sim
```

### 2. 编译你自己的 PyTorch / ONNX 模型

```bash
opennpu compile --torch examples/quickstart/model.py:build_model --torch-route direct --input-shape 1,64 --out ./bundle_torch

python3 - <<'PYTHON'
import torch
from examples.quickstart.model import build_model
torch.onnx.export(build_model().eval(), (torch.zeros(1, 64),), "quickstart.onnx",
                  input_names=["x"], opset_version=17, dynamo=False)
PYTHON
opennpu compile --onnx quickstart.onnx --quant bf16 --partition auto --out ./bundle_onnx

# 或查看内置 12 款模型配方计划（完整构建加 --weights-dir DIR --out ./r18）
opennpu compile --recipe resnet18 --dry-run
```

### 3. 一键部署与 `140 MHz` / `160 MHz` 热切换（ZCU102 零重启）

在 ZCU102 开发板（`Ubuntu 22.04 / Linux 5.15+ ARM64`，无需安装 `libssl-dev`）安装内核头文件与编译工具，拉取前请核验 `SHA256SUMS`（详见 [`docs/simulation.md#release-files`](docs/simulation.md#release-files) 与 [`docs/zcu102.md`](docs/zcu102.md)）。

```bash
pip install -e ".[board]"
make build && make driver

# 默认部署 140/280 MHz 比特流
opennpu fetch --source github --repo openasic-org/OpenNPU --pack hardware --sums SHA256SUMS --packs-dir ./prebuilt_packs
sudo ./fpga/zcu102/scripts/board_up.sh --execute --owner "$USER" --profile 140m
opennpu doctor --backend zcu102

# 可选：零模型重编译热切换至 160/320 MHz 比特流（从 GitHub Release v1.1.0 拉取并校验）
sudo ./fpga/zcu102/scripts/board_down.sh --execute
./fpga/zcu102/scripts/fetch_bitstream.sh --freq-profile 160 \
  --url https://github.com/openasic-org/OpenNPU/releases/download/v1.1.0/opennpu-zcu102-160m.bit.bin \
  --expected-sha256 1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd
sudo ./fpga/zcu102/scripts/board_up.sh --execute --owner "$USER" --allow-known-static-pl \
  --profile 160m --sha256 1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd

# 常驻模式实跑并采集 18 路 INA226 整板功耗
# （opennpu run --backend zcu102 会自动读取 /run/opennpu/deployment_record.json 中的 board_mhz，亦可显式传 --freq-mhz 159.984）
opennpu run ./bundle_torch --backend zcu102 --mode resident --freq-mhz 159.984 --power --out-dir ./results_zcu102

# 零重启无损退场
sudo ./fpga/zcu102/scripts/board_down.sh --execute
```

---

## ZCU102 真硅片实测总览（`140 MHz` & `160 MHz`）

全部脱敏回执位于 [`benchmarks/receipts/`](benchmarks/receipts/)（37 项负载 140 MHz 完整战役回执见 [`silicon_140m_37model_campaign_20261218.json`](benchmarks/receipts/silicon_140m_37model_campaign_20261218.json)；160 MHz 双频对比见 [`silicon_160m_dual_freq_20261218.json`](benchmarks/receipts/silicon_160m_dual_freq_20261218.json)；160 MHz 1K 展示与 YOLOv8n 见 [`silicon_160m_photoreal_1k_showcase_20261219.json`](benchmarks/receipts/silicon_160m_photoreal_1k_showcase_20261219.json) 与 [`silicon_160m_yolov8n_20261219.json`](benchmarks/receipts/silicon_160m_yolov8n_20261219.json)）。

### 1. `140 MHz` vs `160 MHz` 双频真硅片实测对比（零重编译）

热切换 `opennpu-zcu102-160m.bit.bin`（`159.984 / 319.968 MHz`，**`+14.29%`（`8/7`）主频**、**`+14.22%` Verilator 净提速**、`201,182 LUT [73.4%]`、`637.5 BRAM36`、`342 DSP`）至同一套预编译模型，一次通关 **12/12 L0 门禁**（含 `9/9` `opennpu-llama` 与 Verilator 逐位一致）、**100× 高地址 DDR 背靠背压测**（`100/100` 逐字节一致、`5.31 W`），以及 **8 款跨模态整网与 140 MHz 及 Verilator 逐位完全一致**：

| 模型（层级） | 140M == 160M | 140 MHz 纯 PL | 160 MHz 纯 PL | **PL 加速比** | 18 路整板功耗（`140 → 160`）* | 数值与验证 |
| :--- | :---: | ---: | ---: | ---: | :---: | :--- |
| **CLIP ViT-B/32**（`L3`，13 阶段） | 逐位一致 | 89.11 ms | **78.16 ms** | **1.1401×** | `4.45 → 4.67 W`（`+0.22 W`） | FP32 cos `0.999986` |
| **Mamba-2 370M**（`L1`，145 阶段） | 逐位一致 | 120.86 ms | **106.55 ms** | **1.1343×** | `4.34 → 4.52 W`（`+0.18 W`） | Top-1 `15 = 15` |
| **Whisper-Tiny**（`L1`，11 阶段） | 逐位一致 | 25.63 ms | **22.60 ms** | **1.1343×** | `4.37 → 4.55 W`（`+0.18 W`） | Top-1 `542 = 542` |
| **ResNet-50 B13**（`L1`，18 阶段） | 逐位一致 | 104.26 ms | **92.16 ms** | **1.1312×** | `4.47 → 4.64 W`（`+0.17 W`） | ImageNet Top-1 精确一致 |
| **Real-ESRGAN x2plus**（`L2`，71 阶段） | 逐位一致 | 91.22 ms | **80.98 ms** | **1.1264×** | `4.35 → 4.54 W`（`+0.19 W`） | **59.24 dB** PSNR |
| **未见架构 Low-Rank MLA**（`L4`） | 逐位一致 | 0.14 ms | **0.13 ms** | **1.1263×** | `4.31 → 4.50 W`（`+0.19 W`） | 零改动未见新架构 PASS |
| **Qwen3-0.6B W4**（`L1`，29 阶段） | 逐位一致 | 162.74 ms | **144.66 ms** | **1.1249×** | `4.38 → 4.61 W`（`+0.23 W`） | Top-1 `3922 = 3922` |
| **Real-ESRGAN animevideov3**（`L2`，4×） | 逐位一致 | 17.53 ms | **15.69 ms** | **1.1170×** | `4.36 → 4.59 W`（`+0.23 W`） | **62.36 dB** PSNR |

*\*表中功耗增量按两位小数展示值计算（`+0.17` 至 `+0.23 W`）；未舍入的原始 INA226 增量（`+0.167` 至 `+0.230 W`，其中 Whisper `+0.172 W`、x2plus `+0.197 W`、Qwen3 `+0.222 W`）完整保留于 `benchmarks/receipts/silicon_160m_dual_freq_20261218.json`。*

### 2. 37 项 `140 MHz` 负载战役 + `160 MHz` YOLOv8n（共 **38 项实板负载** · **13 大领域**）

在物理 ZCU102 实板完成（140 MHz 战役：单次连续启动、`1,090` 次派发、`684` 次 C11 `stage_copies`、`37/37` 完整 18 路 INA226 功耗 `4.26–5.36 W`、`12/12` L0 门禁含 `9/9` `opennpu-llama` 与 Seg-MMU 黏滞 `0x098` 恢复；叠加 160 MHz YOLOv8n 与 1K 闭环）：

| 战役层级 | 覆盖范围 | 实板验收结果 | 关键量化指标 |
| :--- | :--- | :--- | :--- |
| **L0 硬件安全门禁** | MMU ID、Seg-MMU RO+40b+`0x098`、`opennpu-llama`（3×3） | **`12 / 12 PASS`**（140M & 160M） | `9/9` `opennpu-llama` 与 Verilator 逐位一致；黏滞 `0x098` 无损恢复 |
| **L1 核心整网** | 11 款旗舰整网（CNN、语音、VLM、LLM、SSM、线性注意力、扩散） | **`9 / 11 PASS`**（`2` 项已披露 `FAIL_ACC`） | `Visage all-77`：`357.7M` 周期（`2.55 s` PL），**端到端耗时加速 `1.925×`（`112.3 s`）**、**能耗降 `36.3%`**、`58.93 dB` PSNR；`ResNet-50` `1.075×` / `MobileNetV2` `1.102×` PL 提速 |
| **L2 真实权重超分** | 4 款 `Real-ESRGAN` 变体 + 313 阶段 `Swin2SR-Lightweight x2` | **`5 / 5 PASS`**（`5/5` RTL 逐位一致） | 单块纯 PL `17.5–117.1 ms`，**`55.77–63.21 dB` PSNR**（`cos >= 0.999996`），`4.31–4.80 W` |
| **L3 新增经典整网** | `CLIP ViT-B/32`、`DenseNet-121`、`ModernBERT-base`、`SmolLM2-135M`、`UViT-Small`、`DnCNN`、`MobileNetV3-L/S`、`SqueezeNet-1.1` | **`9 / 9 PASS`**（`9/9` RTL 逐位一致） | L3 全部 `4/4` 分类器 Top-1 精确一致（跨 L1+L3 合计 `8/8`）；`UViT-Small` `64.32 dB`；`DenseNet-121` `431` 次零拷贝接力 |
| **L4 未见架构与新算子** | **8 款零改动未见新架构** + 4 条新算子链 | **`12 / 12 PASS`**（`12/12` RTL 逐位一致） | `FP32 cos = 0.999995–1.000000`，`PSNR = 62.75–81.20 dB`，`4.26–4.32 W` |
| **160 MHz 目标检测** | `YOLOv8n`（`COCO-80, 320×320`，11 阶段，外部评测权重） | **`PASS`**（`4/4` 评测输入） | `26.43 ms` 纯 PL（`37.84 FPS` PL）/ `486.7 ms` 板上 warm E2E（`2.06 FPS`），`5/5` 匹配（`Mean IoU 0.9983`），`4.555 W` |

> **诚实精度披露（`2` 项洁净硬件 `FAIL_ACC`）**：`tinyclip_b13`（图像 cos `0.9840`、文本 cos `0.999993`，无关人像提示词排序翻转）与 `smolvlm2_256m_b13`（Top-1 token 精确匹配 `1055=1055`、连接器 cos `0.9994`、16-token 联合隐状态 cos `0.8680` 低于 `0.90` 门槛）均在**零硬件故障**且**与 Verilator RTL 逐位一致**的前提下完成，属于 BF16/W4 量化精度特性而非硬件或运行时缺陷。全部 38 项负载明细（含 `v1.0` `Qwen3-1.7B` 基线）与 13 大领域谱系见 [`docs/model_zoo.md`](docs/model_zoo.md)。

### 3. 核级 W4-g32 解码基准（`139.986 MHz`，7-Bin W4 Fold）

- **Qwen3-0.6B（28 层）**：`148,523` 周期/层（Fold 加速 `1.305×`）-> 逐层投影 **`33.66 tok/s`**（`T=1`）· **`101.52 nodes/s`**（`T=4`），有效带宽 `8.34 GB/s`，解码套件合并功耗 `4.25 W`。
- **SmolVLM2 文本分支（30 层）**：`40,535` 周期/层（Fold 加速 `1.258×`）-> 逐层投影 **`115.12 tok/s`**（`T=1`）· **`358.96 nodes/s`**（`T=4`），有效带宽 `6.87 GB/s`，合并功耗 `4.25 W`。

> **口径说明**：解码 `tok/s` 为实测 7-Bin 硬件核按层数外推投影（不含主机采样与未建图注意力开销）；图版 02 为核级投影，图版 03 为 140 MHz 提交资源占用（`207,885 LUT`）；4wave 实测 15 个块输出摘要一致，公开包因上游许可限制分发其中 13 个。

<p align="center">
  <img src="docs/assets/fig1_llm_decode_efficiency_zh.png" alt="OpenNPU v1.0 ZCU102 W4-g32 解码核逐层投影和折叠加速" width="100%"/>
</p>

<p align="center">
  <img src="docs/assets/fig4_silicon_footprint_accuracy_zh.png" alt="XCZU9EG 资源占用与 1.017 倍的实测和仿真周期比中位数" width="100%"/>
</p>

<p align="center">
  <img src="docs/assets/visage_silicon_gallery_zh.png" alt="ZCU102 真硅片 Visage-Image 生成人像与 PyTorch FP32 对比" width="100%"/>
</p>

---

## 仓库目录总览

```text
OpenNPU/
├── rtl/                 # 冻结 140/280 MHz 洁净 SystemVerilog 硬件源码（top/pe/vpu/dma/memory/control/arith/sim）
├── rtl_160m/            # 并存 160/320 MHz 高频 RTL 变体（+14.29% 主频 / +14.22% Verilator 净提速、零重编译）
├── fpga/zcu102/         # ZCU102 Vivado 构建流、140m/160m 配置与 DTSI、XDC 与零重启上下板脚本
├── runtime/             # C11/C++17 HAL、40-bit Linux CMA 驱动（GPL-2.0-only）、PL 优先常驻运行器与 ggml 后端
├── python/opennpu/      # 统一 Python 包（`opennpu` CLI）：PyTorch/ONNX 前端、IR、三引擎调度、非循环验证与 12 模型配方
├── examples/            # quickstart、offline_demo、custom_op 教程与 photoreal_1k_sr（2×/4× 分块超分运行器）
├── benchmarks/          # 开放 ZCU102 帕累托榜单（13 项）、防作弊校验器与 140M/160M/1K/YOLO 脱敏硅片回执
├── docs/                # 现代交互式静态官网（GitHub Pages）、2× HiDPI 实板图集与技术文档
├── tests/               # 全栈单测、集成测试、Verilator、ARM64 QEMU 与发版洁净检查
└── release/             # 发版打包、运行时源码清单与离线 Ed25519 签名脚本
```

---

## ZCU102 帕累托榜单

欢迎提交可复现的 ZCU102 测试结果。

- 在[交互榜单](https://openasic-org.github.io/OpenNPU/?lang=zh#leaderboard)查看负载与回执，生成 JSON 草稿并补全证据。
- 本地运行 `python3 benchmarks/verify_submission.py benchmarks/submissions/<your_id>.json`；
- 提交 PR 至 [`benchmarks/submissions/`](benchmarks/submissions/)（规则详见 [`benchmarks/README.md`](benchmarks/README.md)）。

---

## 技术支持与社区交流

- **官方技术支持论坛（OpenASIC 社区）**：http://openasic.org/category/11/opennpu — 欢迎就 RTL 微架构、Verilator 仿真、模型编译与 ZCU102 上板部署提问交流，或分享你的二次开发成果。
- **问题反馈与贡献代码**：[GitHub Issues](https://github.com/openasic-org/OpenNPU/issues)

---

<b>由复旦大学 VIPLAB 与 StarSilicon 联合开发</b> · 主要作者：林言熙（<code>linyx0714@gmail.com</code>）

## 开源许可与引用

- **硬件 RTL（`rtl/`、`rtl_160m/`）、OpenNPU 自研 ZCU102 比特流（`140m` & `160m`）、编译器、用户态运行时、文档与榜单**：[Apache-2.0](LICENSE)
- **Linux 内核内存驱动（`runtime/driver/`）**：[GPL-2.0-only](LICENSES/GPL-2.0-only.txt)
- **第三方模型权重（GitHub Releases / Hugging Face Hub / 外部评测）**：遵循原上游许可（本 Git 仓库不含任何第三方权重与 AGPL 代码），详见 [`docs/third_party_licenses.md`](docs/third_party_licenses.md)。
