# ZCU102 `160 / 320 MHz` Profile (`rtl_160m`)

This profile pairs the coexisting high-frequency RTL ([`../../../../rtl_160m/`](../../../../rtl_160m/)) with the drop-in `160m` ZCU102 overlay and Vivado reopen signoff receipt (`opennpu_160m_signoff.json`).

## Binary Identity

The signed `26.5 MB` first-party Apache-2.0 FPGA bitstream (`opennpu-zcu102-160m.bit.bin`) is published as a GitHub Release asset under tag `v1.1.0` (not committed into Git):

- **Filename**: `opennpu-zcu102-160m.bit.bin`
- **Size**: `26,510,780` bytes
- **SHA-256**: `1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd`
- **USR_ACCESS**: `0xF4A7F6C6`

## Hot-Swap Deployment on ZCU102 (Zero Recompile)

If the `140m` overlay is currently loaded, tear it down cleanly first, fetch/verify the `160m` bitstream from GitHub Releases `v1.1.0` (or `--local-file`), and bring up the `160m` overlay:

```sh
sudo fpga/zcu102/scripts/board_down.sh --execute

# Fetch directly from GitHub Release v1.1.0 (or substitute --local-file ./opennpu-zcu102-160m.bit.bin)
fpga/zcu102/scripts/fetch_bitstream.sh \
  --freq-profile 160 \
  --url https://github.com/openasic-org/OpenNPU/releases/download/v1.1.0/opennpu-zcu102-160m.bit.bin \
  --expected-sha256 1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd

sudo fpga/zcu102/scripts/board_up.sh \
  --execute \
  --owner "$USER" \
  --allow-known-static-pl \
  --profile 160m \
  --sha256 1c33407fa08100502122652978c70210e4a99e0faa122364faa198e0bf5cf4cd
```

Once `/run/opennpu/deployment_record.json` records `board_mhz: 159.984`, `opennpu run --backend zcu102` automatically reads `159.984 MHz` (and rejects any conflicting `--freq-mhz` override differing by `> 0.5 MHz`).

## Offline Device Tree Overlay Check

```sh
mkdir -p build/dts
dtc -@ -I dts -O dtb -o build/dts/opennpu-160m.dtbo \
  fpga/zcu102/profiles/160m/opennpu-zcu102-6port-160m.dtsi
```

## Vivado Synthesis (`160 / 320 MHz`)

```sh
driver="$PWD/fpga/zcu102/vivado/build.tcl"
mkdir -p build/zcu102-160m/tmp
cd build/zcu102-160m
export TMPDIR="$PWD/tmp" TMP="$PWD/tmp" TEMP="$PWD/tmp"
vivado -mode batch -source "$driver" -tclargs -profile 160 -threads 4 -stop_after synth -out_dir "$PWD/run"
```
