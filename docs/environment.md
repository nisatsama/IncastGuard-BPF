# Target Environment & Feasibility Specification

## 1. Current Workspace Audit vs. Target Execution Environment

### Audited Development Container (Unsuitable for Experiments)

Direct probes in the current workspace container verified:

- **Kernel:** `Linux 4.19.0-gvisor x86_64` (gVisor userspace kernel sandbox, Debian 12 userspace).
- **Working:** `gcc 12.2.0`, `make`, `ip netns`, `veth`, `python3 3.11.2`, `git 2.34.1`.
- **Blocked by gVisor:**
  - `syscall(SYS_bpf, BPF_MAP_CREATE)` fails with `EINVAL`; `/sys/fs/bpf` and `/sys/kernel/btf/vmlinux` do not exist.
  - `tc qdisc show` and `tc qdisc add` (`netem`, `tbf`) fail with `RTNETLINK answers: Operation not supported`.
  - `/proc/sys/net/ipv4/tcp_available_congestion_control` exposes only `reno` (no `cubic`, `bbr`, or `dctcp`).
  - `/proc/sys/net/ipv4/tcp_ecn` and `/proc/softirqs` do not exist.
- **Missing toolchain packages in container:** `clang`, `llvm-strip`, `bpftool`, `libbpf-dev`, `pkg-config`, `ethtool`, `linux-headers`, and Python analysis libraries (`numpy`, `scipy`, `matplotlib`, `pyyaml`, `pytest`).

### Approved Target Execution Environment

All privileged networking, qdisc validation, stock baseline measurements, eBPF telemetry, and `tcp_congestion_ops` verification will execute on a dedicated **Ubuntu 24.04 LTS (Noble Numbat) virtual machine** with root (`sudo`) access.

VM resource recommendations for $N \le 32$ sender namespaces:

- **Minimum:** 4 vCPUs, 4 GB RAM
- **Recommended:** 4–8 vCPUs, 8 GB RAM (avoid oversubscribing host physical cores during campaigns)
- **Recommended disk:** 30–40 GB (accommodates Ubuntu 24.04, kernel headers/source, eBPF toolchain, and raw experiment traces)
- **Kernel:** Stock Ubuntu 24.04 Linux kernel (6.8 GA or newer HWE kernel, `x86_64` or `arm64`)

---

## 2. Required Kernel Configuration

Verify the target Ubuntu 24.04 kernel configuration via `/boot/config-$(uname -r)` (or `/proc/config.gz` if enabled).

### Core eBPF, BTF & `struct_ops`
- `CONFIG_BPF=y`
- `CONFIG_BPF_SYSCALL=y`
- `CONFIG_BPF_JIT=y`
- `CONFIG_DEBUG_INFO_BTF=y` (required to expose `/sys/kernel/btf/vmlinux` and CO-RE / `struct_ops` type resolution)
- `CONFIG_NET=y` and `CONFIG_INET=y` (BPF TCP congestion control `bpf_tcp_ca` is built into Linux $\ge$ 5.6 when `CONFIG_BPF_SYSCALL=y` and `CONFIG_DEBUG_INFO_BTF=y`)
- `CONFIG_FTRACE=y` / `CONFIG_BPF_EVENTS=y` (for Phase 4 tracepoint telemetry)

### Network Namespaces & Virtual Links
- `CONFIG_NET_NS=y`
- `CONFIG_VETH=y`
- `CONFIG_BRIDGE=y` or `CONFIG_BRIDGE=m` (if L2 ToR bridging is used in `ig-tor`)

### TCP Congestion Control
- `CONFIG_TCP_CONG_ADVANCED=y`
- `CONFIG_TCP_CONG_CUBIC=y` (or `=m`)
- `CONFIG_TCP_CONG_BBR=m` (or `=y`)
- `CONFIG_TCP_CONG_DCTCP=m` (or `=y`)

### Traffic Control (`tc`) Qdiscs
- `CONFIG_NET_SCHED=y`
- `CONFIG_NET_SCH_FQ=m` (or `=y`) — Fair Queueing pacing (required for BBR, `DCTCP + sch_fq` ablation, and Phase 5)
- `CONFIG_NET_SCH_HTB=m` (or `=y`) — Hierarchical Token Bucket classful bottleneck rate shaping (`HTB 1:` $\rightarrow$ `class 1:10` $\rightarrow$ `RED 10:`)
- `CONFIG_NET_SCH_RED=m` (or `=y`) — Random Early Detection with ECN marking (leaf attached to `HTB 1:10`)
- `CONFIG_NET_SCH_NETEM=m` (or `=y`) — Propagation delay emulation (reverse path on `ig-agg-tor`)

---

## 3. BTF Verification & Pre-Phase-5 Kernel Inspection

