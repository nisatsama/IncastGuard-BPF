export type CapabilityStatus = 'verified' | 'blocked' | 'missing' | 'partial';

export interface CapabilityCheck {
  id: string;
  capability: string;
  status: CapabilityStatus;
  tested: boolean;
  evidence: string;
  targetRequirement: string;
}

export interface MetricDefinition {
  name: string;
  source: string;
  unit: string;
  interval: string;
  limitation: string;
}

export interface BaselineSpec {
  id: string;
  label: string;
  ccAlgo: string;
  qdisc: string;
  ecn: string;
  role: string;
  verificationSteps: string[];
}

export interface PhaseMilestone {
  phase: string;
  title: string;
  status: 'active' | 'queued';
  exitCriteria: string;
  deliverables: string[];
}

export const WORKSPACE_AUDIT_CHECKS: CapabilityCheck[] = [
  {
    id: 'kernel',
    capability: 'Native Linux Kernel & BTF',
    status: 'blocked',
    tested: true,
    evidence: 'uname -a reports Linux 4.19.0-gvisor (userspace sandbox); /sys/kernel/btf/vmlinux and /lib/modules absent.',
    targetRequirement: 'Ubuntu 24.04 LTS VM (kernel >= 6.8) with CONFIG_DEBUG_INFO_BTF=y and CONFIG_BPF_SYSCALL=y.',
  },
  {
    id: 'ebpf-syscall',
    capability: 'eBPF Syscall & struct_ops',
    status: 'blocked',
    tested: true,
    evidence: 'Direct C probe calling syscall(SYS_bpf, BPF_MAP_CREATE) returned -1 (EINVAL); /sys/fs/bpf absent.',
    targetRequirement: 'Ubuntu 24.04 VM where a real minimal tcp_congestion_ops test program passes verifier and loads.',
  },
  {
    id: 'tc-qdisc',
    capability: 'Linux Traffic Control (tc)',
    status: 'blocked',
    tested: true,
    evidence: 'iproute2-6.1.0 installed, but tc qdisc show / add netem / add tbf return RTNETLINK answers: Operation not supported.',
    targetRequirement: 'Kernel support for sch_tbf, sch_red (ECN marking), sch_netem, and sch_fq.',
  },
  {
    id: 'tcp-cc',
    capability: 'TCP Congestion Control & ECN Sysctls',
    status: 'blocked',
    tested: true,
    evidence: 'tcp_available_congestion_control exposes only reno; /proc/sys/net/ipv4/tcp_ecn and /proc/softirqs absent.',
    targetRequirement: 'Modules tcp_cubic, tcp_bbr, tcp_dctcp loaded; net.ipv4.tcp_ecn configurable per namespace.',
  },
  {
    id: 'netns-veth',
    capability: 'Network Namespaces & veth Pairs',
    status: 'verified',
    tested: true,
    evidence: 'ip netns add/del, unshare -n, and ip link add type veth succeeded and cleaned up cleanly.',
    targetRequirement: 'Isolated ig- prefixed sender, ToR switch, and aggregator namespaces with deterministic teardown.',
  },
  {
    id: 'gcc-uapi',
    capability: 'C Compiler & UAPI Headers',
    status: 'verified',
    tested: true,
    evidence: 'gcc 12.2.0, make, libc6-dev 2.36, and linux-libc-dev 6.1.192 (/usr/include/linux/bpf.h) compiled and ran C probes.',
    targetRequirement: 'gcc/clang for C epoll workload generator and libbpf user-space loader.',
  },
  {
    id: 'bpf-toolchain',
    capability: 'clang, bpftool & libbpf-dev',
    status: 'missing',
    tested: true,
    evidence: 'clang, llvm-strip, bpftool, pkg-config, and /usr/include/bpf/libbpf.h not installed (only runtime libbpf1 present).',
    targetRequirement: 'clang, llvm, bpftool (linux-tools), libbpf-dev, and linux-headers-$(uname -r) on Ubuntu 24.04 VM.',
  },
  {
    id: 'git-remote',
    capability: 'Git Repository & GitHub Remote',
    status: 'partial',
    tested: true,
    evidence: 'git 2.34.1 installed and HTTPS reachability works, but .git directory is absent in this container.',
    targetRequirement: 'Create phase0/env-audit from existing main branch on local/VM clone without overwriting GitHub history.',
  },
  {
    id: 'python-stack',
    capability: 'Python Analysis Toolchain',
    status: 'missing',
    tested: true,
    evidence: 'Python 3.11.2 installed; numpy, scipy, matplotlib, pyyaml, and pytest not installed (stdlib unittest works).',
    targetRequirement: 'Reproducible ECDF plotting, confidence intervals, and manifest validation.',
  },
];

