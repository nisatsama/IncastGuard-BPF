# Phase 1 Network Testbed Architecture (`docs/topology.md`)

This document specifies the isolated, reproducible Linux network-namespace testbed constructed in Phase 1 of **IncastGuard-BPF**. No C workload generators, eBPF programs, or custom congestion controllers are included in this milestone.

---

## 1. Topology Architecture

The testbed uses an **L3-routed N-to-1 Top-of-Rack (ToR)** topology isolated inside Linux network namespaces. L3 routing (`net.ipv4.ip_forward=1` strictly inside `ig-tor`) avoids bridge STP/FDB/ARP-flood overhead and `br_netfilter` side effects while keeping every sender link on an unambiguous `/30` subnet.

```text
  ig-sender-1  (10.200.1.2/30)  [ig-s1-eth0]  <---veth--->  [ig-t-s1]  (10.200.1.1/30)  \
  ig-sender-2  (10.200.2.2/30)  [ig-s2-eth0]  <---veth--->  [ig-t-s2]  (10.200.2.1/30)   \
       ...                                                                                >==>  ig-tor (ip_forward=1)
  ig-sender-N  (10.200.N.2/30)  [ig-sN-eth0]  <---veth--->  [ig-t-sN]  (10.200.N.1/30)  /            |
                                                                                              [ig-tor-agg] (10.201.0.1/30)
                                                                                              Root  1:     HTB (classful, default 10)
                                                                                              Class 1:10   HTB (rate == ceil, default 200 Mbps, burst/cburst 15 KB)
                                                                                              Leaf  10:    RED + ECN (parent 1:10, shallow queue & CE marking)
                                                                                                     |  (veth)
                                                                                              [ig-agg-tor] (10.201.0.2/30)
                                                                                              Root  1:     netem (reverse-path delay, default 1.0 ms)
                                                                                                     |
                                                                                                  ig-agg (Receiver / Aggregator)
```

---

## 2. Namespace and Interface Naming (`ig-` Prefix)

All project-created resources use the mandatory `ig-` prefix and satisfy Linux's 15-character `IFNAMSIZ` interface-name limit up to `N = 250`:

| Resource | Name Pattern | Max Length (`N=250`) | Purpose |
| :--- | :--- | :--- | :--- |
| Sender namespaces | `ig-sender-1` .. `ig-sender-N` | 13 chars | Isolated traffic senders (supports $N \in \{4, 8, 16, 32\}$ up to 250) |
| ToR switch namespace | `ig-tor` | 6 chars | L3 router hosting the shallow-buffered bottleneck egress |
| Aggregator namespace | `ig-agg` | 6 chars | Receiver hosting reverse-path `netem` delay and future Phase 2 sink |
| Sender-side `veth` | `ig-s<i>-eth0` | 12 chars ($\le 15$) | Sender egress (holds `default` or `sch_fq` qdisc) |
| ToR-side ingress `veth` | `ig-t-s<i>` | 9 chars ($\le 15$) | Per-sender switch ingress port |
| Bottleneck egress `veth` | `ig-tor-agg` | 10 chars ($\le 15$) | Bottleneck link (`HTB 1:` $\rightarrow$ `class 1:10` $\rightarrow$ `RED 10:` + ECN) |
| Aggregator-side `veth` | `ig-agg-tor` | 10 chars ($\le 15$) | Receiver NIC (reverse-path `netem` propagation delay) |

---

## 3. IP Addressing & Routing Plan

All addresses stay inside private RFC 1918 space (`10.200.0.0/16` and `10.201.0.0/30`), strictly scoped inside `ig-` namespaces. Zero routes are added to the host namespace.

