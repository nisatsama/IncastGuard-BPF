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
                                                                                              Root 1:  TBF (rate shaping, default 200 Mbps)
                                                                                              Child 10: RED + ECN (shallow queue & CE marking)
                                                                                                     |  (veth)
                                                                                              [ig-agg-tor] (10.201.0.2/30)
                                                                                              Root 1:  netem (reverse-path delay, default 1.0 ms)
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
| Bottleneck egress `veth` | `ig-tor-agg` | 10 chars ($\le 15$) | Bottleneck link (`TBF` root + `RED/ECN` child) |
| Aggregator-side `veth` | `ig-agg-tor` | 10 chars ($\le 15$) | Receiver NIC (reverse-path `netem` propagation delay) |

---

## 3. IP Addressing & Routing Plan

All addresses stay inside private RFC 1918 space (`10.200.0.0/16` and `10.201.0.0/30`), strictly scoped inside `ig-` namespaces. Zero routes are added to the host namespace.

| Link | Subnet | ToR Interface IP | Peer Interface IP | Routing Rule |
| :--- | :--- | :--- | :--- | :--- |
| `ig-sender-<i>` $\leftrightarrow$ `ig-tor` | `10.200.<i>.0/30` | `10.200.<i>.1/30` | `10.200.<i>.2/30` | In `ig-sender-<i>`: `default via 10.200.<i>.1` |
| `ig-tor` $\leftrightarrow$ `ig-agg` | `10.201.0.0/30` | `10.201.0.1/30` | `10.201.0.2/30` | In `ig-agg`: `10.200.0.0/16 via 10.201.0.1` |

---

## 4. Bottleneck, Queue & Delay Placement Configuration

- **Bottleneck Rate Shaping (`ig-tor` / `ig-tor-agg`, handle `1:`):**
  - `tbf rate <RATE_MBIT>mbit burst <TBF_BURST> latency 50ms` (default: `200mbit`, burst `16000` bytes).
  - Attaching child `10:` to `parent 1:1` replaces TBF's internal FIFO with the shallow RED queue.
- **Shallow Queue & ECN Marking (`ig-tor` / `ig-tor-agg`, parent `1:1`, handle `10:`):**
  - `red limit <QUEUE_LIMIT> min <RED_MIN> max <RED_MAX> avpkt 1500 burst <RED_BURST> bandwidth <RATE_MBIT>mbit probability <RED_PROB> ecn`
  - Defaults: `limit=150000` B (~100 MTU), `min=30000` B (~20 MTU), `max=45000` B (~30 MTU), `probability=1.0`, `ecn` enabled when `--ecn != 0`.
  - `RED_BURST` is computed automatically via `floor((2*min + max)/(3*avpkt)) + 1` (minimum 2) to satisfy `iproute2` EWMA validation.
- **Propagation Delay Placement (`ig-agg` / `ig-agg-tor`, handle `1:`):**
  - `netem delay <RTT_MS>ms limit 10000` (default: `1.0ms`) is placed on the **reverse (ACK) path** (`ig-agg-tor` egress).
  - **Why reverse-path placement:**
    1. Keeps `ig-s<i>-eth0` free to hold classless `sch_fq` (required for BBR, `DCTCP + sch_fq` ablation, and Phase 5).
    2. Prevents `netem` from sitting above/below `tbf` + `red` on the forward bottleneck queue.
    3. Uses a single `netem` qdisc instead of $N+1$ instances, lowering `hrtimer` overhead at $N=32$ while yielding uniform base RTT across all senders.
- **Offload Control (`ethtool`):**
  - By default, `setup_topology.sh` disables `tso`, `gso`, and `gro` on all `ig-` `veth` interfaces when `ethtool` is installed so 64 KiB super-packets do not bypass shallow byte-level RED thresholds. Pass `--keep-offloads` only when intentionally studying offload artifacts.

---

## 5. ECN Configuration and Observable Verification

