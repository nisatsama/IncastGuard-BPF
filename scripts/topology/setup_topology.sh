#!/usr/bin/env bash
# IncastGuard-BPF Phase 1: Reproducible Isolated Linux Network Testbed Setup
#
# Creates an isolated L3-routed N-to-1 Top-of-Rack topology:
#   ig-sender-1..N  --(veth)-->  ig-tor (bottleneck tbf + red/ecn)  --(veth)-->  ig-agg
#                                                                   <--(netem)--
#
# Safety guarantees:
# - All created namespaces and interfaces strictly use the "ig-" prefix.
# - Host routes, firewall rules, and unrelated host interfaces are never modified.
# - Automatic ERR trap runs cleanup_topology.sh on any mid-setup failure.
# - By default, tc qdisc and tcp_ecn configuration are MANDATORY and fail loudly
#   if unsupported by the kernel (no silent skipping).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

# Defaults aligned with docs/design.md and Master Prompt Section 2
FAN_IN=4
RATE_MBIT=200
RTT_MS="1.0"
QUEUE_LIMIT=150000
RED_MIN=30000
RED_MAX=45000
RED_AVPKT=1500
RED_PROB="1.0"
TBF_BURST=16000
SENDER_QDISC="default"
ECN_MODE=1
DISABLE_OFFLOADS=1
APPLY_TC=1
APPLY_ECN=1
STATE_FILE="/tmp/ig-topology-state.json"

usage() {
  cat <<'EOF'
Usage: sudo setup_topology.sh [OPTIONS]

Options:
  --fan-in N              Number of sender namespaces (1..250, default: 4)
  --rate-mbit R           Bottleneck TBF rate in Mbps (default: 200)
  --rtt-ms D              Propagation delay on reverse path (ig-agg-tor) in ms (default: 1.0)
  --queue-limit BYTES     Shallow RED hard queue limit in bytes (default: 150000)
  --red-min BYTES         RED minimum marking threshold in bytes (default: 30000)
  --red-max BYTES         RED maximum marking threshold in bytes (default: 45000)
  --red-prob P            RED max marking probability in (0, 1] (default: 1.0)
  --tbf-burst BYTES       TBF token bucket burst size in bytes (default: 16000)
  --sender-qdisc MODE     Sender egress qdisc: default | fq (default: default)
  --ecn MODE              tcp_ecn sysctl inside ig- endpoints: 0 | 1 | 2 (default: 1)
  --keep-offloads         Do not disable tso/gso/gro via ethtool on ig- veths
  --state-file PATH       Write JSON topology state manifest (default: /tmp/ig-topology-state.json)
  --no-tc                 Skip tc qdisc setup (ONLY for L3 netns/veth smoke tests)
  --no-ecn                Skip tcp_ecn sysctl setup (ONLY for L3 netns/veth smoke tests)
  -h, --help              Show this help message

Notes:
  Requires root privileges (sudo).
  Fails loudly if tc or tcp_ecn is unsupported unless --no-tc / --no-ecn is explicitly passed.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --fan-in) FAN_IN="${2:-}"; shift 2 ;;
    --rate-mbit) RATE_MBIT="${2:-}"; shift 2 ;;
    --rtt-ms) RTT_MS="${2:-}"; shift 2 ;;
    --queue-limit) QUEUE_LIMIT="${2:-}"; shift 2 ;;
    --red-min) RED_MIN="${2:-}"; shift 2 ;;
    --red-max) RED_MAX="${2:-}"; shift 2 ;;
    --red-prob) RED_PROB="${2:-}"; shift 2 ;;
    --tbf-burst) TBF_BURST="${2:-}"; shift 2 ;;
    --sender-qdisc) SENDER_QDISC="${2:-}"; shift 2 ;;
    --ecn) ECN_MODE="${2:-}"; shift 2 ;;
    --keep-offloads) DISABLE_OFFLOADS=0; shift ;;
    --state-file) STATE_FILE="${2:-}"; shift 2 ;;
    --no-tc) APPLY_TC=0; shift ;;
    --no-ecn) APPLY_ECN=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

ig_validate_topology_params \
  "$FAN_IN" "$RATE_MBIT" "$RTT_MS" "$QUEUE_LIMIT" \
  "$RED_MIN" "$RED_MAX" "$RED_PROB" "$TBF_BURST" \
  "$SENDER_QDISC" "$ECN_MODE"

ig_require_root
ig_require_cmd ip
ig_require_cmd sysctl
if [ "$APPLY_TC" -eq 1 ]; then
  ig_require_cmd tc
fi

RED_BURST="$(ig_calc_red_burst "$RED_MIN" "$RED_MAX" "$RED_AVPKT")"

