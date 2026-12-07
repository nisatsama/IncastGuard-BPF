#!/usr/bin/env bash
# Reproducible Phase 1 bottleneck calibration script (Ubuntu 24.04 VM).
# Uses ping and iperf3 to empirically verify:
#   1. Direct hop RTT (ig-sender-1 -> ig-tor) vs end-to-end RTT (ig-sender-1 -> ig-agg),
#      confirming reverse-path netem delay behavior and reporting jitter/deviations.
#   2. Actual TCP goodput vs configured HTB rate cap, reporting per-second intervals
#      (interval 1 vs steady-state intervals) to expose any HTB burst transient distortion.
#   3. Before/after HTB class 1:10 overlimits and RED 10: marked/dropped counters.
#
# Exit codes:
#   0 - Measurements completed within documented calibration checks
#   1 - Measurement failed or rate/delay outside expected calibration bounds
#   2 - Native Linux tc or iperf3 unavailable (reported explicitly; never fabricated)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

EXPECTED_RATE_MBIT=200
EXPECTED_RTT_MS="1.0"
DURATION_SEC=5
PARALLEL_STREAMS=1
PING_COUNT=20
PING_INTERVAL="0.05"
SKIP_IPERF=0

usage() {
  cat <<'EOF'
Usage: sudo verify_bottleneck.sh [OPTIONS]

Options:
  --expected-rate-mbit R  Configured HTB bottleneck rate in Mbps (default: 200)
  --expected-rtt-ms D     Configured reverse-path netem RTT in ms (default: 1.0)
  --duration SEC          iperf3 test duration in seconds (default: 5)
  --parallel P            Number of iperf3 parallel streams (default: 1)
  --ping-count N          Number of ICMP probes for RTT stats (default: 20)
  --skip-iperf            Run ping RTT & reverse-netem verification only
  -h, --help              Show this help message

Notes:
  Requires root privileges (sudo), active ig- topology, ping, and iperf3.
  Documents deviations honestly rather than hiding VM timer or burst artifacts.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --expected-rate-mbit) EXPECTED_RATE_MBIT="${2:-}"; shift 2 ;;
    --expected-rtt-ms) EXPECTED_RTT_MS="${2:-}"; shift 2 ;;
    --duration) DURATION_SEC="${2:-}"; shift 2 ;;
    --parallel) PARALLEL_STREAMS="${2:-}"; shift 2 ;;
    --ping-count) PING_COUNT="${2:-}"; shift 2 ;;
    --skip-iperf) SKIP_IPERF=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if ! ig_is_positive_int "$EXPECTED_RATE_MBIT"; then
  echo "ERROR: --expected-rate-mbit must be a positive integer (got '$EXPECTED_RATE_MBIT')" >&2
  exit 1
fi
if ! ig_is_nonneg_number "$EXPECTED_RTT_MS"; then
  echo "ERROR: --expected-rtt-ms must be a non-negative number (got '$EXPECTED_RTT_MS')" >&2
  exit 1
fi
if ! ig_is_positive_int "$DURATION_SEC" || [ "$DURATION_SEC" -lt 2 ]; then
  echo "ERROR: --duration must be an integer >= 2 seconds (got '$DURATION_SEC')" >&2
  exit 1
fi
if ! ig_is_positive_int "$PARALLEL_STREAMS"; then
  echo "ERROR: --parallel must be a positive integer (got '$PARALLEL_STREAMS')" >&2
  exit 1
fi
if ! ig_is_positive_int "$PING_COUNT"; then
  echo "ERROR: --ping-count must be a positive integer (got '$PING_COUNT')" >&2
  exit 1
fi

ig_require_root
ig_require_cmd ip
ig_require_cmd ping
ig_require_cmd python3

if ! ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" >/dev/null 2>&1; then
  echo "[UNSUPPORTED] tc netlink unsupported in this kernel; run verify_bottleneck.sh on Ubuntu 24.04 VM." >&2
  exit 2
fi

