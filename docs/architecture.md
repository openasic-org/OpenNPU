# OpenNPU v1.0 Microarchitecture & ISA Overview

OpenNPU v1.0 is a general-purpose, single-bitstream FPGA neural processing unit verified on Xilinx ZCU102 (`XCZU9EG`). Every neural architecture — CNN, Vision Transformer, Audio, VLM, W4 LLM, State-Space Model (Mamba-2 / Gated-DeltaNet), and Diffusion (Visage-Image) — executes on the **same frozen hardware** without model-specific RTL changes.

<p align="center">
  <img src="assets/architecture.svg" alt="OpenNPU v1.0 Architecture" width="100%"/>
</p>

## 1. Dual-Clock Architecture

- **Shell Clock (`139.986 MHz`, `BUFGCE_DIV /2`)**: Drives the AXI-Lite control plane, 6-port 40-bit DMA, Segment MMU, 16-bank scratchpad, instruction fetcher/dispatcher, and programmable 8-lane SIMD VPU.
- **Fast Matrix Clock (`279.972 MHz`, `BUFGCE_DIV /1`)**: Drives the 256-DSP morphable PE array at exact 2:1 phase alignment via a single shared `MMCME4_ADV`, exchanging operands through distributed LUTRAM async CDC FIFOs (verified across all 5 async FIFOs / 10 directed Gray bus-skew groups).

## 2. Morphable 256-DSP PE Array (`rtl/pe/`)

Four `4×16` DSP48E2 tiles dynamically reconfigure in **zero cycles** per matrix descriptor:

| Mode | Geometry | Target Workload | Peak Throughput @ 139.99 / 279.97 MHz |
| :---: | :---: | :--- | :--- |
| **Mode 0** | `16×16` | Conv2D, ViT, Prefill, Diffusion | `512 MAC/shell-cyc` (`143.3 GOPS`) BF16/BFP; `2×` INT8 via 1-DSP dual-MAC |
| **Mode 1** | `4×64` | LLM Decode `T=1..4`, Speculative Verification, `M=1 W4 Fold` | `4×` wider column parallelism for low-batch decode |
| **Mode 2** | `4×16×4K` | Narrow-MN / Long-K Reductions | Parallel 4-way K-stripe reduction |

- **Boundary Block Floating-Point (BFP) + Zero-DSP `W4-g32`**: Exponent alignment and `W4-g32` group dequantization (32 4-bit weights + 16-bit scale = `4.5 bits/weight`) occur at the array periphery, keeping the core PE array at exact `1.000 DSP48E2 / PE` with FP32 accumulation.

## 3. Programmable 8-Lane SIMD VPU (`rtl/vpu/`)

Replaces hardwired per-operator chimneys with a single programmable 64-bit micro-ISA vector unit:
- **Execution**: 8× FP32 FMA + 8× minimax PWL SFU (`EXP`, `LOG2`, `RECIP`, `RSQRT`) + explicit SV `initial` BRAM activation LUTs (`GELU`, `SiLU`, `Sigmoid`, `Tanh`) + balanced 8-lane `SUM/MAX/ARGMAX` reduction tree + 3-stage `VStream` chaining (`II=1`).
- **Reusable Microcode**: Parameterized microprograms live in a 256-word on-chip IMEM; launch descriptors override AGU addresses, dimensions, and scalar registers dynamically so identical operator kernels reuse IMEM across layers.

## 4. 6-Port 40-bit Memory Hierarchy (`rtl/dma/`, `rtl/memory/`)

- **6 Direct 128-bit AXI4 Masters (`4×HP0..3 + 2×HPC0..1`)**: `96 B/shell-cyc` aggregate read bandwidth (`13.44 GB/s` line rate at 140 MHz) directly connected to PS DDR4 without data SmartConnects.
- **40-bit Segment MMU**: 4 contexts × 256 × 16 MiB segments = 16 GiB addressable space spanning both low (`<2 GiB`) and high (`0x8_0000_0000+`) DDR4, with hardware valid and read-only fault trapping (`0x098 FIRST_ERR_DIAG`).
- **16-Bank Unified Scratchpad (`W0/W1`, `X0/X1`)**: Supports concurrent `DMA ‖ PE ‖ VPU` issue via bank coloring, plus hardware 4D sliding-window / zero-padding Halo DMA, indexed MoE gather, and 2D Micro-Loop descriptor compression.

## 5. Wire-ABI Compatibility Constants (v1.0)

For zero-overhead interoperability with the prebuilt silicon-verified ZCU102 bitstream, OpenNPU v1.0 standardizes the following wire constants:
- **Instruction Stream Magic**: `0x4E315047` (64-byte fixed descriptor packets)
- **Hardware Identity CSRs**: Core `0x4E315042` (`0x014`), MMU `0x4E324D55` (`0x100`), Capability `0x64280100` (`0x104`: 6 ports, 4 contexts, 40-bit PA, 256 entries)
- **CSR Completion Handshake**: Idle `0x00` → write `START (0x01)` → poll exact `0x03 (BUSY|DONE)` → read status/diagnostic/cycles → single `ACK (0x02)` → drain to `0x00` (transient `0x13` permitted only during drain; idle `ACK` deterministically returns AXI `SLVERR`).
