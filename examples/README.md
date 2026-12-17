# OpenNPU Examples

| Directory | What it demonstrates | Requires PyTorch / Hardware? |
| --- | --- | --- |
| [`offline_demo/`](offline_demo/) | Pre-compiled, strictly verified 2-stage BF16 bundle (`MatMul -> ReLU`) ready for immediate `opennpu verify` and `opennpu run --backend mock` or ZCU102 dispatch. | No PyTorch; runs offline or on ZCU102 |
| [`quickstart/`](quickstart/) | Compile a custom PyTorch `nn.Module` from scratch into `opennpu.bundle.v1`, run strict binary verification, and execute in resident mode. | PyTorch (host compilation) |
| [`custom_op/`](custom_op/) | Developer guide to adding a new operator across frontend import, microcode lowering, non-circular binary verification, and RTL simulation. | Guide |

## Immediate 10-Second Smoke Test

```sh
make build
opennpu verify examples/offline_demo --strict
opennpu run examples/offline_demo --mode resident --backend mock --out-dir build/demo_out
```