> **Research Integrity Rule:** Do **not** assume or claim that `BPF_PROG_TYPE_STRUCT_OPS` (`tcp_congestion_ops`) or pacing-rate writes work on the target VM merely because kernel config flags are present. Support is only confirmed after inspecting the target kernel's BTF + source and loading a real minimal `struct_ops` test program on that kernel.

On the Ubuntu 24.04 VM, verify BTF availability and inspect the exact `tcp_congestion_ops` and `tcp_sock` definitions:

```bash
# 1. Confirm vmlinux BTF is readable
ls -lh /sys/kernel/btf/vmlinux

# 2. Confirm bpffs mount (mount if needed only on dedicated VM)
mount | grep -E 'type bpf' || echo "bpffs not mounted"

# 3. Dump exact struct tcp_congestion_ops from the running kernel BTF
bpftool btf dump file /sys/kernel/btf/vmlinux format c | \
  awk '/^struct tcp_congestion_ops \{/,/^\};/'

# 4. Check tcp_sock / sock fields relevant to RTT, ECN, and pacing
bpftool btf dump file /sys/kernel/btf/vmlinux format c | \
  grep -nE 'srtt_us|rtt_min|sk_pacing_rate|sk_pacing_status|ecn_flags|delivered_ce' | head -n 40

# 5. Check kernel BPF feature probe (requires sudo)
sudo bpftool feature probe kernel | grep -iE 'struct_ops|ringbuf|tcp'
```

Before Phase 5, also install/fetch the matching Ubuntu kernel source (`apt-get source linux-image-unsigned-$(uname -r)` or the matching kernel tag) and inspect:
- `net/ipv4/tcp_dctcp.c` (alpha EWMA update, CE state machine, cwnd reduction, `DCTCP_ALPHA_MAX`)
- `net/ipv4/bpf_tcp_ca.c` (exact verifier rules, writable `struct sock`/`struct tcp_sock` fields, allowed kfuncs/helpers, and `TCP_CONG_NEEDS_ECN` handling)

---

## 4. Required TCP Congestion-Control Algorithms

On Ubuntu 24.04, `cubic` is typically built-in while `bbr` and `dctcp` are loadable modules (`tcp_bbr`, `tcp_dctcp`).

Inspect and load modules on the target VM:

```bash
# Inspect currently registered algorithms
sysctl net.ipv4.tcp_available_congestion_control
sysctl net.ipv4.tcp_allowed_congestion_control
sysctl net.ipv4.tcp_ecn

# Load required modules (privileged, safe—does not change host default CC)
sudo modprobe tcp_bbr
sudo modprobe tcp_dctcp

# Confirm cubic, bbr, and dctcp now appear
sysctl net.ipv4.tcp_available_congestion_control
```

Keep the host's default `net.ipv4.tcp_congestion_control` unchanged; set per-namespace sysctls or per-socket `setsockopt(TCP_CONGESTION)` exclusively inside `ig-` testbed namespaces.

---

## 5. Required Traffic-Control Qdiscs

Verify qdisc modules exist and can be loaded on the Ubuntu 24.04 VM:

```bash
for mod in sch_fq sch_htb sch_red sch_netem; do
  modinfo "$mod" >/dev/null 2>&1 && echo "$mod: AVAILABLE" || echo "$mod: MISSING"
done

# Confirm tc netlink query works (read-only)
tc -V
tc qdisc show
```

**Offload Verification Requirement:** On Linux `veth` pairs, Generic Segmentation Offload (`gso`), TCP Segmentation Offload (`tso`), and Generic Receive Offload (`gro`) can pass multi-MTU super-packets (up to 64 KiB) into `tc`, skewing shallow-buffer RED/ECN marking thresholds. In Phase 1, `ethtool -k <iface>` must be recorded and offload disabling (`ethtool -K <iface> tso off gso off gro off`) validated inside the `ig-` namespaces.

---

## 6. eBPF & Testbed Toolchain Requirements (Ubuntu 24.04)

Install required packages on the Ubuntu 24.04 VM:

```bash
sudo apt-get update
sudo apt-get install -y \
  build-essential \
  gcc \
  make \
  clang \
  llvm \
  pkg-config \
  libbpf-dev \
  libelf-dev \
  zlib1g-dev \
  linux-headers-"$(uname -r)" \
  linux-tools-common \
  linux-tools-"$(uname -r)" \
  iproute2 \
  ethtool \
  iperf3 \
  tcpdump \
  git \
  python3 \
  python3-numpy \
  python3-scipy \
  python3-matplotlib \
  python3-yaml \
  python3-pytest
```

Verify `bpftool` resolves to the running kernel version (Ubuntu ships `bpftool` via `linux-tools-$(uname -r)`):

```bash
bpftool version
clang --version
gcc --version
ip -V
tc -V
```

