#!/usr/bin/env bash
# Read-only inspector for active IncastGuard-BPF ("ig-") topology state.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

STATE_FILE="/tmp/ig-topology-state.json"

usage() {
  cat <<'EOF'
Usage: sudo inspect_topology.sh [--state-file PATH]

Read-only diagnostic dump of active ig- namespaces, interfaces, routes,
tcp_ecn / tcp_congestion_control sysctls, tc qdisc stats, and offload status.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --state-file) STATE_FILE="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

ig_require_root
ig_require_cmd ip

echo "=== Active IncastGuard-BPF Namespaces ==="
mapfile -t namespaces < <(ig_list_project_namespaces | sort -V)
if [ "${#namespaces[@]}" -eq 0 ]; then
  echo "(none)"
  exit 0
fi
printf '  %s\n' "${namespaces[@]}"

if [ -f "$STATE_FILE" ]; then
  echo ""
  echo "=== State Manifest (${STATE_FILE}) ==="
  cat "$STATE_FILE"
fi

echo ""
echo "=== ToR Namespace (${IG_TOR_NS}) ==="
if ip netns list | awk '{print $1}' | grep -qx "$IG_TOR_NS"; then
  echo "ip_forward: $(ip netns exec "$IG_TOR_NS" cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unavailable)"
  ip netns exec "$IG_TOR_NS" ip -br addr show
  echo "--- Bottleneck qdiscs (${IG_TOR_AGG_IF}) ---"
  ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" 2>&1 || echo "(tc unsupported in kernel)"
  echo "--- Bottleneck HTB classes (${IG_TOR_AGG_IF}) ---"
  ip netns exec "$IG_TOR_NS" tc -s class show dev "$IG_TOR_AGG_IF" 2>&1 || echo "(tc class unsupported in kernel)"
  if command -v ethtool >/dev/null 2>&1; then
    echo "--- Offloads (${IG_TOR_AGG_IF}) ---"
    ip netns exec "$IG_TOR_NS" ethtool -k "$IG_TOR_AGG_IF" 2>/dev/null | grep -E 'tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload' || true
  fi
else
  echo "(missing)"
fi

echo ""
echo "=== Aggregator Namespace (${IG_AGG_NS}) ==="
if ip netns list | awk '{print $1}' | grep -qx "$IG_AGG_NS"; then
  echo "tcp_ecn: $(ip netns exec "$IG_AGG_NS" cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo unavailable)"
  echo "tcp_cc : $(ip netns exec "$IG_AGG_NS" cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unavailable)"
  ip netns exec "$IG_AGG_NS" ip -br addr show
  ip netns exec "$IG_AGG_NS" ip route show
  echo "--- Reverse-path qdisc (${IG_AGG_TOR_IF}) ---"
  ip netns exec "$IG_AGG_NS" tc -s qdisc show dev "$IG_AGG_TOR_IF" 2>&1 || echo "(tc unsupported in kernel)"
else
  echo "(missing)"
fi

echo ""
echo "=== Sample Sender Namespace (ig-sender-1) ==="
s1="$(ig_sender_ns 1)"
s1_if="$(ig_sender_if 1)"
if ip netns list | awk '{print $1}' | grep -qx "$s1"; then
  echo "tcp_ecn: $(ip netns exec "$s1" cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo unavailable)"
  echo "tcp_cc : $(ip netns exec "$s1" cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unavailable)"
  ip netns exec "$s1" ip -br addr show
  ip netns exec "$s1" ip route show
  echo "--- Sender egress qdisc (${s1_if}) ---"
  ip netns exec "$s1" tc -s qdisc show dev "$s1_if" 2>&1 || echo "(tc unsupported in kernel)"
else
  echo "(missing)"
fi
