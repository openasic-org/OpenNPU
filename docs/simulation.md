# Simulate OpenNPU without an FPGA

Start with the bundled demo to check installation. Use Verilator when you need numerical outputs and cycle counts. The mock backend checks host dispatch and data movement. Its timing and outputs cannot establish RTL correctness or board performance.

## Set up a host

Run commands from the repository root. Use Python 3.10 or later, GNU Make, a C11/C++17 toolchain and Verilator with timing support. Linux supports the entire flow. On macOS, use native Python, Clang, GNU Make and Verilator for compilation and simulation. Use a Linux container for the Linux-specific runtime if needed. On Windows, Python compilation and strict bundle checks run in PowerShell. Use WSL2 or a Linux Docker environment for the C runtime and `make sim`. Build the simulator and run the Python capture in the same environment.

```bash
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -e '.[host]'
opennpu verify examples/offline_demo --strict
```

In PowerShell use `py -m venv .venv` and `.venv\Scripts\Activate.ps1`. In a container, mount the checkout read-write for builds and use a separate Linux virtual environment.

## Run a known workload

The offline demo needs no downloads after installation. Build the host runners for mock execution. The smoke target builds the simulator and runs two RTL fixtures. Use `make sim` to build just the simulator.

```bash
make build
opennpu run examples/offline_demo --backend mock --out-dir build/demo
make -C rtl/sim lint smoke JOBS=4
SIM=rtl/sim/build/opennpu_sim
opennpu verify examples/offline_demo --strict --rtl "$SIM"
```

For the classic models, obtain the matching release's trusted `SHA256SUMS` separately. The starter pack includes the 7bin and 4wave runs. For an offline transfer, replace the GitHub source and repository flags with `--source local --local-dir release_assets`.

```bash
opennpu fetch --pack starter --source github --repo yanxi-lin/OpenNPU \
  --sums SHA256SUMS --packs-dir build/packs
python -m opennpu.board.prebuilt run --mock --pack starter \
  --packs-dir build/packs --runner-bin runtime/build/opennpu-run --out-dir build/starter
```

## Compare your own model with FP32

Use a trusted, deterministic factory returning an evaluation-mode model with fixed weights. Replace the quickstart factory and dimensions below with yours. Generate **one** input and save its independent output before compiling. The example uses CPU FP32. To use a CUDA reference, set `device = "cuda"` on a CUDA host and keep TF32 disabled for the comparison. Export the same weights on CPU.

```bash
mkdir -p build
python - <<'PY'
import numpy as np
import torch
from examples.quickstart.model import build_model

device = "cpu"
torch.backends.cuda.matmul.allow_tf32 = False
torch.backends.cudnn.allow_tf32 = False
model = build_model().float().eval()
x = torch.randn(1, 64, generator=torch.Generator().manual_seed(42))
with torch.no_grad():
    y = model.to(device)(x.to(device)).cpu()
np.save("build/x.npy", x.numpy())
np.save("build/fp32.npy", y.numpy())
torch.onnx.export(model.cpu(), (x,), "build/model.onnx", input_names=["x"],
                  output_names=["y"], opset_version=17, dynamo=False)
PY

opennpu compile --torch examples/quickstart/model.py:build_model --torch-route direct \
  --input-shape 1,64 --inputs build/x.npy --quant bf16 --out build/torch
opennpu compile --onnx build/model.onnx --inputs build/x.npy --quant bf16 --out build/onnx
```

Choose either output directory. Use a fresh directory on each compile. For a multi-input ONNX graph, supply an NPZ with keys matching the ONNX input names.

```bash
BUNDLE=build/torch
opennpu verify "$BUNDLE" --strict --rtl "$SIM" --ref-mode cosine --min-cosine 0.999
python examples/quickstart/compare_pytorch_vs_rtl.py --sim "$SIM" \
  --bundle "$BUNDLE" --reference build/fp32.npy
```

The first command checks integrity and symbolic memory safety, then simulates every stage. It compares RTL with the compiler reference. The second command reruns the bundle and compares its final logical output with your PyTorch array. Without the two file arguments it builds its own quickstart example.

* **Exact** is the default. Every physical byte, including padding, must match. A numerical failure exits with code 2 and includes the stage measurements.
* **Cosine** checks each stage's logical values. It retains the physical verdict, PSNR in dB and maximum absolute error. Add `--max-abs-diff` to bound scale error. A perfect logical match gives infinite PSNR. The verifier forwards actual RTL values across stage boundaries.
* **Cycles** are the sum of resolved simulator cycles. Check each stage's `schedule.json` for actual BF16, INT8 and W4 counts. A local simulator can report `approved_release_tb=false`. Board qualification requires separate hardware evidence.

## Check or extend operator coverage

Run `opennpu op-matrix` to see the import cases and restrictions. For a rejected graph, inspect the first unsupported node, its attributes and the static shapes. Follow the [custom operator walkthrough](../examples/custom_op/README.md) to add an importer case and a lowering. Include a rejected variant, regenerate the matrix, then repeat strict verification and the independent FP32 comparison. See the [compiler guide](compiler.md) for partitioning and scheduling.