---

## 7. Exact Environment Verification Commands

Run the repository's strictly read-only audit script on the Ubuntu 24.04 VM and save its JSON output as the Phase 0 evidence record:

```bash
# Human-readable report (read-only; never loads modules or modifies networking)
./scripts/setup/check_environment.sh

# Machine-readable JSON report (for experiment manifests)
./scripts/setup/check_environment.sh --json

# Check kernel config flags directly
grep -E 'CONFIG_(BPF_SYSCALL|BPF_JIT|DEBUG_INFO_BTF|TCP_CONG_(CUBIC|BBR|DCTCP)|NET_SCH_(FQ|HTB|RED|NETEM)|VETH|NET_NS)=' \
  /boot/config-"$(uname -r)" | sort
```

`scripts/setup/check_environment.sh` reports five independent dimensions so capabilities are never conflated:
1. **BTF availability** (`/sys/kernel/btf/vmlinux` readable)
2. **BPF syscall availability** (read-only `BPF_PROG_GET_NEXT_ID` syscall probe distinguishing accessible, privilege-gated `EPERM`, and unsupported `ENOSYS`/`EINVAL`)
3. **TCP congestion-control availability** (`cubic`, `bbr`, `dctcp` loaded in `tcp_available_congestion_control` vs. loadable module via `modinfo` vs. missing)
4. **Qdisc availability** (`tc qdisc show` netlink support plus read-only availability checks for `sch_fq`, `sch_htb`, `sch_red`, `sch_netem`)
5. **Actual `struct_ops` loading** — always reported as `struct_ops_load_verified: false` by the read-only audit; it is never marked verified merely because BTF, the BPF syscall, or `bpftool` exist, and stays `false` until a minimal real `tcp_congestion_ops` program successfully passes the verifier and loads on the target Ubuntu 24.04 kernel.

Exit code contract for `scripts/setup/check_environment.sh`:
- `0`: Native Linux kernel with static Phase 0 checks present (`struct_ops_load_verified` remains `false` until an actual load test runs on the VM).
- `2`: Unsupported kernel or sandbox environment (e.g., gVisor, missing BTF, unsupported BPF syscall, `tc` netlink unsupported).
- `3`: Native Linux kernel detected, but required toolchain packages, qdisc modules, or TCP CC algorithms are missing/not yet loaded.

---

## 8. Known Limitations of Virtualized Networking

Because experiments run in Linux network namespaces inside a single Ubuntu 24.04 VM rather than across physical hosts and a hardware ASIC ToR switch, the following caveats must be measured, bounded, and discussed in Phase 7:

1. **Hypervisor & vCPU Scheduling Jitter:** Host OS preemption introduces tail-latency jitter on sub-millisecond timers, affecting both `netem` (~1 ms RTT accuracy) and `sch_fq` packet pacing intervals. Avoid host CPU oversubscription and log host/VM CPU utilization and steal time (`%st`) during runs.
2. **Timer Granularity & High-Resolution Timers:** Accurate `sch_fq` pacing and `netem` delay require working high-resolution timers (`hrtimer`) and a stable clocksource (check `/sys/devices/system/clocksource/clocksource0/current_clocksource`, preferring `tsc` or `kvm-clock`).
3. **Single-Host Softirq & Lock Contention:** Running 32 synchronized sender namespaces plus `ig-tor` and `ig-agg` on one VM shares kernel softirq (`NET_RX`/`NET_TX`) budget and CPU caches. High `ksoftirqd` CPU usage can cause software drops or artificially inflate FCT; softirq counters (`/proc/softirqs`) must be recorded alongside network metrics.
4. **Rate Scaling vs. Production Data Centers:** Emulating 200 Mbps with ~1 ms RTT yields a Bandwidth-Delay Product (BDP) of ~25 KiB (~17 MSS), which is much smaller in packets than a 10–100 Gbps fabric at 100 µs RTT (~83–833 MSS). Queue thresholds ($K$, buffer limit) and burst sizes must be documented in both bytes and BDP multiples, and findings must not be extrapolated linearly to hardware line rates.
5. **Qdisc Emulation Fidelity:** Software `htb` + `red` + `netem` approximates—but does not replicate bit-for-bit—shared-memory cut-through hardware ToR switch pipelines, per-port buffer sharing, or hardware RED averaging constants. Phase 1 must experimentally verify actual achieved rate, HTB burst transients, RTT distribution, and 5-stage ECN CE marking behavior rather than assuming `tc` parameters work as written.
6. **Virtual Offload Artifacts (`veth`):** Without controlling TSO/GSO/GRO on `veth` interfaces, 64 KiB segments bypass realistic per-MTU queueing and ECN marking. Offload configuration will be verified and recorded for every trial.
