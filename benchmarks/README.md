# OpenNPU ZCU102 Pareto Benchmark & Leaderboard

An open benchmark tracking the **performance, energy efficiency, resource footprint, and architectural generality Pareto frontier** for FPGA neural network accelerators on Xilinx ZCU102 (`XCZU9EG`) and comparable edge FPGAs.

## Evidence Tiers

| Tier | Requirement | What It Proves |
| :---: | :--- | :--- |
| **Tier-1** | Public open-source RTL/compiler + 1-command reproduction + verified board receipt JSON (`SHA-256`) | Full end-to-end third-party reproducibility on physical silicon |
| **Tier-2** | SHA-256-bound board receipt JSON and a cycle calculation | Consistency of reported metrics for the declared scope |
| **Tier-3** | Reproducible prebuilt demo or independent third-party measurement log | Demonstrated execution without full source release |
| **Tier-4** | Published literature reference with citation | Historical SOTA comparison anchor (distinct from directly audited receipts) |

The verifier checks the receipt SHA-256, recomputes latency and throughput from receipt cycles and the submitted clock, and derives efficiency from reported power. The submitter supplies board watts and resource counts. Public receipt copies identify redacted metadata in `sanitization_note`. Measurements and firmware and output digests are unchanged. Frontier comparisons group entries by family, unit and scope.

## How to Submit Your Design (3 Steps)

1. **Create your submission JSON** under `benchmarks/submissions/<your_id>.json` (or use the interactive **Submit Your Design** generator in [the live leaderboard](https://openasic-org.github.io/OpenNPU/)).
2. **Attach your raw board receipt** under `benchmarks/receipts/` (for Tier-1/2) and run the verifier locally. Substitute your file for the included example.
   ```bash
   python3 benchmarks/verify_submission.py benchmarks/submissions/opennpu-v1-zcu102-resnet18.json
   python3 benchmarks/build_leaderboard.py
   ```
3. **Open a Pull Request** — GitHub CI automatically runs `verify_submission.py` and `build_leaderboard.py --check`.

See [`LEADERBOARD.md`](LEADERBOARD.md) for the current verified rankings.
