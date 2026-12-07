#!/usr/bin/env bash
# Validates an active IncastGuard-BPF Phase 1 topology:
#   1. Namespace existence (ig-tor, ig-agg, ig-sender-1..N)
#   2. veth UP state and IPv4 addressing
#   3. Direct veth hop reachability + end-to-end routed reachability + return path
#   4. Valid classful HTB (1:) -> class (1:10) -> RED (10:) + ECN + reverse netem
#   5. Offload state inspection (ethtool -k)
#   6. Five-stage observable ECN verification under synchronized parallel congestion:
#      Stage 1: TCP connection & payload transfer success
#      Stage 2: TCP ECN negotiation observed on live sockets (ss -ti)
#      Stage 3: Bottleneck HTB/RED congestion (class 1:10 + RED 10: traffic/overlimits)
#      Stage 4: Bottleneck RED CE marking (RED marked delta > 0)
#      Stage 5: Receiver observation of CE-marked packets (ig-agg TCPECNSeen delta > 0)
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
PROBE_BYTES=2097152

usage() {
  cat <<'EOF'
Usage: sudo validate_topology.sh [OPTIONS]

Options:
  --fan-in N              Expected number of sender namespaces (default: 4)
  --expect-ecn 0|1|2      Expected tcp_ecn sysctl value (default: 1)
  --expect-sender-qdisc M Expected sender qdisc: default | fq (default: default)
  --burst-bytes BYTES     Per-sender TCP probe bytes for synchronized ECN test (default: 2097152)
  --l3-only               Validate namespaces, veths, IPs, and reachability (skip tc/ECN)
  --veth-hops-only        Validate namespaces, veths, IPs, and direct veth hops only (for sandboxes without L3 forwarding)
  --no-ecn-probe          Skip live burst ECN observation (still checks HTB/RED + sysctl)
  -h, --help              Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --fan-in) FAN_IN="${2:-}"; shift 2 ;;
    --expect-ecn) EXPECT_ECN="${2:-}"; shift 2 ;;
    --expect-sender-qdisc) EXPECT_SENDER_QDISC="${2:-}"; shift 2 ;;
    --burst-bytes) PROBE_BYTES="${2:-}"; shift 2 ;;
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
info() { echo "[INFO] $*"; }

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

# 3b. End-to-end routed reachability (sender -> ig-tor -> agg AND agg -> sender return route)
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

  s1_ip="$(ig_sender_ip 1)"
  if ping_out="$(ip netns exec "$IG_AGG_NS" ping -c "$PING_COUNT" -W 2 "$s1_ip" 2>&1)"; then
    rtt_summary="$(printf '%s\n' "$ping_out" | grep -E 'rtt|round-trip' || echo "ok")"
    pass "${IG_AGG_NS} -> ${s1_ip} return routing verified (${rtt_summary})"
  else
    fail "${IG_AGG_NS} -> ${s1_ip} return routing failed"
  fi
else
  skip "End-to-end routed reachability skipped via --veth-hops-only"
fi

if [ "$EXPECT_TC" -eq 0 ]; then
  skip "tc qdisc and ECN checks skipped"
  [ "$failures" -eq 0 ] && exit 0 || exit 1
fi

# 4. Bottleneck classful HTB -> class 1:10 -> RED (ECN) hierarchy verification
if ! tc_tor_out="$(ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" 2>&1)"; then
  echo "[UNSUPPORTED] tc netlink unsupported in this kernel (${tc_tor_out}); run full validation on Ubuntu 24.04 VM." >&2
  exit 2
fi
tc_class_out="$(ip netns exec "$IG_TOR_NS" tc -s class show dev "$IG_TOR_AGG_IF" 2>&1 || true)"

if echo "$tc_tor_out" | grep -qE "qdisc htb ${IG_HTB_ROOT_HANDLE}.*default (0x)?a\b|qdisc htb ${IG_HTB_ROOT_HANDLE}.*default 10\b"; then
  pass "Bottleneck HTB classful root qdisc (${IG_HTB_ROOT_HANDLE}) active on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
else
  fail "Missing HTB root qdisc (${IG_HTB_ROOT_HANDLE}) on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
fi

if echo "$tc_class_out" | grep -q "class htb ${IG_HTB_CLASS_ID} "; then
  pass "Bottleneck HTB rate-limited class (${IG_HTB_CLASS_ID}) active on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