if [ "$SKIP_IPERF" -eq 0 ] && ! command -v iperf3 >/dev/null 2>&1; then
  echo "[UNSUPPORTED] iperf3 not installed (install with: sudo apt-get install -y iperf3)." >&2
  exit 2
fi

s1_ns="$(ig_sender_ns 1)"
s1_tor_ip="$(ig_tor_sender_ip 1)"

echo "=== 1. Ping RTT & Reverse-Path netem Verification ==="
hop_ping="$(ip netns exec "$s1_ns" ping -c 10 -i "$PING_INTERVAL" -W 2 "$s1_tor_ip" 2>&1)"
hop_stats="$(printf '%s\n' "$hop_ping" | grep -E 'rtt|round-trip' || true)"
echo "Direct veth hop (${s1_ns} -> ${IG_TOR_NS} ${s1_tor_ip}, no netem): ${hop_stats}"

e2e_ping="$(ip netns exec "$s1_ns" ping -c "$PING_COUNT" -i "$PING_INTERVAL" -W 2 "$IG_AGG_IP" 2>&1)"
e2e_stats="$(printf '%s\n' "$e2e_ping" | grep -E 'rtt|round-trip' || true)"
echo "End-to-end path (${s1_ns} -> ${IG_AGG_NS} ${IG_AGG_IP}, reverse netem=${EXPECTED_RTT_MS} ms): ${e2e_stats}"

rtt_check_rc=0
python3 - "$hop_stats" "$e2e_stats" "$EXPECTED_RTT_MS" <<'PY' || rtt_check_rc=$?
import re, sys

def parse_rtt(line):
    m = re.search(r'=\s*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)\s*ms', line)
    if not m:
        return None
    return tuple(float(x) for x in m.groups())

hop = parse_rtt(sys.argv[1])
e2e = parse_rtt(sys.argv[2])
target = float(sys.argv[3])
if not hop or not e2e:
    print("[FAIL] Could not parse ping RTT statistics", file=sys.stderr)
    sys.exit(1)

hop_min, hop_avg, hop_max, hop_mdev = hop
e2e_min, e2e_avg, e2e_max, e2e_mdev = e2e
added_ms = e2e_avg - hop_avg
print(f"[INFO] Measured added RTT (e2e_avg - hop_avg): {added_ms:.3f} ms (target={target:.3f} ms, e2e_min={e2e_min:.3f} ms, e2e_max={e2e_max:.3f} ms, mdev={e2e_mdev:.3f} ms)")

if target > 0 and e2e_min < target * 0.8:
    print(f"[FAIL] End-to-end min RTT ({e2e_min:.3f} ms) is below configured netem delay ({target:.3f} ms); reverse-path netem may not be active", file=sys.stderr)
    sys.exit(1)

if e2e_mdev > max(0.5, target * 0.5):
    print(f"[WARN] Elevated RTT jitter (mdev={e2e_mdev:.3f} ms); document VM hypervisor/timer jitter in experiment manifest")
else:
    print("[PASS] Reverse-path netem RTT matches configured propagation delay within normal VM jitter")
PY

if [ "$SKIP_IPERF" -eq 1 ]; then
  exit "$rtt_check_rc"
fi

echo ""
echo "=== 2. iperf3 Bottleneck Rate & HTB Burst Verification ==="
read_htb_overlimits() {
  ip netns exec "$IG_TOR_NS" tc -s class show dev "$IG_TOR_AGG_IF" \
    | awk '/class htb 1:10 /{in_cls=1; next} in_cls && /^class /{in_cls=0} in_cls && /overlimits/{for(i=1;i<=NF;i++) if($i=="overlimits"){print $(i+1); exit}}' || echo 0
}
read_red_stat() {
  local field="$1"
  ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" \
    | awk -v f="$field" '/qdisc red 10:/{in_red=1; next} in_red && /^qdisc /{in_red=0} in_red{for(i=1;i<=NF;i++) if($i==f && i<NF){gsub(/[^0-9]/,"",$(i+1)); print $(i+1); exit}}' || echo 0
}

