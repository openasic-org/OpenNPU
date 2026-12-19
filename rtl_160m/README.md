# OpenNPU v1.0 High-Frequency RTL Variant (`160 / 320 MHz`)

`rtl_160m/` is the **coexisting high-frequency RTL variant** of OpenNPU v1.0 targeting **159.984 MHz shell / 319.968 MHz matrix** on AMD Xilinx ZCU102 (`xczu9eg-ffvb1156-2-e`).

The frozen **140 / 280 MHz baseline RTL in [`../rtl/`](../rtl/) is intentionally kept bit-for-bit untouched** so existing 140 MHz builds, Verilator baselines, and silicon receipts remain 100% reproducible.

## Wire-ABI Compatibility & Zero Recompile

`rtl_160m/` preserves **100% binary compatibility** with the OpenNPU v1.0 Wire-ABI (`0x4E315047` program magic, `0x4E315042` core ID, `0x4E324D55` MMU ID, `0x64280100` 6-port 40-bit capability):

- **Zero model recompilation**: every compiled bundle built for 140 MHz runs unchanged on 160 MHz.
- **Bit-exact numerical parity**: 64/64 regression packages (`17,974,288` output bytes) match the 140 MHz RTL with **0 ULP difference**, verified both in Verilator RTL simulation and on real ZCU102 silicon across all 8 dual-frequency cross-modal models (`ResNet-50`, `Whisper-Tiny`, `Qwen3-0.6B W4`, `Mamba-2 370M`, `Real-ESRGAN animevideov3`, `Real-ESRGAN x2plus`, `CLIP ViT-B/32`, and `u03_lowrank_mla_block`; the same `160 MHz` bitstream subsequently also executed the end-to-end 1K Visage+SR showcase and YOLOv8n COCO-80 evaluation).
- **Three-tier frequency & speedup accounting**: **`+14.29%` (`8/7`) raw clock gain** (`159.984 / 139.986 MHz`), **`+14.22%` net Verilator throughput gain** after `+0.0597%` pipeline cycle overhead (`30,777,411` vs `30,759,047` cycles across 64 regression packages), and **`1.117×–1.140×` measured real-silicon PL speedup** across the 8 dual-frequency models on ZCU102.

## Summary of Microarchitectural Pipeline Cuts (26 SV Modules + MMCM)

All changes relative to [`../rtl/`](../rtl/) are bounded register retiming and fanout-splitting cuts across 26 SystemVerilog modules plus the MMCM clock divider:

| Subsystem | Modified Modules | Key Retiming / Fanout Cuts |
|---|---|---|
| **Clocking** (`top/`) | `opennpu_clocks.v` | `MMCME4_ADV` set to `DIVCLK_DIVIDE=5`, `CLKFBOUT_MULT_F=64.000`, `CLKOUT0_DIVIDE_F=4.000` (`VCO = 1279.872 MHz` -> `matrix_clk = 319.968 MHz`, `shell_clk = 159.984 MHz` from `99.990 MHz` PS reference) |
| **PE Array & Frontend** (`pe/`, `arith/`) | `opennpu_pe_array.sv`, `opennpu_pe_frontend.sv`, `opennpu_pe_dsp_slice.sv`, `opennpu_bfp_group_aligner.sv`, `opennpu_bfp_stripe_fp32_acc.sv`, `opennpu_fp32_add_fast6.sv` | Decomposed W4/BFP operand muxing, DSP pre-add / accumulator register balancing, FP32 adder pipeline retiming (`fast_raw 319.968 MHz`) |
| **VPU & VStream** (`vpu/`) | `opennpu_vpu_8lane.sv`, `opennpu_vpu_vstream_engine.sv`, `opennpu_vpu_sram_bridge.sv`, `opennpu_vpu_vec_fifo16.sv` | AGU/scoreboard path splitting, SRAM bridge request-skid isolation, vector FIFO timing margining |
| **DMA & Strided Engines** (`dma/`) | `opennpu_dma.sv`, `opennpu_strided_load.sv`, `opennpu_strided_store.sv`, `opennpu_window_ctrl.sv`, `opennpu_axi_read_stream.sv`, `opennpu_micro_loop_sequencer.sv` | Strided address generator retiming, write-pack pipeline cuts, lookahead stream credit isolation |
| **Memory & SegMMU** (`memory/`) | `opennpu_seg_mmu.sv`, `opennpu_scratchpad.sv`, `opennpu_read_credit_queue.sv`, `opennpu_read_lease.sv`, `opennpu_tensor_ports.sv` | 6-port 40-bit segment translation register slicing, scratchpad bank decode and credit-queue retiming |
| **Control & Core Shell** (`control/`, `top/`) | `opennpu_core.sv`, `opennpu_page_control.sv`, `opennpu_fetch.sv`, `opennpu_engine_dispatch.sv`, `opennpu_control.sv` | Page-table fetch/decode pipeline registers and engine dispatch fanout replication |

## ZCU102 Vivado 2019.1 Reopen Signoff Summary

Full sanitized signoff metadata is recorded in [`../fpga/zcu102/profiles/160m/opennpu_160m_signoff.json`](../fpga/zcu102/profiles/160m/opennpu_160m_signoff.json).

- **Clock domains (reopened routed DCP, 0 user uncertainty override)**:
  - `matrix_clk` (`319.968 MHz`, `3.125 ns`): `WNS = +0.058 ns`, `WHS = +0.039 ns`, `WPWS = +1.020 ns` (`0 / 255,527` failing endpoints)
  - `shell_clk` (`159.984 MHz`, `6.250 ns`): `WNS = +0.065 ns`, `WHS = +0.055 ns`, `WPWS = +1.625 ns` (`0 / 283,050` failing endpoints)
  - Gray-coded async FIFO bus skew: `10 / 10` crossings MET (`worst slack = +1.221 ns`)
- **Cleanliness**: `0` Critical Warnings, `0` Synth 8-4445, `0` CDC waivers, `0` DRC errors, `0` unrouted nets (`340,528 / 340,528` routed)
- **Utilization (`xczu9eg`)**: `201,182` CLB LUTs (`73.40%`), `153,545` FFs (`28.01%`), `637.5` BRAM36 (`69.90%`), `342` DSP48E2 (`13.57%`)
- **Signed bitstream identity**: `opennpu-zcu102-160m.bit.bin` (`26,510,780 B`, `USR_ACCESS = 0xF4A7F6C6`, SHA-256 `1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd`)

## Local Verilator Simulation

From the repository root:

```sh
make sim-160m
make -C rtl_160m/sim BUILD="$PWD/build/sim_160m" lint smoke
```
