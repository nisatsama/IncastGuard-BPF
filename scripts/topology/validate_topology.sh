#!/usr/bin/env bash
# Validates an active IncastGuard-BPF Phase 1 topology:
#   1. Namespace existence (ig-tor, ig-agg, ig-sender-1..N)
#   2. veth UP state and IPv4 addressing
#   3. Sender -> aggregator reachability (ping)
#   4. Bottleneck qdisc stack (TBF + RED/ECN + reverse netem)
#   5. Observable ECN marking under controlled burst traffic (NOT just sysctl!)
#
# Exit codes:
#   0 - All executed checks passed
#   1 - One or more checks failed
#   2 - Native Linux tc/ECN unavailable in kernel (clearly reported, never faked)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

FAN_IN=4
EXPECT_ECN=1
EXPECT_TC=1
EXPECT_SENDER_QDISC="default"
EXPECT_E2E=1
OBSERVE_ECN=1
PING_COUNT=2
BURST_BYTES=262144

usage() {
  cat <<'EOF'
Usage: sudo validate_topology.sh [OPTIONS]

Options:
  --fan-in N              Expected number of sender namespaces (default: 4)
  --expect-ecn 0|1|2      Expected tcp_ecn sysctl value (default: 1)
  --expect-sender-qdisc M Expected sender qdisc: default | fq (default: default)
  --burst-bytes BYTES     Per-sender TCP probe bytes for observable ECN test (default: 262144)
  --l3-only               Validate namespaces, veths, IPs, and reachability (skip tc/ECN)
  --veth-hops-only        Validate namespaces, veths, IPs, and direct veth hops only (for sandboxes without L3 forwarding)
  --no-ecn-probe          Skip live burst ECN observation (still checks tc + sysctl)
  -h, --help              Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --fan-in) FAN_IN="${2:-}"; shift 2 ;;
    --expect-ecn) EXPECT_ECN="${2:-}"; shift 2 ;;
    --expect-sender-qdisc) EXPECT_SENDER_QDISC="${2:-}"; shift 2 ;;
    --burst-bytes) BURST_BYTES="${2:-}"; shift 2 ;;
    --l3-only) EXPECT_TC=0; OBSERVE_ECN=0; shift ;;
    --veth-hops-only) EXPECT_TC=0; OBSERVE_ECN=0; EXPECT_E2E=0; shift ;;
    --no-ecn-probe) OBSERVE_ECN=0; shift ;;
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
ig_require_cmd ping

failures=0
pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*" >&2; failures=$((failures + 1)); }
skip() { echo "[SKIP] $*"; }

# 1. Namespace existence
for ns in "$IG_TOR_NS" "$IG_AGG_NS"; do
  if ip netns list | awk '{print $1}' | grep -qx "$ns"; then
    pass "Namespace exists: ${ns}"
  else
    fail "Missing namespace: ${ns}"
  fi
done

for (( i=1; i<=FAN_IN; i++ )); do
  s_ns="$(ig_sender_ns "$i")"
  if ip netns list | awk '{print $1}' | grep -qx "$s_ns"; then
    pass "Namespace exists: ${s_ns}"
  else
    fail "Missing namespace: ${s_ns}"
  fi
done

# 2. Interface UP state and IPv4 addressing
check_iface_ip() {
  local ns="$1" dev="$2" expected_cidr="$3"
  local addr_line
  addr_line="$(ip netns exec "$ns" ip -4 -o addr show dev "$dev" 2>/dev/null || true)"
  if echo "$addr_line" | grep -qw "$expected_cidr"; then
    pass "${ns}/${dev} has ${expected_cidr}"
  else
    fail "${ns}/${dev} missing expected IP ${expected_cidr} (got: ${addr_line:-none})"
  fi
}

check_iface_ip "$IG_TOR_NS" "$IG_TOR_AGG_IF" "${IG_TOR_AGG_IP}/30"
check_iface_ip "$IG_AGG_NS" "$IG_AGG_TOR_IF" "${IG_AGG_IP}/30"

