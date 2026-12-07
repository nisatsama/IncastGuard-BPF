#!/usr/bin/env bash
# Safely tear down ONLY IncastGuard-BPF ("ig-") network namespaces and any
# orphaned "ig-" veth links left in the root namespace after partial setup failure.
#
# Never modifies host routes, firewall rules, default qdiscs, or unrelated interfaces.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

QUIET=0
STATE_FILE=""

usage() {
  cat <<'EOF'
Usage: cleanup_topology.sh [--quiet] [--state-file PATH]

Safely removes only IncastGuard-BPF namespaces matching ^ig-(sender-[0-9]+|tor|agg)$
and orphaned root-namespace links matching ^ig-(s[0-9]+-eth0|t-s[0-9]+|tor-agg|agg-tor)$.
Idempotent: exits 0 even if no project resources exist.
Requires root privileges (run with sudo).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --quiet|-q)
      QUIET=1
      shift
      ;;
    --state-file)
      STATE_FILE="${2:-}"
      if [ -z "$STATE_FILE" ]; then
        echo "ERROR: --state-file requires a path" >&2
        exit 1
      fi
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

log() {
  if [ "$QUIET" -eq 0 ]; then
    echo "$*"
  fi
}

ig_require_root
ig_require_cmd ip

removed_ns=0
removed_links=0

# 1. Delete project-owned network namespaces (deleting a netns automatically
#    removes veth pairs whose peer lives inside that namespace).
mapfile -t namespaces < <(ig_list_project_namespaces)
for ns in "${namespaces[@]}"; do
  [ -z "$ns" ] && continue
  if [[ ! "$ns" =~ $IG_NS_REGEX ]]; then
    echo "SAFETY ABORT: refusing to delete non-project namespace '$ns'" >&2
    exit 1
  fi
  if ip netns del "$ns" 2>/dev/null; then
    removed_ns=$((removed_ns + 1))
    log "Deleted namespace: $ns"
  fi
done

# 2. Delete any orphaned project-owned veth interfaces remaining in root netns
#    (for example, if a prior setup failed before moving peers into namespaces).
mapfile -t orphan_links < <(ig_list_orphaned_host_links)
for link in "${orphan_links[@]}"; do
  [ -z "$link" ] && continue
  if [[ ! "$link" =~ $IG_IF_REGEX ]]; then
    echo "SAFETY ABORT: refusing to delete non-project interface '$link'" >&2
    exit 1
  fi
  if ip link show dev "$link" >/dev/null 2>&1; then
    ip link del dev "$link" 2>/dev/null || true
    removed_links=$((removed_links + 1))
    log "Deleted orphaned link: $link"
  fi
done

if [ -n "$STATE_FILE" ] && [ -f "$STATE_FILE" ]; then
  rm -f "$STATE_FILE"
  log "Removed state manifest: $STATE_FILE"
fi

log "Cleanup complete (namespaces removed: ${removed_ns}, orphaned links removed: ${removed_links})."
