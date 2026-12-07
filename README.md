# IncastGuard-BPF

**Regime-Aware Evaluation and Delay-Augmented eBPF Congestion Control for Data-Center Incast in Linux**

IncastGuard-BPF is a controlled, reproducible Linux networking research testbed investigating whether augmenting ECN-based proportional congestion control (DCTCP) with bounded instantaneous RTT-target pacing via Linux eBPF `BPF_PROG_TYPE_STRUCT_OPS` (`tcp_congestion_ops`) improves tail latency (**p99 FCT**), packet drops, and throughput under synchronized N-to-1 partition-aggregate incast ($N \in \{4, 8, 16, 32\}$) with mixed background traffic.

> **Current Phase:** Phase 1 — Isolated Linux Network Testbed Construction (Phase 0 approved).
> No C workload generator, eBPF program, or custom congestion controller has been implemented yet, and `tcp_congestion_ops` support remains unverified (`struct_ops_load_verified: false`) until tested on the target Ubuntu 24.04 VM.

## Repository Structure

```text
IncastGuard-BPF/
├── README.md
├── .gitignore
├── docs/
│   ├── research-question.md     # Research question, baselines, and falsification criteria
│   ├── design.md                # Standardized architecture (src/bpf/) and phase boundaries
│   ├── environment.md           # Target Ubuntu 24.04 VM requirements, BTF/qdisc checks, VM limits
│   └── topology.md              # Phase 1 L3 ToR namespace topology, qdisc/ECN & cleanup guide
├── scripts/
│   ├── setup/
│   │   └── check_environment.sh # Read-only Phase 0 environment audit (human + JSON)
│   └── topology/
│       ├── common.sh            # ig- naming, IFNAMSIZ checks, IP plan, parameter validation
│       ├── setup_topology.sh    # Idempotent, failure-safe N-to-1 HTB -> RED/ECN setup
│       ├── inspect_topology.sh  # Read-only topology, HTB class, and qdisc state inspector
│       ├── validate_topology.sh # Reachability, return path, HTB+RED, and 5-stage ECN validator
│       ├── verify_bottleneck.sh # Reproducible ping RTT/delay & iperf3 rate/burst verifier
│       └── cleanup_topology.sh  # Safe, ig- prefixed teardown (incl. partial-failure orphans)
├── src/
│   ├── bpf/                     # Standardized location for eBPF C programs (Phases 4–5, empty)
│   ├── workload/                # Planned (Phase 2): C epoll RPC generator
│   └── telemetry/               # Planned (Phase 4): userspace ring-buffer collector
├── tests/
│   ├── unit/
│   │   ├── test_check_environment.py
│   │   └── test_topology_config.py
│   └── integration/
│       └── test_topology_lifecycle.py
├── configs/                     # Planned (Phase 2+): experiment matrices and manifests
├── data/                        # Planned: raw and processed outputs (raw ignored by Git)
└── results/                     # Planned: generated plots and summary tables
```

*(Note: Root Vite/React files `package.json`, `index.html`, `vite.config.ts`, `tsconfig.json`, and `src/*.tsx` support the optional interactive research workbench preview in browser-hosted workspaces and are decoupled from the native Linux C/eBPF testbed.)*

## Verification Commands

```bash
# Phase 0 read-only environment audit (run on target Ubuntu 24.04 VM)
./scripts/setup/check_environment.sh --json

# Unit tests (no sudo required)
python3 -m unittest discover -s tests/unit -v

# Phase 1 live topology integration tests (requires sudo; full tc/ECN tests run on Ubuntu 24.04)
sudo python3 -m unittest discover -s tests/integration -v
```

See [`docs/environment.md`](docs/environment.md) for Ubuntu 24.04 VM prerequisites and [`docs/topology.md`](docs/topology.md) for Phase 1 topology setup, observable ECN validation, and cleanup instructions.
