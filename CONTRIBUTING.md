# Contributing to OpenNPU

We welcome hardware extensions, compiler passes, model recipes, runtime improvements, and ZCU102/FPGA benchmark submissions!

## Development Quickstart

```bash
pip install -e ".[host]"
make build
make test
```

## Ways to Contribute

1. **Add a Model or Operator (`python/opennpu/`)**
   - Keep the compiler strictly **zero-model-specialization** — lower by operator semantics, tensor shapes, and precision rather than hardcoding model names.
   - Verify any frontend or lowering change against an **independent pre-lowering source reference** (PyTorch / ONNX Runtime) and run `pytest tests/unit/`.
   - See [examples/custom_op/](examples/custom_op/) for a complete walkthrough.
2. **Extend RTL or Port to a New FPGA Board (`rtl/`, `fpga/`)**
   - Add new board flows under `fpga/<board>/` following the layout of `fpga/zcu102/`.
   - Preserve exact `0-ULP` control, DMA, INT8, and W4-g32 behavior in `make sim` (Verilator) and verify `0 Synth 8-4445` and clean CDC in Vivado.
3. **Submit to the ZCU102 Pareto Leaderboard (`benchmarks/`)**
   - Any academic or industry team running an open or reproducible FPGA NPU on ZCU102 is welcome to submit.
   - Generate a template from the [OpenNPU Leaderboard](docs/index.html#leaderboard), run `python3 benchmarks/verify_submission.py benchmarks/submissions/<your_id>.json`, and open a pull request. See [benchmarks/README.md](benchmarks/README.md).

## Pull Request Checklist

- All unit and integration tests pass (`make test`).
- C11/C++17 builds pass with `-Wall -Wextra -Werror -pedantic`.
- No hardcoded machine paths, credentials, or large binary weights committed to Git.