htb_over_before="$(read_htb_overlimits)"; htb_over_before="${htb_over_before:-0}"
red_marked_before="$(read_red_stat marked)"; red_marked_before="${red_marked_before:-0}"
red_dropped_before="$(read_red_stat dropped)"; red_dropped_before="${red_dropped_before:-0}"

tmp_json="$(mktemp /tmp/ig-iperf3.XXXXXX.json)"
trap 'rm -f "$tmp_json"' EXIT

ip netns exec "$IG_AGG_NS" iperf3 -s -B "$IG_AGG_IP" -p 5201 -1 >/dev/null 2>&1 &
srv_pid=$!
sleep 0.3

ip netns exec "$s1_ns" iperf3 -c "$IG_AGG_IP" -p 5201 -t "$DURATION_SEC" -i 1 -P "$PARALLEL_STREAMS" --json > "$tmp_json"
wait "$srv_pid" || true

htb_over_after="$(read_htb_overlimits)"; htb_over_after="${htb_over_after:-0}"
red_marked_after="$(read_red_stat marked)"; red_marked_after="${red_marked_after:-0}"
red_dropped_after="$(read_red_stat dropped)"; red_dropped_after="${red_dropped_after:-0}"

iperf_rc=0
python3 - "$tmp_json" "$EXPECTED_RATE_MBIT" <<'PY' || iperf_rc=$?
import json, sys

data = json.load(open(sys.argv[1]))
expected = float(sys.argv[2])
intervals = [iv["sum"]["bits_per_second"] / 1e6 for iv in data.get("intervals", [])]
recv_mbps = data["end"]["sum_received"]["bits_per_second"] / 1e6
sent_mbps = data["end"]["sum_sent"]["bits_per_second"] / 1e6
retrans = data["end"]["sum_sent"].get("retransmits", 0)

print(f"[INFO] Configured HTB cap     : {expected:.2f} Mbps")
print(f"[INFO] Measured TCP goodput   : recv={recv_mbps:.2f} Mbps, sent={sent_mbps:.2f} Mbps (ratio={recv_mbps/expected*100:.1f}%, retransmits={retrans})")
print("[INFO] Per-second intervals   : " + ", ".join(f"t{i+1}={v:.2f} Mbps" for i, v in enumerate(intervals)))

if len(intervals) >= 2:
    first_iv = intervals[0]
    steady_avg = sum(intervals[1:]) / len(intervals[1:])
    burst_delta_pct = ((first_iv - steady_avg) / steady_avg * 100.0) if steady_avg > 0 else 0.0
    print(f"[INFO] Interval 1 vs steady   : t1={first_iv:.2f} Mbps vs steady={steady_avg:.2f} Mbps ({burst_delta_pct:+.1f}%)")
    if first_iv > expected * 1.05:
        print(f"[WARN] Interval 1 exceeded HTB rate cap by >5% ({first_iv:.2f} Mbps); inspect --htb-burst / offload settings")

if recv_mbps > expected * 1.03:
    print(f"[FAIL] Measured goodput ({recv_mbps:.2f} Mbps) exceeded configured HTB cap ({expected:.2f} Mbps) by >3%", file=sys.stderr)
    sys.exit(1)
if recv_mbps < expected * 0.70:
    print(f"[WARN] Measured goodput ({recv_mbps:.2f} Mbps) is <70% of HTB cap ({expected:.2f} Mbps); check RED drops, RTT, or VM CPU contention")
else:
    print("[PASS] HTB bottleneck rate cap enforced within expected TCP header/AQM goodput envelope")
PY

echo "[INFO] Bottleneck counters during iperf3: HTB overlimits delta=$((htb_over_after - htb_over_before)), RED marked delta=$((red_marked_after - red_marked_before)), RED dropped delta=$((red_dropped_after - red_dropped_before))"

if [ "$rtt_check_rc" -ne 0 ] || [ "$iperf_rc" -ne 0 ]; then
  exit 1
fi
echo "Bottleneck bandwidth and delay calibration completed."