export const BASELINE_SPECS: BaselineSpec[] = [
  {
    id: 'cubic',
    label: 'CUBIC',
    ccAlgo: 'cubic',
    qdisc: 'pfifo_fast / fq_codel (no sch_fq pacing)',
    ecn: 'tcp_ecn = 0 (loss-based baseline)',
    role: 'Default Linux TCP reference under shallow-buffer incast.',
    verificationSteps: [
      'Confirm getsockopt(TCP_CONGESTION) == "cubic" on sender sockets.',
      'Capture tc -s qdisc show dev ig-tor-egress before and after run.',
      'Record offload state (TSO/GSO/GRO) via ethtool -k on all veth endpoints.',
    ],
  },
  {
    id: 'bbr',
    label: 'BBR',
    ccAlgo: 'bbr',
    qdisc: 'sch_fq (required for BBR pacing)',
    ecn: 'tcp_ecn = 0',
    role: 'Rate-and-min-RTT pacing baseline (subject to kernel availability).',
    verificationSteps: [
      'Verify tcp_bbr module loads and getsockopt(TCP_CONGESTION) == "bbr".',
      'Verify sch_fq attached on sender egress interfaces.',
      'Log kernel BBR version (v1 vs v2/v3 if patched) in experiment manifest.',
    ],
  },
  {
    id: 'dctcp',
    label: 'DCTCP',
    ccAlgo: 'dctcp',
    qdisc: 'default (no sch_fq pacing)',
    ecn: 'tcp_ecn = 1 + RED/ECN at ToR bottleneck',
    role: 'Stock ECN-proportional congestion control baseline.',
    verificationSteps: [
      'Confirm tcp_dctcp active on sender and receiver namespaces.',
      'Verify ECN negotiation and non-zero RED marked/CE packet counters.',
      'Compare RED ecn_mark counter against TCP TCPExtTCPECNSeen / ECE counters.',
    ],
  },
  {
    id: 'dctcp-fq',
    label: 'DCTCP + sch_fq (Mandatory Ablation)',
    ccAlgo: 'dctcp',
    qdisc: 'sch_fq on sender egress',
    ecn: 'tcp_ecn = 1 + RED/ECN at ToR bottleneck',
    role: 'Mandatory ablation isolating kernel pacing from custom delay logic.',
    verificationSteps: [
      'Identical DCTCP and ToR RED/TBF/netem configuration as stock DCTCP.',
      'Verify sch_fq active on every sender veth interface via tc -s qdisc show.',
      'Used directly in Falsification Criterion 2 (>90% p99 gain check).',
    ],
  },
  {
    id: 'incastguard',
    label: 'IncastGuard-BPF (Phase 5 Prototype)',
    ccAlgo: 'incastguard_dctcp (BPF struct_ops)',
    qdisc: 'sch_fq on sender egress',
    ecn: 'tcp_ecn = 1 + RED/ECN at ToR bottleneck',
    role: 'DCTCP-derived eBPF tcp_congestion_ops augmented with bounded RTT-target pacing and runtime ablation toggle.',
    verificationSteps: [
      'Verify bpftool struct_ops show lists registered tcp_congestion_ops.',
      'Run with delay-pacing toggle disabled to confirm parity with DCTCP + sch_fq.',
      'Confirm clean unload and fallback to stock congestion control on error.',
    ],
  },
];

export const METRIC_DEFINITIONS: MetricDefinition[] = [
  {
    name: 'Flow Completion Time (p50 / p95 / p99)',
    source: 'C epoll workload generator (CLOCK_MONOTONIC)',
    unit: 'ms (stored in ns)',
    interval: 'Per RPC flow',
    limitation: 'Includes userspace epoll wake-up latency; must define exact write-start to last-byte-read timestamps.',
  },
  {
    name: 'Goodput & Background Throughput',
    source: 'Application bytes transferred / flow duration',
    unit: 'Mbps',
    interval: 'Per flow & 100 ms windows',
    limitation: 'Background elephant loss >15% triggers falsification criterion if p99 FCT gain <5%.',
  },
  {
    name: 'Packet Drops & Retransmissions',
    source: 'tc -s qdisc show + /proc/net/snmp + tcp_info',
    unit: 'packets / events',
    interval: 'Pre/post run delta + 10 ms poll',
    limitation: 'Single-host veth drops can reflect softirq backlog if CPU saturates; cross-check with softirq stats.',
  },
  {
    name: 'RTO Events',
    source: 'TCP_INFO / netstat TCPTimeouts / BPF tracepoint',
    unit: 'count',
    interval: 'Per trial (event-driven)',
    limitation: 'Requires verified tracepoint or kernel SNMP counter parity on target native kernel.',
  },
  {
    name: 'ECN Marking / CE Counters',
    source: 'tc -s qdisc (RED marked) + TCP CE/ECE counters',
    unit: 'packets',
    interval: 'Pre/post run delta',
    limitation: 'TSO/GSO super-packets distort byte-level RED marking unless offloads are controlled and documented.',
  },
  {
    name: 'Queue Backlog & CPU / softirq',
    source: 'tc -s qdisc backlog + /proc/stat + /proc/softirqs',
    unit: 'bytes, pkts, % CPU',
    interval: '50-100 ms sampling',
    limitation: 'High sampling frequency adds measurement perturbation; overhead must be bounded and logged.',
  },
];