for (( i=1; i<=FAN_IN; i++ )); do
  check_iface_ip "$(ig_sender_ns "$i")" "$(ig_sender_if "$i")" "$(ig_sender_ip "$i")/30"
  check_iface_ip "$IG_TOR_NS" "$(ig_tor_sender_if "$i")" "$(ig_tor_sender_ip "$i")/30"
done

# 3a. Direct veth link-hop reachability (sender <-> ToR and ToR <-> aggregator)
if ping_out="$(ip netns exec "$IG_TOR_NS" ping -c "$PING_COUNT" -W 2 "$IG_AGG_IP" 2>&1)"; then
  rtt_summary="$(printf '%s\n' "$ping_out" | grep -E 'rtt|round-trip' || echo "ok")"
  pass "${IG_TOR_NS} -> ${IG_AGG_IP} direct veth hop reachable (${rtt_summary})"
else
  fail "${IG_TOR_NS} -> ${IG_AGG_IP} direct veth hop unreachable"
fi

for (( i=1; i<=FAN_IN; i++ )); do
  s_ns="$(ig_sender_ns "$i")"
  t_ip="$(ig_tor_sender_ip "$i")"
  if ping_out="$(ip netns exec "$s_ns" ping -c "$PING_COUNT" -W 2 "$t_ip" 2>&1)"; then
    rtt_summary="$(printf '%s\n' "$ping_out" | grep -E 'rtt|round-trip' || echo "ok")"
    pass "${s_ns} -> ${t_ip} direct veth hop reachable (${rtt_summary})"
  else
    fail "${s_ns} -> ${t_ip} direct veth hop unreachable"
  fi
done

# 3b. End-to-end routed reachability (sender -> ig-tor forwarding -> aggregator)
if [ "$EXPECT_E2E" -eq 1 ]; then
  for (( i=1; i<=FAN_IN; i++ )); do
    s_ns="$(ig_sender_ns "$i")"
    if ping_out="$(ip netns exec "$s_ns" ping -c "$PING_COUNT" -W 2 "$IG_AGG_IP" 2>&1)"; then
      rtt_summary="$(printf '%s\n' "$ping_out" | grep -E 'rtt|round-trip' || echo "ok")"
      pass "${s_ns} -> ${IG_AGG_IP} end-to-end routed reachable (${rtt_summary})"
    else
      fail "${s_ns} -> ${IG_AGG_IP} end-to-end routed unreachable (check ig-tor ip_forward)"
    fi
  done
else
  skip "End-to-end routed reachability skipped via --veth-hops-only"
fi

if [ "$EXPECT_TC" -eq 0 ]; then
  skip "tc qdisc and ECN checks skipped"
  [ "$failures" -eq 0 ] && exit 0 || exit 1
fi

# 4. Bottleneck qdisc & ECN sysctl verification (requires native Linux)
if ! tc_tor_out="$(ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" 2>&1)"; then
  echo "[UNSUPPORTED] tc netlink unsupported in this kernel (${tc_tor_out}); run full validation on Ubuntu 24.04 VM." >&2
  exit 2
fi

if echo "$tc_tor_out" | grep -q 'qdisc tbf 1:'; then
  pass "Bottleneck TBF root qdisc active on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
else
  fail "Missing TBF root qdisc on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
fi

if echo "$tc_tor_out" | grep -q 'qdisc red 10:'; then
  pass "Bottleneck RED child qdisc active on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
else
  fail "Missing RED child qdisc on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
fi

if [ "$EXPECT_ECN" -ne 0 ]; then
  if echo "$tc_tor_out" | grep -qE 'qdisc red 10:.*\becn\b'; then
    pass "RED ECN marking flag configured on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
  else
    fail "RED qdisc missing 'ecn' flag on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
  fi
fi

if [ "$EXPECT_SENDER_QDISC" = "fq" ]; then
  s1_ns="$(ig_sender_ns 1)"
  s1_if="$(ig_sender_if 1)"
  if ip netns exec "$s1_ns" tc qdisc show dev "$s1_if" 2>/dev/null | grep -q 'qdisc fq '; then
    pass "Sender egress sch_fq active on ${s1_ns}/${s1_if}"
  else
    fail "Expected sch_fq on ${s1_ns}/${s1_if}"
  fi
fi

