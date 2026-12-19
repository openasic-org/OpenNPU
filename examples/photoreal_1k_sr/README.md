# End-to-End 1K Photorealistic Super-Resolution Pipeline on ZCU102

This example provides the zero-PyTorch, Python `3.10+` / NumPy `1.21+` / Pillow `9.0+` tiled super-resolution runner used to execute the **160 MHz ZCU102 1K photorealistic showcase**:

`Text → 50-Step CFG=3.0 Visage (256×256) → 2× Real-ESRGAN x2plus (512×512) & 4× Real-ESRGAN x4plus (1024×1024)`

## Highlights

- **Single persistent resident worker**: keeps all 71 RRDB stages resident inside `opennpu-chain serve-resident` (`--resident-mb 1280` -> `0` evictions across every tile).
- **Per-slot C11 zero-copy stage chaining**: uses resident `from_stage` DMA-buffer copies (`2,325` copies on 25-tile 2× SR; `4,606` copies on 49-tile 4× SR) plus zero-transpose FP32→BF16 packing.
- **`TMPDIR`-aware scratch**: honors `TMPDIR` (for example `TMPDIR=/dev/shm/opennpu_tmp` on ZCU102 to avoid SD card churn during multi-tile dispatch).
- **Seamless overlap blending**: computes linear feather weights across overlapping tiles and emits atomic `fsync+sync` `result.png`, `comparison.png`, and `receipt.json` with 18-rail INA226 power telemetry.

## Usage on ZCU102 (`160 MHz` or `140 MHz`)

```bash
# Optional: keep temporary stage I/O in RAM on ZCU102
mkdir -p /dev/shm/opennpu_tmp
export TMPDIR=/dev/shm/opennpu_tmp

# 2x Photorealistic Portrait SR (256x256 -> 512x512, 25 tiles of 64->128)
python3 -B examples/photoreal_1k_sr/run_photoreal_tiled_sr.py \
  --bundle ./sr_realesrgan_x2plus_64to128 \
  --input ./visage_zcu102_full.png \
  --out-dir ./out_sr_2x \
  --profile 160m \
  --resident-mb 1280

# 4x Photorealistic Portrait SR (256x256 -> 1024x1024, 49 tiles of 48->192)
python3 -B examples/photoreal_1k_sr/run_photoreal_tiled_sr.py \
  --bundle ./sr_realesrgan_x4plus_real_photo_48to192 \
  --input ./visage_zcu102_full.png \
  --out-dir ./out_sr_4x \
  --profile 160m \
  --resident-mb 1280
```

Pass `--mock` on a host without FPGA hardware to validate graph planning, `from_stage` chaining, overlap feathering, and output encoding via the host mock `opennpu-chain`.

## Verified 160 MHz Real-Silicon Telemetry (`2026-12-19`)

| Stage | Resolution | Tiles / Dispatches | HW Cycles | Pure PL Time | Warm/Stage Wall Time | Evictions | C11 `stage_copies` | Board Power (18-Rail INA226) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Visage 50-Step CFG=3.0 | `256×256` | `1 / 2,087` | `15,243,870,118` | `95.284 s` | `350.63 s` | `0` | — | `6.052 W` (`747.35 J`) |
| Real-ESRGAN `x2plus` (`64→128`) | `256→512` | `25 / 1,775` | `1,218,988,202` | `7.619 s` | `78.51 s` | `0` | `2,325` | `4.667 W` (`151.79 J`) |
| Real-ESRGAN `x4plus` (`48→192`) | `256→1024` | `49 / 3,528` | `5,362,729,219` | `33.520 s` | `207.47 s` | `0` | `4,606` | `5.099 W` (`471.97 J`) |
| **Combined End-to-End 1K Pipeline** | **`256→1024`** | **`7,390` dispatches** | **`21,825,587,539`** | **`136.424 s`** | **`741.3 s` total orchestrator** | **`0`** | **`6,931`** | **`4.67–6.05 W`** |

> **Reproducibility Scope (`v1.1.0`)**: This release provides the verified ZCU102 silicon receipts (`benchmarks/receipts/silicon_160m_photoreal_1k_showcase_20261219.json`) and the complete board-side tiled SR runtime (`run_photoreal_tiled_sr.py` + `sr_wire.py`). Automated generation of `tile_contract.json` bundles directly from upstream Real-ESRGAN `.pth` checkpoints is planned for a follow-up guide/release.
