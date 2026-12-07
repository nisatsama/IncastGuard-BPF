#!/usr/bin/env bash
# Shared constants, naming helpers, IP plan, and validation utilities for
# IncastGuard-BPF Phase 1 topology management.
#
# Bottleneck qdisc hierarchy uses classful HTB -> rate-limited class 1:10 -> RED (ECN):
#   root handle 1: htb default 10
#   parent 1: classid 1:10 htb rate <R>mbit ceil <R>mbit burst <B> cburst <B>
#   parent 1:10 handle 10: red limit <L> min <MIN> max <MAX> avpkt <AVPKT> burst <RB> bandwidth <R>mbit probability <P> ecn
#
# All created namespaces and interfaces strictly use the "ig-" prefix and
# obey Linux's 15-character IFNAMSIZ interface-name limit.

set -euo pipefail

IG_PREFIX="ig-"
IG_TOR_NS="${IG_PREFIX}tor"
IG_AGG_NS="${IG_PREFIX}agg"
IG_TOR_AGG_IF="${IG_PREFIX}tor-agg"
IG_AGG_TOR_IF="${IG_PREFIX}agg-tor"
IG_BOTTLENECK_SUBNET="10.201.0.0/30"
IG_TOR_AGG_IP="10.201.0.1"
IG_AGG_IP="10.201.0.2"
IG_SENDER_SUPERNET="10.200.0.0/16"

# Classful HTB handles for bottleneck egress (ig-tor-agg)
IG_HTB_ROOT_HANDLE="1:"
IG_HTB_CLASS_ID="1:10"
IG_HTB_DEFAULT_CLASS="10"
IG_RED_LEAF_HANDLE="10:"

# Safe regexes matching ONLY project-owned resources
IG_NS_REGEX='^ig-(sender-[0-9]+|tor|agg)$'
IG_IF_REGEX='^ig-(s[0-9]+-eth0|t-s[0-9]+|tor-agg|agg-tor)$'

ig_sender_ns() {
  local idx="$1"
  printf '%ssender-%s\n' "$IG_PREFIX" "$idx"
}

ig_sender_if() {
  local idx="$1"
  printf '%ss%s-eth0\n' "$IG_PREFIX" "$idx"
}

ig_tor_sender_if() {
  local idx="$1"
  printf '%st-s%s\n' "$IG_PREFIX" "$idx"
}

ig_tor_sender_ip() {
  local idx="$1"
  printf '10.200.%s.1\n' "$idx"
}

ig_sender_ip() {
  local idx="$1"
  printf '10.200.%s.2\n' "$idx"
}

ig_sender_subnet() {
  local idx="$1"
  printf '10.200.%s.0/30\n' "$idx"
}

ig_validate_ifname() {
  local name="$1"
  if [[ ! "$name" =~ ^ig- ]]; then
    echo "ERROR: interface name '$name' missing mandatory 'ig-' prefix" >&2
    return 1
  fi
  if [ "${#name}" -gt 15 ]; then
    echo "ERROR: interface name '$name' exceeds Linux 15-char IFNAMSIZ limit (${#name} chars)" >&2
    return 1
  fi
}

ig_is_positive_int() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

ig_is_nonneg_number() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]
}