| Link | Subnet | ToR Interface IP | Peer Interface IP | Routing Rule |
| :--- | :--- | :--- | :--- | :--- |
| `ig-sender-<i>` $\leftrightarrow$ `ig-tor` | `10.200.<i>.0/30` | `10.200.<i>.1/30` | `10.200.<i>.2/30` | In `ig-sender-<i>`: `default via 10.200.<i>.1` |
| `ig-tor` $\leftrightarrow$ `ig-agg` | `10.201.0.0/30` | `10.201.0.1/30` | `10.201.0.2/30` | In `ig-agg`: `10.200.0.0/16 via 10.201.0.1` |

---

## 4. Bottleneck Hierarchy, Queue & Delay Placement

### Why Classful `HTB -> RED` (and Why `TBF -> RED` Was Removed)

Linux `sch_tbf` is a **classless** qdisc without a real class hierarchy (`tc class show` exposes no rate-limited classes; although `net/sched/sch_tbf.c` exposes an internal single-slot `tbf_class_ops` graft hook `1:1`, TBF mixes hidden `limit`/`latency`/`max_size` interactions and obscures class-level `overlimits` accounting). Using classful **HTB** eliminates that ambiguity:

- **Root Qdisc (`ig-tor` / `ig-tor-agg`, handle `1:`):**
  - `tc qdisc replace dev ig-tor-agg root handle 1: htb default 10`
  - Unclassified packets enter default class `1:10`.
- **Rate-Limited Class (`ig-tor` / `ig-tor-agg`, parent `1:`, classid `1:10`):**
  - `tc class replace dev ig-tor-agg parent 1: classid 1:10 htb rate <RATE_MBIT>mbit ceil <RATE_MBIT>mbit burst <HTB_BURST> cburst <HTB_BURST>`
  - Defaults: `rate = ceil = 200mbit`, `burst = cburst = 15000` bytes (~10 MTU; must be $\ge 1600$ bytes to pass a full 1500 B frame cleanly while keeping initial token-bucket transient spikes small).
  - Setting `rate == ceil` disables borrowing so `1:10` acts as a strict bottleneck shaper with inspectable `sent`, `dropped`, and `overlimits` counters via `tc -s class show dev ig-tor-agg`.
- **Shallow Queue & ECN Leaf Qdisc (`ig-tor` / `ig-tor-agg`, parent `1:10`, handle `10:`):**
  - `tc qdisc replace dev ig-tor-agg parent 1:10 handle 10: red limit <QUEUE_LIMIT> min <RED_MIN> max <RED_MAX> avpkt 1500 burst <RED_BURST> bandwidth <RATE_MBIT>mbit probability <RED_PROB> ecn`
  - Defaults: `limit=150000` B (~100 MTU), `min=30000` B (~20 MTU), `max=45000` B (~30 MTU), `avpkt=1500` B, `probability=1.0`, `ecn` enabled when `--ecn != 0`.
  - `RED_BURST` defaults to `auto`, computed via `floor((2*min + max)/(3*avpkt)) + 1` (minimum 2) to satisfy `iproute2` EWMA validation; can be explicitly overridden via `--red-burst` for calibration.
- **Propagation Delay Placement (`ig-agg` / `ig-agg-tor`, handle `1:`):**
  - `tc qdisc replace dev ig-agg-tor root handle 1: netem delay <RTT_MS>ms limit 10000` (default `1.0ms`) is placed on the **reverse (ACK) path** (`ig-agg-tor` egress).
  - **Why reverse-path placement:**
    1. Keeps `ig-s<i>-eth0` free to hold classless `sch_fq` (required for BBR, `DCTCP + sch_fq` ablation, and Phase 5).
    2. Prevents `netem` from interfering with the forward `HTB -> RED` bottleneck queue on `ig-tor-agg`.
    3. Uses a single `netem` qdisc instead of $N+1$ instances, lowering `hrtimer` overhead at $N=32$ while yielding uniform base RTT across all senders.
- **Offload Control (`ethtool`):**
  - By default, `setup_topology.sh` disables `tso`, `gso`, and `gro` on all `ig-` `veth` interfaces when `ethtool` is installed so 64 KiB super-packets do not bypass shallow byte-level RED thresholds. Pass `--keep-offloads` only when intentionally studying offload artifacts.

