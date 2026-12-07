# System Architecture and Repository Design

## 1. Standardized Directory Layout

All eBPF kernel-side C programs and shared headers are standardized under **`src/bpf/`**.

```text
IncastGuard-BPF/
├── docs/
│   ├── research-question.md      # Hypothesis, baselines, falsification criteria
│   ├── design.md                 # Architecture, directory layout, phase gating
│   ├── environment.md            # Ubuntu 24.04 VM setup, kernel/BTF/qdisc checks
│   ├── experiment-protocol.md    # Planned (Phase 2/6): trial matrix, randomization, seeds
│   ├── metrics.md                # Planned (Phase 2): metric sources, units, limitations
│   └── report/                   # Planned (Phase 7): final analysis & plots
├── scripts/
│   ├── setup/                    # Environment & kernel audit scripts
│   ├── topology/                 # Planned (Phase 1): ig- netns/veth/tc setup & cleanup
│   ├── experiments/              # Planned (Phase 3/6): automated multi-trial runners
│   └── analysis/                 # Planned (Phase 2/7): ECDF & CI analysis scripts
├── src/
│   ├── bpf/                      # Standardized eBPF C programs & shared headers (Phases 4–5)
│   ├── workload/                 # Planned (Phase 2): C epoll partition-aggregate generator
│   └── telemetry/                # Planned (Phase 4): userspace ring-buffer reader
├── tests/
│   ├── unit/                     # Pure logic, parser, and script classification tests
│   ├── integration/              # Planned (Phases 1–5): netns, tc, socket, BPF load tests
│   └── smoke/                    # Planned (Phases 1–2): teardown & minimal traffic smoke tests
├── configs/                      # Planned (Phase 1+): YAML/JSON experiment specs
├── data/
│   ├── raw/                      # Ignored raw run logs (manifests + per-flow records)
│   └── processed/                # Aggregated summaries
└── results/                      # Generated figures and report tables
```

## 2. Planned Emulated Topology (Phase 1)

All kernel networking resources created by the testbed will use an explicit `ig-` prefix so teardown never touches host-default routes, qdiscs, or interfaces:

- **Sender namespaces:** `ig-sender-1` .. `ig-sender-N` ($N \in \{4, 8, 16, 32\}$), each attached via a `veth` pair to the ToR namespace. Sender egress qdisc is either default or `sch_fq` depending on the baseline.
- **Top-of-Rack switch namespace:** `ig-tor`, routing sender links onto a single bottleneck egress link `ig-tor-agg` toward the aggregator.
  - Bottleneck shaping (classful `htb` root `1:` $\rightarrow$ rate-limited class `1:10` with `rate == ceil` targeting ~200 Mbps, validated empirically on the VM).
  - Shallow queue & ECN marking (`red` leaf `10:` attached to `parent 1:10` with `ecn` and explicit byte thresholds).
  - Propagation delay (`netem` on reverse path `ig-agg-tor`, initially targeting ~1 ms RTT with exact placement documented and validated experimentally in Phase 1).
- **Aggregator namespace:** `ig-agg`, hosting the C `epoll` partition-aggregate RPC receiver and mixed background-flow sink.

## 3. Planned eBPF Architecture (`src/bpf/`) — Not Yet Implemented

To enforce strict phase gating, **no eBPF telemetry or congestion-control programs exist in Phase 0**:

- **Phase 4 (`src/bpf/` telemetry):** Minimal verified tracepoint/sock_ops instrumentation exporting RTT, ECN, and retransmission events via BPF ring buffer, validated for overhead and parity against `/proc/net/snmp` and `TCP_INFO`.
- **Phase 5 (`src/bpf/` controller):** Custom DCTCP-derived `BPF_PROG_TYPE_STRUCT_OPS` (`tcp_congestion_ops`) program implemented **only after**:
  1. The Ubuntu 24.04 VM kernel's `tcp_dctcp.c` and `net/ipv4/bpf_tcp_ca.c` have been inspected directly.
  2. Exact `tcp_congestion_ops` callbacks, RTT signal availability (`pkts_acked` / `in_ack_event` / `cong_control`), and `sk_pacing_rate` / `sk_pacing_status` writability are confirmed against the target kernel BTF.
  3. A minimal test `struct_ops` program passes the kernel verifier and loads/unloads cleanly on the target VM.

## 4. Safety and Isolation Guarantees

- Never modify host-wide routing tables, firewall rules, or default NIC qdiscs.
- Every setup script must include idempotent teardown capable of recovering after partial setup failure, scoped strictly to `ig-` prefixed namespaces and links.
- Hardware/software offloads (`tso`, `gso`, `gro`) on `ig-` `veth` pairs will be explicitly inspected and recorded in every run manifest.
