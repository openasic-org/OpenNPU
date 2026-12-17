# Security & Hardware Safety Policy

## Reporting a Vulnerability or Hardware-Safety Bug

Please report security vulnerabilities, kernel driver bugs (`runtime/driver/opennpu_mem.c`), DMA/MMU isolation defects, or board-safety issues privately to:

- **Yanxi Lin**: `linyx0714@gmail.com`

Include reproduction steps, target board/kernel version, and observed register or kernel diagnostics.

## Hardware Safety Boundaries

- **UIO Device Verification**: `libopennpu_hal` refuses to touch unverified UIO nodes (such as ZCU102 `axi-pmon` on `/dev/uio0..3`), verifying sysfs device name, `S_ISCHR`, `st_rdev`, and MMIO map geometry before any CSR write.
- **Zero-Reboot Overlay Safety**: `fpga/zcu102/scripts/board_up.sh` and `board_down.sh` operate strictly via Linux `configfs` overlays and never modify `/boot`, `BOOT.BIN`, QSPI, or U-Boot.
- **Release Authenticity**: Official release artifacts and prebuilt bitstreams are accompanied by `SHA256SUMS` and a detached offline Ed25519 signature attached to the GitHub Release.