else
  fail "Missing HTB class (${IG_HTB_CLASS_ID}) on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
fi

if echo "$tc_tor_out" | grep -q "qdisc red ${IG_RED_LEAF_HANDLE} parent ${IG_HTB_CLASS_ID}"; then
  pass "Bottleneck RED leaf qdisc (${IG_RED_LEAF_HANDLE}) attached to class ${IG_HTB_CLASS_ID}"
else
  fail "Missing RED leaf qdisc (${IG_RED_LEAF_HANDLE} parent ${IG_HTB_CLASS_ID}) on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
fi

if [ "$EXPECT_ECN" -ne 0 ]; then
  if echo "$tc_tor_out" | grep -qE "qdisc red ${IG_RED_LEAF_HANDLE}.*\becn\b"; then
    pass "RED ECN marking flag configured on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
  else
    fail "RED qdisc missing 'ecn' flag on ${IG_TOR_NS}/${IG_TOR_AGG_IF}"
  fi
fi

if ip netns exec "$IG_AGG_NS" tc -s qdisc show dev "$IG_AGG_TOR_IF" 2>/dev/null | grep -q 'qdisc netem 1:'; then
  pass "Reverse-path netem qdisc active on ${IG_AGG_NS}/${IG_AGG_TOR_IF}"
else
  info "No reverse-path netem qdisc on ${IG_AGG_NS}/${IG_AGG_TOR_IF} (expected if --rtt-ms 0)"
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

# Offload inspection
if command -v ethtool >/dev/null 2>&1; then
  offload_out="$(ip netns exec "$IG_TOR_NS" ethtool -k "$IG_TOR_AGG_IF" 2>/dev/null | grep -E 'tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload' | tr '\n' ' ')"
  info "Offloads on ${IG_TOR_NS}/${IG_TOR_AGG_IF}: ${offload_out}"
else
  info "ethtool not installed; offload verification skipped"
fi

# Endpoint tcp_ecn sysctl check
agg_ecn="$(ip netns exec "$IG_AGG_NS" cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo missing)"
s1_ecn="$(ip netns exec "$(ig_sender_ns 1)" cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo missing)"
if [ "$agg_ecn" = "$EXPECT_ECN" ] && [ "$s1_ecn" = "$EXPECT_ECN" ]; then
  pass "Endpoint tcp_ecn=${EXPECT_ECN} confirmed on ${IG_AGG_NS} and $(ig_sender_ns 1)"
else
  fail "Endpoint tcp_ecn mismatch: expected ${EXPECT_ECN}, got agg=${agg_ecn}, sender1=${s1_ecn}"
fi

# 5. Five-stage observable ECN verification under synchronized parallel congestion
if [ "$OBSERVE_ECN" -eq 1 ] && [ "$EXPECT_ECN" -ne 0 ]; then
  ig_require_cmd python3

  read_red_stat() {
    local field="$1"
    ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" \
      | awk -v f="$field" '
          /qdisc red 10:/ { in_red=1; next }
          in_red && /^qdisc / { in_red=0 }
          in_red {
            for (i=1; i<=NF; i++) {
              if ($i == f && i < NF) {
                gsub(/[^0-9]/, "", $(i+1));
                print $(i+1);
                exit
              }
            }
          }
        ' || echo 0
  }

  read_red_sent_bytes() {
    ip netns exec "$IG_TOR_NS" tc -s qdisc show dev "$IG_TOR_AGG_IF" \
      | awk '
          /qdisc red 10:/ { in_red=1; next }
          in_red && /^qdisc / { in_red=0 }
          in_red && /Sent / { print $2; exit }
        ' || echo 0
  }

  read_htb_overlimits() {
    ip netns exec "$IG_TOR_NS" tc -s class show dev "$IG_TOR_AGG_IF" \
      | awk '
          /class htb 1:10 / { in_cls=1; next }
          in_cls && /^class / { in_cls=0 }
          in_cls && /overlimits/ {
            for (i=1; i<=NF; i++) if ($i=="overlimits") { print $(i+1); exit }
          }
        ' || echo 0
  }

  read_netstat_counter() {
    local ns="$1" key="$2"
    ip netns exec "$ns" awk -v k="$key" '
      /^TcpExt:/ {
        if (!hdr) { for (i=1; i<=NF; i++) if ($i==k) col=i; hdr=1 }
        else if (col > 0) { print $col; exit }
      }
    ' /proc/net/netstat 2>/dev/null || echo 0
  }

  red_sent_before="$(read_red_sent_bytes)"; red_sent_before="${red_sent_before:-0}"
  red_marked_before="$(read_red_stat marked)"; red_marked_before="${red_marked_before:-0}"
  red_early_before="$(read_red_stat early)"; red_early_before="${red_early_before:-0}"
  red_dropped_before="$(read_red_stat dropped)"; red_dropped_before="${red_dropped_before:-0}"
  htb_over_before="$(read_htb_overlimits)"; htb_over_before="${htb_over_before:-0}"
  agg_ecn_seen_before="$(read_netstat_counter "$IG_AGG_NS" TCPECNSeen)"; agg_ecn_seen_before="${agg_ecn_seen_before:-0}"

  probe_tmp="$(mktemp -d /tmp/ig-ecn-probe.XXXXXX)"
  trap 'rm -rf "$probe_tmp"' EXIT

  # Barrier-synchronized ephemeral Python TCP sink in ig-agg:
  # Accepts all N connections first, sends a 1-byte GO signal simultaneously to
  # trigger synchronized incast congestion, and verifies total bytes received.
  ip netns exec "$IG_AGG_NS" python3 -c "