---

## 5. Five-Stage Observable ECN Verification

`setup_topology.sh` sets `net.ipv4.tcp_ecn` **only** inside `ig-sender-1..N` and `ig-agg` (default `--ecn 1`).

**Observable verification rule:** Never assume ECN works merely because `sysctl` and `tc qdisc replace ... red ... ecn` returned exit 0, and never trust stale cumulative counters. `validate_topology.sh` snapshots before/after counters around a **barrier-synchronized parallel TCP burst** (default `--burst-bytes 2097152` = 2 MiB per sender, i.e., 8 MiB aggregate across $N=4$) and verifies **five distinct stages**:

1. **ECN Stage 1 — TCP transfer completeness:** Every sender connects to `ig-agg` and transfers the exact configured byte count with zero errors.
2. **ECN Stage 2 — Live TCP ECN negotiation:** `ss -ti` captured mid-burst on active sockets reports the `ecn` flag (confirming SYN/SYN-ACK ECN capability exchange, not just sysctl state).
3. **ECN Stage 3 — Bottleneck HTB/RED congestion:** `RED 10:` `sent` bytes delta covers the payload and `HTB class 1:10` `overlimits` delta is strictly positive (`> 0`), proving packets queued behind the rate limiter.
4. **ECN Stage 4 — Bottleneck RED CE marking:** `tc -s qdisc show dev ig-tor-agg` `RED 10:` `marked` delta is strictly positive (`> 0`).
5. **ECN Stage 5 — Receiver observation of CE-marked packets:** `ig-agg` `/proc/net/netstat` (`TcpExt: TCPECNSeen`) delta is strictly positive (`> 0`), confirming CE codepoints arrived intact at the receiver TCP stack (and `ss -ti` `ecnseen` is logged).

---

## 6. Ubuntu 24.04 Native Validation Procedure (9-Point Checklist)

All commands modifying namespaces, interfaces, or `tc` qdiscs require **`sudo`**.

### Step 1 — Setup Topology ($N=4$, 200 Mbps, 1.0 ms RTT, ECN enabled, `sch_fq` on senders)
```bash
sudo ./scripts/topology/setup_topology.sh \
  --fan-in 4 \
  --rate-mbit 200 \
  --rtt-ms 1.0 \
  --queue-limit 150000 \
  --red-min 30000 \
  --red-max 45000 \
  --red-prob 1.0 \
  --htb-burst 15000 \
  --sender-qdisc fq \
  --ecn 1
```

### Step 2 — Inspect Active Hierarchy, Classes, Qdiscs & Sysctls
```bash
sudo ./scripts/topology/inspect_topology.sh
```
Verify the output explicitly shows:
- `qdisc htb 1: root ... default 0x10` (or `default 10`) on `ig-tor/ig-tor-agg`
- `class htb 1:10 root leaf 10: ... rate 200Mbit ceil 200Mbit burst 15000b cburst 15000b`
- `qdisc red 10: parent 1:10 ... ecn`
- `qdisc netem 1: root ... delay 1ms` on `ig-agg/ig-agg-tor`
- `tcp_ecn: 1` on `ig-sender-1..4` and `ig-agg`

### Step 3 — Run Full Phase 1 Validation (Reachability, Return Path, Offloads, 5-Stage ECN)
```bash
sudo ./scripts/topology/validate_topology.sh \
  --fan-in 4 \
  --expect-ecn 1 \
  --expect-sender-qdisc fq \
  --burst-bytes 2097152
```
This checks:
- All sender namespaces (`ig-sender-1..4`) reach `ig-agg` (`10.201.0.2`),
- Return routing (`ig-agg` $\rightarrow$ `ig-sender-1` `10.200.1.2`),
- Valid `HTB 1:` $\rightarrow$ `class 1:10` $\rightarrow$ `RED 10:` + `ecn` + reverse `netem` + sender `fq`,
- Offload state via `ethtool -k` on `ig-tor-agg`, `ig-agg-tor`, and `ig-s1-eth0`,
- All 5 ECN stages (`Stage 1` through `Stage 5`) with non-zero before/after deltas.