ig_validate_topology_params() {
  local fan_in="$1"
  local rate_mbit="$2"
  local rtt_ms="$3"
  local queue_limit="$4"
  local red_min="$5"
  local red_max="$6"
  local red_prob="$7"
  local htb_burst="$8"
  local sender_qdisc="$9"
  local ecn_mode="${10}"
  local red_burst_override="${11:-auto}"

  if ! ig_is_positive_int "$fan_in" || [ "$fan_in" -lt 1 ] || [ "$fan_in" -gt 250 ]; then
    echo "ERROR: --fan-in must be an integer between 1 and 250 (got '$fan_in')" >&2
    return 1
  fi

  if ! ig_is_positive_int "$rate_mbit"; then
    echo "ERROR: --rate-mbit must be a positive integer (got '$rate_mbit')" >&2
    return 1
  fi

  if ! ig_is_nonneg_number "$rtt_ms"; then
    echo "ERROR: --rtt-ms must be a non-negative number (got '$rtt_ms')" >&2
    return 1
  fi

  if ! ig_is_positive_int "$queue_limit" || ! ig_is_positive_int "$red_min" || ! ig_is_positive_int "$red_max"; then
    echo "ERROR: --queue-limit, --red-min, and --red-max must be positive integers in bytes" >&2
    return 1
  fi

  if [ "$red_min" -ge "$red_max" ]; then
    echo "ERROR: --red-min ($red_min) must be strictly less than --red-max ($red_max)" >&2
    return 1
  fi

  if [ "$red_max" -gt "$queue_limit" ]; then
    echo "ERROR: --red-max ($red_max) must be <= --queue-limit ($queue_limit)" >&2
    return 1
  fi

  if ! ig_is_nonneg_number "$red_prob"; then
    echo "ERROR: --red-prob must be a numeric probability in (0, 1] (got '$red_prob')" >&2
    return 1
  fi

  if ! awk -v p="$red_prob" 'BEGIN { exit !(p > 0 && p <= 1.0) }'; then
    echo "ERROR: --red-prob must be in (0, 1] (got '$red_prob')" >&2
    return 1
  fi

  if ! ig_is_positive_int "$htb_burst" || [ "$htb_burst" -lt 1600 ]; then
    echo "ERROR: --htb-burst must be an integer >= 1600 bytes (got '$htb_burst')" >&2
    return 1
  fi

  if [ "$red_burst_override" != "auto" ]; then
    if ! ig_is_positive_int "$red_burst_override" || [ "$red_burst_override" -lt 2 ]; then
      echo "ERROR: --red-burst must be 'auto' or an integer >= 2 packets (got '$red_burst_override')" >&2
      return 1
    fi
  fi

  case "$sender_qdisc" in
    default|fq) ;;
    *)
      echo "ERROR: --sender-qdisc must be 'default' or 'fq' (got '$sender_qdisc')" >&2
      return 1
      ;;
  esac

  case "$ecn_mode" in
    0|1|2) ;;
    *)
      echo "ERROR: --ecn must be 0, 1, or 2 (got '$ecn_mode')" >&2
      return 1
      ;;
  esac

  # Verify maximum interface name length for highest sender index
  ig_validate_ifname "$(ig_sender_if "$fan_in")"
  ig_validate_ifname "$(ig_tor_sender_if "$fan_in")"
  ig_validate_ifname "$IG_TOR_AGG_IF"
  ig_validate_ifname "$IG_AGG_TOR_IF"
}

ig_calc_red_burst() {
  # tc-red(8) / iproute2 requires burst (in avpkt units) > min/avpkt;
  # recommended minimum is floor((2*min + max)/(3*avpkt)) + 1 (at least 2).
  local red_min="$1"
  local red_max="$2"
  local avpkt="$3"
  local burst
  burst=$(( (2 * red_min + red_max) / (3 * avpkt) + 1 ))
  if [ "$burst" -lt 2 ]; then
    burst=2
  fi
  printf '%d\n' "$burst"
}

ig_require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: privileged Linux networking operations require root (run with sudo)." >&2
    return 1
  fi
}

ig_require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command '$cmd' not found in PATH" >&2
    return 1
  fi
}

ig_list_project_namespaces() {
  if ! command -v ip >/dev/null 2>&1; then
    return 0
  fi
  ip netns list 2>/dev/null | awk '{print $1}' | grep -E "$IG_NS_REGEX" || true
}

ig_list_orphaned_host_links() {
  if ! command -v ip >/dev/null 2>&1; then
    return 0
  fi
  ip -o link show 2>/dev/null \
    | awk -F': ' '{print $2}' \
    | cut -d'@' -f1 \
    | grep -E "$IG_IF_REGEX" || true
}
