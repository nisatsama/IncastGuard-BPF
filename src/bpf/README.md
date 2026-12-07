# eBPF Kernel Programs (`src/bpf/`)

This is the standardized directory for all IncastGuard-BPF eBPF kernel programs and shared BPF/userspace headers.

## Phase Gating Status

- **Phase 0 (Current):** Intentionally contains no eBPF code.
- **Phase 4 (Planned):** Minimal verified tracepoint/sock_ops ring-buffer telemetry, cross-validated against `/proc/net/snmp` and `TCP_INFO`.
- **Phase 5 (Planned):** DCTCP-derived `BPF_PROG_TYPE_STRUCT_OPS` (`tcp_congestion_ops`) delay-pacing prototype, implemented **only after**:
  1. Target Ubuntu 24.04 kernel BTF and `net/ipv4/tcp_dctcp.c` / `net/ipv4/bpf_tcp_ca.c` have been audited.
  2. Baseline testbed (Phases 1–3, including mandatory `DCTCP + sch_fq` ablation) is reproducible.
  3. A minimal `tcp_congestion_ops` test program successfully passes the verifier and loads/unloads on the target kernel.