### Step 4 — Verify Bandwidth Enforcement, RTT/Delay & HTB Burst Behavior (`ping` + `iperf3`)
```bash
sudo ./scripts/topology/verify_bottleneck.sh \
  --expected-rate-mbit 200 \
  --expected-rtt-ms 1.0 \
  --duration 5 \
  --parallel 1 \
  --ping-count 20
```
`verify_bottleneck.sh` reports:
1. Direct hop `ping` (`ig-sender-1` $\rightarrow$ `ig-tor`, no `netem`) vs. end-to-end `ping` (`ig-sender-1` $\rightarrow$ `ig-agg`, reverse `netem`), checking added RTT and printing `min/avg/max/mdev` jitter honestly.
2. Per-second `iperf3` TCP goodput intervals, separating interval 1 from steady-state intervals `2..N` so any initial HTB token-bucket burst spike is visible rather than hidden in the average.
3. Before/after `HTB class 1:10` `overlimits` and `RED 10:` `marked`/`dropped` counters.

### Step 5 — Run Automated Unit & Native Linux Integration Tests
```bash
# Pure unit tests (no sudo required; includes TBF->RED regression guard)
python3 -m unittest discover -s tests/unit -v

# Live integration tests (requires sudo; runs full HTB+RED+5-stage-ECN test on Ubuntu 24.04)
sudo python3 -m unittest discover -s tests/integration -v
```

### Step 6 — Safe Cleanup & Zero-Leftover Verification
```bash
sudo ./scripts/topology/cleanup_topology.sh

# Confirm zero project-created namespaces or host links remain
ip netns list | grep -E '^ig-' || echo "OK: 0 ig- namespaces remaining"
ip link show | grep -E 'ig-' || echo "OK: 0 ig- host links remaining"
```

---

## 7. Known Limitations

1. **Reverse-path `netem` placement:** All propagation delay is placed on `ig-agg-tor` (reverse ACK path). Forward data segments experience queueing/serialization delay at `ig-tor-agg` without forward propagation delay; TCP RTT remains `RTT_prop + d_queue`, and this asymmetry must be documented alongside Phase 6–7 plots.
2. **HTB burst transient distortion:** Even with `rate == ceil` and a tight `burst = cburst = 15000` B, HTB permits an initial token-bucket burst equal to `burst` bytes after idle periods, which can slightly elevate first-interval `iperf3` throughput or absorb very small sub-15 KB RPC bursts. `verify_bottleneck.sh` exposes interval-1 vs. steady-state rates explicitly.
3. **RED EWMA (`qavg`) vs. instantaneous hardware ECN marking:** Linux `sch_red` computes an exponentially weighted moving average queue length controlled by `burst` (which sets `Wlog`). If a burst is too short or `RED_BURST` is too large relative to the burst duration, `qavg` may not reach `min` even when instantaneous queue occupancy exceeds `min`. Phase 1 uses synchronized multi-megabyte probes (`--burst-bytes 2097152`) and exposes `--red-burst` so EWMA responsiveness can be calibrated explicitly before Phase 3 baselines.
4. **Single-host VM jitter & softirq contention:** Under $N=32$ synchronized senders on a single VM, hypervisor timer jitter and softirq budget sharing can perturb sub-millisecond `netem` and `sch_fq` timing (see `docs/environment.md` Section 8).
5. **Cloud gVisor incompatibility:** In gVisor sandboxes, `tc`, `/proc/sys/net/ipv4/tcp_ecn`, and multi-hop L3 forwarding are unsupported; default `setup_topology.sh`, `validate_topology.sh`, and `verify_bottleneck.sh` intentionally fail loudly (and roll back on setup failure) rather than fabricating native Linux results.
