# Quickstart: PyTorch to OpenNPU Bundle

Compile a small two-layer PyTorch module into a verified `opennpu.bundle.v1`
bundle and execute it through the C11 resident runner in mock mode.

## Run

```sh
./examples/quickstart/run_quickstart.sh
```

Or step by step from the repository root:

```sh
make build
opennpu compile --torch examples/quickstart/model.py:build_model \
    --input-shape 1,64 --quant bf16 --out build/quickstart_bundle
opennpu verify build/quickstart_bundle --strict
opennpu run build/quickstart_bundle --mode resident --backend mock \
    --out-dir build/quickstart_run
```

To run the same bundle on a ZCU102 board after `sudo fpga/zcu102/scripts/board_up.sh --execute --owner "$USER"`:

```sh
opennpu run build/quickstart_bundle --mode resident --backend zcu102 --power \
    --out-dir build/quickstart_zcu102
```
