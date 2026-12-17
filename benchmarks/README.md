# OpenNPU ZCU102 Pareto Benchmark & Leaderboard

An open, anti-spoofing benchmark tracking the **performance, energy efficiency, resource footprint, and architectural generality Pareto frontier** for FPGA neural network accelerators on Xilinx ZCU102 (`XCZU9EG`) and comparable edge FPGAs.

## Evidence Tiers

| Tier | Requirement | What It Proves |
| :---: | :--- | :--- |
| **Tier-1** | Public open-source RTL/compiler + 1-command reproduction + verified raw board receipt JSON (`SHA-256`) | Full end-to-end third-party reproducibility on physical silicon |
| **Tier-2** | Verified raw board receipt JSON (`SHA-256`) with deterministic cycle/power recomputation | Authentic physical silicon measurement under a declared workload scope |
| **Tier-3** | Reproducible prebuilt demo or independent third-party measurement log | Demonstrated execution without full source release |
| **Tier-4** | Peer-reviewed published literature reference (e.g., FPGA / FCCM / DAC / DATE) | Historical SOTA comparison anchor (distinct from directly audited receipts) |

## How to Submit Your Design (3 Steps)

1. **Create your submission JSON** under `benchmarks/submissions/<your_id>.json` (or use the interactive **Submit Your Design** generator in [`docs/index.html`](../docs/index.html)).
2. **Attach your raw board receipt** under `benchmarks/receipts/` (for Tier-1/2) and run the anti-spoofing verifier locally:
   ```bash
   python3 benchmarks/verify_submission.py benchmarks/submissions/<your_id>.json
   python3 benchmarks/build_leaderboard.py
   ```
3. **Open a Pull Request** — GitHub CI automatically runs `verify_submission.py` and `build_leaderboard.py --check`.

See [`LEADERBOARD.md`](LEADERBOARD.md) for the current verified rankings.