export const PHASE_MILESTONES: PhaseMilestone[] = [
  {
    phase: 'Phase 0',
    title: 'Environment & Feasibility Audit',
    status: 'active',
    exitCriteria: 'Native Linux target kernel, BTF/struct_ops APIs, tcp_dctcp.c behavior, and blockers documented.',
    deliverables: [
      'Align repo layout, .gitignore, and docs/research-question.md',
      'Executable scripts/setup/check_environment.sh distinguishing unsupported kernels from missing tools',
      'Unit tests for capability classification and native Linux setup guide',
    ],
  },
  {
    phase: 'Phase 1',
    title: 'Minimal Network Topology',
    status: 'queued',
    exitCriteria: 'Verified N-to-1 traffic through bottleneck with confirmed shaping rate, RTT delay, ECN marking, and partial-failure cleanup.',
    deliverables: [
      'Idempotent ig- prefixed netns and veth setup/teardown scripts',
      'Validated ToR bottleneck qdisc stack (TBF + RED/ECN + netem)',
      'Offload inspection (TSO/GSO/GRO) recorded in run manifest',
    ],
  },
  {
    phase: 'Phase 2',
    title: 'Baseline Traffic & Measurement',
    status: 'queued',
    exitCriteria: 'Repeatable synchronized N-to-1 C epoll RPC runs + background traffic with documented raw schema and reproducible ECDF scripts.',
    deliverables: [
      'Nonblocking C epoll partition-aggregate generator',
      'Monotonic-clock FCT definitions validated on simple known cases',
      'Automated JSONL/CSV parser and percentile/ECDF generator',
    ],
  },
  {
    phase: 'Phase 3',
    title: 'Stock Congestion-Control Baselines',
    status: 'queued',
    exitCriteria: 'CUBIC, BBR, DCTCP, and DCTCP + sch_fq verified active per socket with visible failure logs.',
    deliverables: [
      'Automated per-baseline runner with socket CC and qdisc assertions',
      'ECN negotiation and CE marking cross-validation',
      'Mandatory DCTCP + sch_fq ablation baseline results',
    ],
  },
  {
    phase: 'Phase 4',
    title: 'eBPF Observability',
    status: 'queued',
    exitCriteria: 'Minimal ring-buffer eBPF telemetry verified against independent kernel/userspace counters without distorting baselines.',
    deliverables: [
      'Verified tracepoint/sock_ops telemetry for RTT, ECN, and retransmits',
      'Event-loss and CPU overhead benchmark against Phase 3',
    ],
  },
  {
    phase: 'Phase 5',
    title: 'Custom Delay-Pacing Controller',
    status: 'queued',
    exitCriteria: 'DCTCP-derived eBPF tcp_congestion_ops passes verifier, loads/unloads cleanly, and supports runtime ablation toggle.',
    deliverables: [
      'Mathematical specification of bounded RTT-target pacing adjustment',
      'BPF_PROG_TYPE_STRUCT_OPS implementation with fallback to stock CC',
    ],
  },
  {
    phase: 'Phase 6',
    title: 'Experimental Campaign',
    status: 'queued',
    exitCriteria: 'Randomized multi-trial (>=10 reps) sweep over N in {4,8,16,32}, burst intensities, and coexistence/failure regimes.',
    deliverables: [
      'Complete experiment matrix with seeds, timestamps, and explicit exclusion logs',
      'Identification of regimes where the custom controller provides no benefit or loses',
    ],
  },
  {
    phase: 'Phase 7',
    title: 'Analysis & Technical Report',
    status: 'queued',
    exitCriteria: 'ECDFs, confidence intervals, falsification verdicts, single-host limitations, and full reproduction instructions.',
    deliverables: [
      'Reproducible analysis notebook/scripts separating observations from interpretations',
      'Concise technical report including negative and mixed findings',
    ],
  },
];

export const NATIVE_LINUX_AUDIT_SCRIPT = `#!/usr/bin/env bash
# Phase 0 Read-Only Audit for Native Linux Target Host
set -euo pipefail

echo "=== 1. Kernel & Distribution ==="
uname -a
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release || true

echo "=== 2. BTF & eBPF Readiness ==="
ls -lh /sys/kernel/btf/vmlinux 2>&1 || echo "MISSING: /sys/kernel/btf/vmlinux"
mount | grep -E 'type bpf' || echo "NOTE: bpffs not mounted at /sys/fs/bpf"
command -v clang bpftool gcc make tc ip ethtool python3 || true

echo "=== 3. TCP Congestion Control & ECN ==="
cat /proc/sys/net/ipv4/tcp_available_congestion_control
cat /proc/sys/net/ipv4/tcp_ecn
cat /proc/sys/net/core/default_qdisc

echo "=== 4. Verify tcp_congestion_ops in Kernel BTF ==="
if command -v bpftool >/dev/null 2>&1 && [ -r /sys/kernel/btf/vmlinux ]; then
  bpftool btf dump file /sys/kernel/btf/vmlinux format c | \\
    awk '/^struct tcp_congestion_ops \\{/,/^\\};/' | head -n 45
else
  echo "SKIPPED: bpftool or /sys/kernel/btf/vmlinux unavailable"
fi
`;