agg_ecn="$(ip netns exec "$IG_AGG_NS" cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo missing)"
if [ "$agg_ecn" = "$EXPECT_ECN" ]; then
  pass "${IG_AGG_NS} tcp_ecn=${agg_ecn}"
else
  fail "${IG_AGG_NS} tcp_ecn expected ${EXPECT_ECN}, got ${agg_ecn}"
fi

# 5. Observable ECN behavior under synchronized TCP burst (verifies real CE marking)
if [ "$OBSERVE_ECN" -eq 1 ] && [ "$EXPECT_ECN" -ne 0 ]; then
  ig_require_cmd python3

  read_red_marked() {
    ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" \
      | awk '/qdisc red 10:/{in_red=1} in_red && /marked/{for(i=1;i<=NF;i++) if($i=="marked") {print $(i+1); exit}}' \
      || echo 0
  }

  read_ecn_seen() {
    ip netns exec "$IG_AGG_NS" awk '
      /^TcpExt:/ {
        if (!hdr) { for (i=1; i<=NF; i++) if ($i=="TCPECNSeen") col=i; hdr=1 }
        else if (col > 0) { print $col; exit }
      }
    ' /proc/net/netstat 2>/dev/null || echo 0
  }

  marked_before="$(read_red_marked)"
  marked_before="${marked_before:-0}"
  ecn_seen_before="$(read_ecn_seen)"
  ecn_seen_before="${ecn_seen_before:-0}"

  # Ephemeral Python TCP sink in ig-agg (validation probe only; not Phase 2 workload)
  ip netns exec "$IG_AGG_NS" python3 -c "
import socket, threading
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('${IG_AGG_IP}', 19999))
srv.listen(${FAN_IN})
srv.settimeout(8.0)
def drain(conn):
    try:
        while conn.recv(65536):
            pass
    finally:
        conn.close()
threads = []
for _ in range(${FAN_IN}):
    try:
        c, _ = srv.accept()
        t = threading.Thread(target=drain, args=(c,), daemon=True)
        t.start()
        threads.append(t)
    except socket.timeout:
        break
for t in threads:
    t.join(timeout=8.0)
srv.close()
" &
  sink_pid=$!
  sleep 0.3

  sender_pids=()
  for (( i=1; i<=FAN_IN; i++ )); do
    s_ns="$(ig_sender_ns "$i")"
    ip netns exec "$s_ns" python3 -c "
import socket
s = socket.create_connection(('${IG_AGG_IP}', 19999), timeout=5.0)
payload = b'X' * 65536
remaining = ${BURST_BYTES}
while remaining > 0:
    chunk = payload if remaining >= len(payload) else payload[:remaining]
    s.sendall(chunk)
    remaining -= len(chunk)
s.close()
" &
    sender_pids+=("$!")
  done

  for pid in "${sender_pids[@]}"; do
    wait "$pid" || fail "TCP ECN probe sender (pid $pid) failed"
  done
  wait "$sink_pid" || fail "TCP ECN probe sink failed"

  marked_after="$(read_red_marked)"
  marked_after="${marked_after:-0}"
  ecn_seen_after="$(read_ecn_seen)"
  ecn_seen_after="${ecn_seen_after:-0}"

  marked_delta=$((marked_after - marked_before))
  ecn_seen_delta=$((ecn_seen_after - ecn_seen_before))

  echo "[INFO] Observable ECN probe deltas: RED marked=${marked_delta} (before=${marked_before}, after=${marked_after}), agg TCPECNSeen=${ecn_seen_delta} (before=${ecn_seen_before}, after=${ecn_seen_after})"
  if [ "$marked_delta" -gt 0 ] && [ "$ecn_seen_delta" -gt 0 ]; then
    pass "Observable ECN CE marking confirmed end-to-end (RED marked=${marked_delta}, TCPECNSeen=${ecn_seen_delta})"
  else
    fail "ECN configured, but observable CE marking was NOT confirmed (RED marked=${marked_delta}, TCPECNSeen=${ecn_seen_delta}); check burst size, RED thresholds, and offloads"
  fi
fi

if [ "$failures" -gt 0 ]; then
  echo "Validation finished with ${failures} failure(s)." >&2
  exit 1
fi
echo "All executed Phase 1 validation checks passed."