- `setup_topology.sh` sets `net.ipv4.tcp_ecn` **only** inside `ig-sender-1..N` and `ig-agg` (default `--ecn 1`, meaning senders request ECN on SYN and receivers accept ECN).
- **Observable verification rule:** Never assume ECN works merely because `sysctl` and `tc qdisc add ... red ... ecn` returned exit 0. `validate_topology.sh` runs an ephemeral parallel TCP burst across `ig-sender-1..N` $\rightarrow$ `ig-agg` and compares before/after deltas of:
  1. `tc -s qdisc show dev ig-tor-agg` (`red` `marked` counter) in `ig-tor`, and
  2. `/proc/net/netstat` (`TcpExt: TCPECNSeen`) in `ig-agg`.
  Both deltas must be strictly positive (`> 0`) for the ECN check to pass.

---

## 6. Setup, Inspection, Validation & Cleanup Commands (Ubuntu 24.04 VM)

All commands modifying namespaces, interfaces, or `tc` qdiscs require **`sudo`**.

### Setup (Example: $N=4$, 200 Mbps, 1 ms RTT, ECN enabled, `sch_fq` on senders)
```bash
sudo ./scripts/topology/setup_topology.sh \
  --fan-in 4 \
  --rate-mbit 200 \
  --rtt-ms 1.0 \
  --queue-limit 150000 \
  --red-min 30000 \
  --red-max 45000 \
  --red-prob 1.0 \
  --sender-qdisc fq \
  --ecn 1
```

### Read-Only Inspection
```bash
sudo ./scripts/topology/inspect_topology.sh
```

Expected output includes `ig-tor`, `ig-agg`, `ig-sender-1..4`, `qdisc tbf 1:`, `qdisc red 10: ... ecn`, `qdisc netem 1: ... delay 1ms`, and `tcp_ecn: 1`.

### Full Validation (Connectivity + Qdiscs + Observable ECN Marking)
```bash
sudo ./scripts/topology/validate_topology.sh \
  --fan-in 4 \
  --expect-ecn 1 \
  --expect-sender-qdisc fq \
  --burst-bytes 262144
```

Expected output ends with:
```text
[PASS] Bottleneck TBF root qdisc active on ig-tor/ig-tor-agg
[PASS] Bottleneck RED child qdisc active on ig-tor/ig-tor-agg
[PASS] RED ECN marking flag configured on ig-tor/ig-tor-agg
[PASS] Observable ECN CE marking confirmed end-to-end (RED marked=..., TCPECNSeen=...)
All executed Phase 1 validation checks passed.
```

### Automated Test Suites
```bash
# Pure unit tests (no sudo required)
python3 -m unittest discover -s tests/unit -v

# Live integration tests (requires sudo; full tc/ECN tests run automatically on Ubuntu 24.04)
sudo python3 -m unittest discover -s tests/integration -v
```

### Safe Cleanup (Idempotent, `ig-` Prefix Scoped Only)
```bash
sudo ./scripts/topology/cleanup_topology.sh
```

---

## 7. Known Limitations

1. **Reverse-path `netem` placement:** All propagation delay is placed on `ig-agg-tor` (reverse ACK path). Forward data segments experience queueing/serialization delay at `ig-tor-agg` without forward propagation delay; TCP RTT remains `RTT_prop + d_queue`, and this placement must be documented alongside Phase 6–7 plots.
2. **Software `tbf` + `red` fidelity:** `sch_red` uses an EWMA average queue estimate (`qavg`) rather than an instantaneous hardware ASIC switch occupancy counter unless carefully tuned (narrow `min`/`max` and validated `burst`). Phase 1 `validate_topology.sh` empirically checks that `marked > 0` actually occurs.
3. **Single-host VM jitter & softirq contention:** Under $N=32$ synchronized senders on a single VM, timer jitter and softirq budget sharing can perturb sub-millisecond `netem` and `sch_fq` timing (see `docs/environment.md` Section 8).
4. **Cloud gVisor incompatibility:** In gVisor sandboxes, `tc` and `/proc/sys/net/ipv4/tcp_ecn` are unsupported; default `setup_topology.sh` intentionally fails loudly and rolls back rather than simulating success.