# Cleanup on any partial setup failure (EXIT catches ERR, explicit exit 2, and signals)
SETUP_COMPLETE=0
on_exit() {
  local rc=$?
  if [ "$SETUP_COMPLETE" -eq 0 ] && [ "$rc" -ne 0 ]; then
    echo "ERROR: topology setup failed (exit $rc); rolling back project resources..." >&2
    "${SCRIPT_DIR}/cleanup_topology.sh" --quiet || true
  fi
}
trap on_exit EXIT

configure_offloads() {
  local ns="$1"
  local dev="$2"
  if [ "$DISABLE_OFFLOADS" -eq 1 ] && command -v ethtool >/dev/null 2>&1; then
    ip netns exec "$ns" ethtool -K "$dev" tso off gso off gro off >/dev/null 2>&1 || true
  fi
}

echo "=== IncastGuard-BPF Phase 1 Topology Setup ==="
echo "Fan-in: ${FAN_IN} | Rate: ${RATE_MBIT} Mbps | Reverse netem RTT: ${RTT_MS} ms | RED: min=${RED_MIN}B max=${RED_MAX}B limit=${QUEUE_LIMIT}B prob=${RED_PROB} | Sender qdisc: ${SENDER_QDISC} | ECN: ${ECN_MODE}"

# Idempotent start: remove any prior ig- resources
"${SCRIPT_DIR}/cleanup_topology.sh" --quiet

# 1. Create ToR switch and aggregator namespaces
ip netns add "$IG_TOR_NS"
ip netns add "$IG_AGG_NS"
ip netns exec "$IG_TOR_NS" ip link set lo up
ip netns exec "$IG_AGG_NS" ip link set lo up

# 2. Create ToR <-> Aggregator bottleneck veth pair
ip link add "$IG_TOR_AGG_IF" type veth peer name "$IG_AGG_TOR_IF"
ip link set "$IG_TOR_AGG_IF" netns "$IG_TOR_NS"
ip link set "$IG_AGG_TOR_IF" netns "$IG_AGG_NS"

ip netns exec "$IG_TOR_NS" ip addr add "${IG_TOR_AGG_IP}/30" dev "$IG_TOR_AGG_IF"
ip netns exec "$IG_TOR_NS" ip link set "$IG_TOR_AGG_IF" up
configure_offloads "$IG_TOR_NS" "$IG_TOR_AGG_IF"

ip netns exec "$IG_AGG_NS" ip addr add "${IG_AGG_IP}/30" dev "$IG_AGG_TOR_IF"
ip netns exec "$IG_AGG_NS" ip link set "$IG_AGG_TOR_IF" up
ip netns exec "$IG_AGG_NS" ip route replace "$IG_SENDER_SUPERNET" via "$IG_TOR_AGG_IP" dev "$IG_AGG_TOR_IF"
configure_offloads "$IG_AGG_NS" "$IG_AGG_TOR_IF"

if [ "$APPLY_ECN" -eq 1 ]; then
  if ! ip netns exec "$IG_AGG_NS" test -e /proc/sys/net/ipv4/tcp_ecn; then
    echo "ERROR: /proc/sys/net/ipv4/tcp_ecn does not exist in ${IG_AGG_NS} (unsupported kernel, e.g. gVisor)." >&2
    exit 2
  fi
  ip netns exec "$IG_AGG_NS" sysctl -qw "net.ipv4.tcp_ecn=${ECN_MODE}"
fi

# 3. Create sender namespaces ig-sender-1..N and attach to ig-tor
for (( i=1; i<=FAN_IN; i++ )); do
  s_ns="$(ig_sender_ns "$i")"
  s_if="$(ig_sender_if "$i")"
  t_if="$(ig_tor_sender_if "$i")"
  s_ip="$(ig_sender_ip "$i")"
  t_ip="$(ig_tor_sender_ip "$i")"

  ip netns add "$s_ns"
  ip netns exec "$s_ns" ip link set lo up

  ip link add "$s_if" type veth peer name "$t_if"
  ip link set "$s_if" netns "$s_ns"
  ip link set "$t_if" netns "$IG_TOR_NS"

  ip netns exec "$s_ns" ip addr add "${s_ip}/30" dev "$s_if"
  ip netns exec "$s_ns" ip link set "$s_if" up
  ip netns exec "$s_ns" ip route replace default via "$t_ip" dev "$s_if"
  configure_offloads "$s_ns" "$s_if"

  ip netns exec "$IG_TOR_NS" ip addr add "${t_ip}/30" dev "$t_if"
  ip netns exec "$IG_TOR_NS" ip link set "$t_if" up
  configure_offloads "$IG_TOR_NS" "$t_if"

  if [ "$APPLY_ECN" -eq 1 ]; then
    ip netns exec "$s_ns" sysctl -qw "net.ipv4.tcp_ecn=${ECN_MODE}"
  fi

  if [ "$APPLY_TC" -eq 1 ] && [ "$SENDER_QDISC" = "fq" ]; then
    ip netns exec "$s_ns" tc qdisc replace dev "$s_if" root fq
  fi