import json, socket, threading

FAN_IN = ${FAN_IN}
EXPECT_PER_CONN = ${PROBE_BYTES}
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('${IG_AGG_IP}', 19999))
srv.listen(FAN_IN)
srv.settimeout(10.0)

conns = []
for _ in range(FAN_IN):
    c, _ = srv.accept()
    conns.append(c)

# Release all senders simultaneously so bursts collide at ig-tor-agg
for c in conns:
    c.sendall(b'G')

counts = [0] * FAN_IN
def drain(idx, conn):
    total = 0
    try:
        while True:
            buf = conn.recv(65536)
            if not buf:
                break
            total += len(buf)
    finally:
        counts[idx] = total
        conn.close()

threads = [threading.Thread(target=drain, args=(i, c)) for i, c in enumerate(conns)]
for t in threads:
    t.start()
for t in threads:
    t.join(timeout=15.0)
srv.close()

with open('${probe_tmp}/sink.json', 'w') as f:
    json.dump({'connected': len(conns), 'expected_total': FAN_IN * EXPECT_PER_CONN, 'received_total': sum(counts)}, f)
" &
  sink_pid=$!
  sleep 0.3

  sender_pids=()
  for (( i=1; i<=FAN_IN; i++ )); do
    s_ns="$(ig_sender_ns "$i")"
    ip netns exec "$s_ns" python3 -c "
import socket
s = socket.create_connection(('${IG_AGG_IP}', 19999), timeout=8.0)
go = s.recv(1)
assert go == b'G', f'unexpected sync byte: {go!r}'
payload = b'X' * 65536
remaining = ${PROBE_BYTES}
while remaining > 0:
    chunk = payload if remaining >= len(payload) else payload[:remaining]
    s.sendall(chunk)
    remaining -= len(chunk)
