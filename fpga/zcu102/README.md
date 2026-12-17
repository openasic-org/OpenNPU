# OpenNPU on ZCU102

The board shell exposes a 4 KiB AXI-Lite control window at `0xA0000000`.
A segment MMU maps the six 128-bit DMA ports to 40-bit physical addresses.
HP0–HP3 carry reads and writes. HPC0 and HPC1 provide two additional read paths.
The shell and matrix clocks share a 1:2 clock generator.

## Core smoke test

From the repository root, use GNU Make, Verilator 5 with timing support, a C++20
compiler and Python 3. Use a fresh build directory when changing parameters.

```sh
make -C rtl/sim BUILD="$PWD/build/sim" lint smoke
```

The testbench runs `fixtures/smoke_ro_guard` and `fixtures/smoke_high_ddr_stitch`
against the core's logical DDR model. It checks completion, drained writes, IRQ
acknowledgement and exact output bytes. Each fixture includes the task descriptor,
input image and expected output. Testing physical high DDR and protection faults
requires the MMU and a board.

## Synthesis

Use Vivado 2019.1 with licensed XCZU9EG support and the ZCU102 board files. The
driver stages private IP sources into a fresh output directory. Run from the
repository root with a writable build directory.

```sh
driver="$PWD/fpga/zcu102/vivado/build.tcl"
mkdir -p build/zcu102/tmp
cd build/zcu102
export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"
vivado -mode batch -source "$driver" -tclargs -threads 4 -stop_after synth -out_dir "$PWD/run"
```

Check `run/synth/inputs.sha256`, `synth-utilization.rpt`, `synth-hierarchy.tsv`,
`synth-cdc-zero-waiver.rpt` and `stage.txt`. The CDC constraints check both Gray
pointer directions for each of five asynchronous FIFOs. The flow preserves the
synthesis checkpoint before the in-memory optimization and CDC checks.

Valid stopping points are `bd`, `synth`, `place`, `route` and `signoff`. Each
invocation starts a new build. Signoff reopens the routed checkpoint in a fresh
process and converts the bitstream with `vivado/bit2bin.py`. Qualify each rebuilt
image independently before deployment.

## Device tree and compatibility

From the repository root, set `BASE_DTB` to a symbol-enabled base tree exporting
`fpga_full`, `amba`, `zynqmp_reset` and `zynqmp_clk`. Test the overlay offline.

```sh
mkdir -p build/dts
dtc -@ -I dts -O dtb -o build/dts/opennpu.dtbo fpga/zcu102/dts/opennpu-zcu102-6port.dtsi
fdtoverlay -i "$BASE_DTB" -o build/dts/merged.dtb build/dts/opennpu.dtbo
```

The overlay requests `opennpu-zcu102-140m.bit.bin` and names the generic UIO device
`opennpu`. The prebuilt 140 MHz setup can also expose `n1pb` as its UIO name.
In either case verify the character device and its control window before use.
The optional DMA buffer is named `opennpu-dma`.

| Wire ABI field | Value |
| --- | --- |
| Instruction header magic | `0x4E315047` |
| Core ID at `0x014` | `0x4E315042` |
| MMU ID at `0x100` | `0x4E324D55` |
| Six-port capability at `0x104` | `0x64280100` |