done

# Enable IPv4 forwarding ONLY inside ig-tor (applied after all ToR links exist)
ip netns exec "$IG_TOR_NS" sysctl -qw net.ipv4.ip_forward=1
if ip netns exec "$IG_TOR_NS" test -e /proc/sys/net/ipv4/conf/all/forwarding; then
  ip netns exec "$IG_TOR_NS" sysctl -qw net.ipv4.conf.all.forwarding=1
fi

# 4. Configure bottleneck qdisc stack (TBF + RED/ECN) on ig-tor-agg and
#    propagation delay (netem) on ig-agg-tor (reverse ACK path).
if [ "$APPLY_TC" -eq 1 ]; then
  # Probe tc netlink support first for a clear diagnostic on unsupported kernels
  if ! ip netns exec "$IG_TOR_NS" tc qdisc show dev "$IG_TOR_AGG_IF" >/dev/null 2>&1; then
    echo "ERROR: tc qdisc netlink operations are unsupported in this kernel (native Linux required)." >&2
    exit 2
  fi

  # Root TBF shapes bottleneck rate; child RED enforces shallow queue + ECN marking
  ip netns exec "$IG_TOR_NS" tc qdisc replace dev "$IG_TOR_AGG_IF" root handle 1: \
    tbf rate "${RATE_MBIT}mbit" burst "${TBF_BURST}" latency 50ms

  red_args=(
    parent 1:1 handle 10: red
    limit "$QUEUE_LIMIT"
    min "$RED_MIN"
    max "$RED_MAX"
    avpkt "$RED_AVPKT"
    burst "$RED_BURST"
    bandwidth "${RATE_MBIT}mbit"
    probability "$RED_PROB"
  )
  if [ "$ECN_MODE" -ne 0 ]; then
    red_args+=(ecn)
  fi
  ip netns exec "$IG_TOR_NS" tc qdisc add dev "$IG_TOR_AGG_IF" "${red_args[@]}"

  # Reverse-path netem provides uniform base propagation RTT without interfering
  # with sender sch_fq or forward bottleneck TBF+RED queueing.
  if awk -v d="$RTT_MS" 'BEGIN { exit !(d > 0) }'; then
    ip netns exec "$IG_AGG_NS" tc qdisc replace dev "$IG_AGG_TOR_IF" root handle 1: \
      netem delay "${RTT_MS}ms" limit 10000
  fi
fi

# 5. Write topology state manifest for inspection and reproducibility
ethtool_present=false
if command -v ethtool >/dev/null 2>&1; then
  ethtool_present=true
fi

cat > "$STATE_FILE" <<EOF
{
  "kernel_release": "$(uname -r)",
  "fan_in": ${FAN_IN},
  "rate_mbit": ${RATE_MBIT},
  "rtt_ms": ${RTT_MS},
  "delay_placement": "reverse_path_ig-agg-tor",
  "queue_limit_bytes": ${QUEUE_LIMIT},
  "red_min_bytes": ${RED_MIN},
  "red_max_bytes": ${RED_MAX},
  "red_avpkt_bytes": ${RED_AVPKT},
  "red_burst_pkts": ${RED_BURST},
  "red_probability": ${RED_PROB},
  "tbf_burst_bytes": ${TBF_BURST},
  "sender_qdisc": "${SENDER_QDISC}",
  "ecn_mode": ${ECN_MODE},
  "tc_applied": $([ "$APPLY_TC" -eq 1 ] && echo true || echo false),
  "ecn_applied": $([ "$APPLY_ECN" -eq 1 ] && echo true || echo false),
  "offloads_disabled_requested": $([ "$DISABLE_OFFLOADS" -eq 1 ] && echo true || echo false),
  "ethtool_present": ${ethtool_present},
  "namespaces": {
    "tor": "${IG_TOR_NS}",
    "aggregator": "${IG_AGG_NS}",
    "sender_pattern": "ig-sender-1..${FAN_IN}"
  },
  "bottleneck_interface": "${IG_TOR_AGG_IF}",
  "aggregator_ip": "${IG_AGG_IP}"
}
EOF

SETUP_COMPLETE=1
trap - EXIT
echo "Topology ready. Manifest written to: ${STATE_FILE}"