s.shutdown(socket.SHUT_WR)
s.close()
" &
    sender_pids+=("$!")
  done

  # Sample live TCP socket ECN negotiation via ss -ti while burst is in flight
  ss_ecn_negotiated=0
  ss_ecnseen_flag=0
  if command -v ss >/dev/null 2>&1; then
    for _ in 1 2 3 4 5 6; do
      ss_out="$(ip netns exec "$(ig_sender_ns 1)" ss -ti dst "$IG_AGG_IP" 2>/dev/null || true)"
      if echo "$ss_out" | grep -qE '\becn\b'; then
        ss_ecn_negotiated=1
      fi
      if echo "$ss_out" | grep -qE '\becnseen\b'; then
        ss_ecnseen_flag=1
      fi
      [ "$ss_ecn_negotiated" -eq 1 ] && [ "$ss_ecnseen_flag" -eq 1 ] && break
      sleep 0.05
    done
  fi

  sender_ok=1
  for pid in "${sender_pids[@]}"; do
    if ! wait "$pid"; then
      sender_ok=0
    fi
  done
  sink_ok=1
  if ! wait "$sink_pid"; then
    sink_ok=0
  fi

  red_sent_after="$(read_red_sent_bytes)"; red_sent_after="${red_sent_after:-0}"
  red_marked_after="$(read_red_stat marked)"; red_marked_after="${red_marked_after:-0}"
  red_early_after="$(read_red_stat early)"; red_early_after="${red_early_after:-0}"
  red_dropped_after="$(read_red_stat dropped)"; red_dropped_after="${red_dropped_after:-0}"
  htb_over_after="$(read_htb_overlimits)"; htb_over_after="${htb_over_after:-0}"
  agg_ecn_seen_after="$(read_netstat_counter "$IG_AGG_NS" TCPECNSeen)"; agg_ecn_seen_after="${agg_ecn_seen_after:-0}"

  red_sent_delta=$((red_sent_after - red_sent_before))
  red_marked_delta=$((red_marked_after - red_marked_before))
  red_early_delta=$((red_early_after - red_early_before))
  red_dropped_delta=$((red_dropped_after - red_dropped_before))
  htb_over_delta=$((htb_over_after - htb_over_before))
  agg_ecn_seen_delta=$((agg_ecn_seen_after - agg_ecn_seen_before))

  # Stage 1: TCP connection & transfer completeness
  if [ "$sender_ok" -eq 1 ] && [ "$sink_ok" -eq 1 ] && [ -f "${probe_tmp}/sink.json" ]; then
    transfer_match="$(python3 -c "import json; d=json.load(open('${probe_tmp}/sink.json')); print(1 if d['connected']==${FAN_IN} and d['received_total']==d['expected_total'] else 0)")"
    if [ "$transfer_match" -eq 1 ]; then
      pass "ECN Stage 1 (TCP connection & transfer): ${FAN_IN} synchronized flows transferred $((FAN_IN * PROBE_BYTES)) bytes"
    else
      fail "ECN Stage 1 (TCP connection & transfer): incomplete transfer ($(cat "${probe_tmp}/sink.json"))"
    fi
  else
    fail "ECN Stage 1 (TCP connection & transfer): probe sender or sink exited non-zero"
  fi

  # Stage 2: TCP ECN negotiation
  if [ "$ss_ecn_negotiated" -eq 1 ]; then
    pass "ECN Stage 2 (TCP ECN negotiation): 'ecn' flag observed on active socket via ss -ti"
  else
    fail "ECN Stage 2 (TCP ECN negotiation): 'ecn' flag NOT observed via ss -ti (verify tcp_ecn=1 and probe duration)"
  fi

  # Stage 3: Bottleneck HTB/RED congestion
  info "Bottleneck deltas: RED sent=${red_sent_delta}B, HTB overlimits=${htb_over_delta}, RED early=${red_early_delta}, RED marked=${red_marked_delta}, RED dropped=${red_dropped_delta}"
  if [ "$red_sent_delta" -ge $((FAN_IN * PROBE_BYTES)) ] && [ "$htb_over_delta" -gt 0 ]; then
    pass "ECN Stage 3 (Bottleneck congestion): traffic traversed HTB 1:10 -> RED 10: with HTB shaping active (overlimits=${htb_over_delta})"
  else
    fail "ECN Stage 3 (Bottleneck congestion): insufficient bottleneck pressure (RED sent=${red_sent_delta}B, HTB overlimits=${htb_over_delta})"
  fi

  # Stage 4: CE marking at bottleneck RED
  if [ "$red_marked_delta" -gt 0 ]; then
    pass "ECN Stage 4 (Bottleneck CE marking): RED marked delta=${red_marked_delta} packets"
  else
    fail "ECN Stage 4 (Bottleneck CE marking): RED marked delta=0 (increase --burst-bytes or lower --red-min)"
  fi

  # Stage 5: Receiver observation of CE-marked packets
  info "Receiver observation deltas: ig-agg TCPECNSeen=${agg_ecn_seen_delta} (before=${agg_ecn_seen_before}, after=${agg_ecn_seen_after}), sender ss ecnseen=${ss_ecnseen_flag}"
  if [ "$agg_ecn_seen_delta" -gt 0 ]; then
    pass "ECN Stage 5 (Receiver CE observation): ig-agg TCPECNSeen delta=${agg_ecn_seen_delta}"
  else
    fail "ECN Stage 5 (Receiver CE observation): ig-agg TCPECNSeen delta=0 (CE packets not observed at receiver)"
  fi

  rm -rf "$probe_tmp"
  trap - EXIT
fi

if [ "$failures" -gt 0 ]; then
  echo "Validation finished with ${failures} failure(s)." >&2
  exit 1
fi
echo "All executed Phase 1 validation checks passed."
