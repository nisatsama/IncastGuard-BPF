#!/usr/bin/env bash
# IncastGuard-BPF Phase 0 Read-Only Environment Audit
#
# Strictly read-only: never loads kernel modules, never creates namespaces or
# interfaces, never loads BPF programs, and never modifies host sysctls,
# routes, or qdiscs.
#
# Explicitly distinguishes five independent capability dimensions:
#   1. BTF availability (/sys/kernel/btf/vmlinux)
#   2. BPF syscall availability (read-only BPF_PROG_GET_NEXT_ID probe)
#   3. TCP congestion-control availability (cubic, bbr, dctcp + tcp_ecn)
#   4. Traffic-control qdisc availability (tc netlink + sch_fq/htb/red/netem)
#   5. Actual struct_ops loading (ALWAYS struct_ops_load_verified: false here)
#
# Exit codes:
#   0 - Native Linux kernel satisfies static Phase 0 checks
#       (struct_ops_load_verified remains false until real load test on VM)
#   2 - Unsupported kernel or sandbox environment
#   3 - Native Linux detected, but required toolchain, CC, or qdiscs missing

set -euo pipefail

OUTPUT_JSON=0
if [ "${1:-}" = "--json" ]; then
  OUTPUT_JSON=1
elif [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  echo "Usage: $0 [--json]"
  echo "Strictly read-only Phase 0 environment audit for IncastGuard-BPF."
  exit 0
elif [ -n "${1:-}" ]; then
  echo "Unknown argument: $1" >&2
  echo "Usage: $0 [--json]" >&2
  exit 1
fi

# Override hooks exist solely for deterministic unit tests of classification logic
KERNEL_RELEASE="${IG_TEST_KERNEL_RELEASE:-$(uname -r)}"
KERNEL_ARCH="${IG_TEST_ARCH:-$(uname -m)}"
OS_PRETTY="${IG_TEST_OS_PRETTY:-$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || echo unknown)}"
UID_VAL="${IG_TEST_UID:-$(id -u)}"

is_gvisor=0
case "${KERNEL_RELEASE,,}" in
  *gvisor*) is_gvisor=1 ;;
esac

# ---------------------------------------------------------------------------
# 1. BTF availability
# ---------------------------------------------------------------------------
has_btf=0
if [ -n "${IG_TEST_HAS_BTF:-}" ]; then
  has_btf="${IG_TEST_HAS_BTF}"
elif [ -r /sys/kernel/btf/vmlinux ]; then
  has_btf=1
fi

has_bpffs=0
if [ -n "${IG_TEST_HAS_BPFFS:-}" ]; then
  has_bpffs="${IG_TEST_HAS_BPFFS}"
elif [ -d /sys/fs/bpf ]; then
  has_bpffs=1
fi

# ---------------------------------------------------------------------------
# 2. BPF syscall availability (strictly read-only BPF_PROG_GET_NEXT_ID probe)
# ---------------------------------------------------------------------------
bpf_syscall_status="unknown"
bpf_syscall_available=0
bpf_syscall_detail="probe not executed"

if [ -n "${IG_TEST_BPF_SYSCALL:-}" ]; then
  bpf_syscall_status="${IG_TEST_BPF_SYSCALL}"
  bpf_syscall_detail="injected-test-fixture"
  if [ "$bpf_syscall_status" = "available" ] || [ "$bpf_syscall_status" = "available_requires_privilege" ]; then
    bpf_syscall_available=1
  else
    bpf_syscall_available=0
  fi
elif command -v python3 >/dev/null 2>&1; then
  probe_line="$(python3 -c '
import ctypes, errno, os, platform
arch = platform.machine()
sys_bpf = {"x86_64": 321, "aarch64": 280}.get(arch)
if sys_bpf is None:
    print(f"unknown|unsupported arch mapping: {arch}")
else:
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    # BPF_PROG_GET_NEXT_ID (cmd=11) with 12-byte zeroed attr is strictly read-only
    attr = ctypes.create_string_buffer(12)
    ret = libc.syscall(sys_bpf, 11, attr, 12)
    err = ctypes.get_errno()
    if ret == 0:
        print("available|BPF_PROG_GET_NEXT_ID returned 0")
    elif err == errno.ENOENT:
        print("available|BPF_PROG_GET_NEXT_ID returned ENOENT (syscall active, 0 progs)")
    elif err == errno.EPERM:
        print("available_requires_privilege|BPF_PROG_GET_NEXT_ID returned EPERM (syscall active, requires CAP_BPF/root)")
    elif err in (errno.ENOSYS, errno.EINVAL):
        print(f"unsupported|BPF_PROG_GET_NEXT_ID returned errno={err} ({os.strerror(err)})")
    else:
        print(f"unknown|BPF_PROG_GET_NEXT_ID returned errno={err} ({os.strerror(err)})")
' 2>&1 || echo "unknown|python3 probe failed")"
  bpf_syscall_status="${probe_line%%|*}"
  bpf_syscall_detail="${probe_line#*|}"
  if [ "$bpf_syscall_status" = "available" ] || [ "$bpf_syscall_status" = "available_requires_privilege" ]; then
    bpf_syscall_available=1
  else
    bpf_syscall_available=0
  fi
else
  bpf_syscall_status="unknown"
  bpf_syscall_detail="python3 not available for read-only syscall probe"
fi

# ---------------------------------------------------------------------------
# 3. TCP congestion-control & ECN sysctl availability (read-only)
# ---------------------------------------------------------------------------
has_tcp_ecn_sysctl=0
tcp_ecn_val="missing"
if [ -n "${IG_TEST_TCP_ECN:-}" ]; then
  if [ "${IG_TEST_TCP_ECN}" != "missing" ]; then
    has_tcp_ecn_sysctl=1
    tcp_ecn_val="${IG_TEST_TCP_ECN}"
  fi
elif [ -r /proc/sys/net/ipv4/tcp_ecn ]; then
  has_tcp_ecn_sysctl=1
  tcp_ecn_val="$(cat /proc/sys/net/ipv4/tcp_ecn 2>/dev/null || echo unreadable)"
fi

if [ -n "${IG_TEST_TCP_CC:-}" ]; then
  tcp_available_cc="${IG_TEST_TCP_CC}"
else
  tcp_available_cc="$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || echo unavailable)"
fi

check_cc_state() {
  local algo="$1"
  local mod="tcp_${algo}"
  case " ${tcp_available_cc} " in
    *" ${algo} "*)
      echo "loaded"
      return 0
      ;;
  esac
  if [ -n "${IG_TEST_CC_LOADABLE:-}" ]; then
    case " ${IG_TEST_CC_LOADABLE} " in
      *" ${algo} "*)
        echo "loadable_module"
        return 0
        ;;
    esac
    echo "missing"
    return 0
  fi
  if command -v modinfo >/dev/null 2>&1 && modinfo "$mod" >/dev/null 2>&1; then
    echo "loadable_module"
    return 0
  fi
  echo "missing"
}

cc_cubic_state="$(check_cc_state cubic)"
cc_bbr_state="$(check_cc_state bbr)"
cc_dctcp_state="$(check_cc_state dctcp)"

missing_cc=()
loadable_only_cc=()
for pair in "cubic:${cc_cubic_state}" "bbr:${cc_bbr_state}" "dctcp:${cc_dctcp_state}"; do
  algo="${pair%%:*}"
  st="${pair#*:}"
  if [ "$st" = "missing" ]; then
    missing_cc+=("$algo")
  elif [ "$st" = "loadable_module" ]; then
    loadable_only_cc+=("$algo")
  fi
done

# ---------------------------------------------------------------------------
# 4. Traffic-control qdisc availability (read-only)
# ---------------------------------------------------------------------------
tc_supported=0
tc_probe_note=""
if [ -n "${IG_TEST_TC_SUPPORTED:-}" ]; then
  tc_supported="${IG_TEST_TC_SUPPORTED}"
  tc_probe_note="injected-test-fixture"
elif command -v tc >/dev/null 2>&1; then
  if tc_out="$(tc qdisc show 2>&1)"; then
    tc_supported=1
    tc_probe_note="tc qdisc show succeeded"
  else
    tc_supported=0
    tc_probe_note="$(printf '%s' "$tc_out" | tr '\n' ' ' | sed 's/  */ /g')"
  fi
else
  tc_supported=0
  tc_probe_note="tc binary not found"
fi

check_qdisc_state() {
  local mod="$1"
  local cfg_sym="$2"
  if [ -n "${IG_TEST_QDISCS_PRESENT:-}" ]; then
    case " ${IG_TEST_QDISCS_PRESENT} " in
      *" ${mod} "*) echo "available"; return 0 ;;
      *) echo "missing"; return 0 ;;
    esac
  fi
  if [ "$is_gvisor" -eq 1 ] || [ "$tc_supported" -ne 1 ]; then
    echo "unsupported"
    return 0
  fi
  if [ -r /proc/modules ] && grep -q "^${mod} " /proc/modules 2>/dev/null; then
    echo "available"
    return 0
  fi
  if command -v modinfo >/dev/null 2>&1 && modinfo "$mod" >/dev/null 2>&1; then
    echo "available"
    return 0
  fi
  if [ -r "/boot/config-${KERNEL_RELEASE}" ] && grep -qE "^${cfg_sym}=(y|m)$" "/boot/config-${KERNEL_RELEASE}" 2>/dev/null; then
    echo "available"
    return 0
  fi
  echo "missing"
}

qdisc_fq_state="$(check_qdisc_state sch_fq CONFIG_NET_SCH_FQ)"
qdisc_htb_state="$(check_qdisc_state sch_htb CONFIG_NET_SCH_HTB)"
qdisc_red_state="$(check_qdisc_state sch_red CONFIG_NET_SCH_RED)"
qdisc_netem_state="$(check_qdisc_state sch_netem CONFIG_NET_SCH_NETEM)"

missing_qdiscs=()
for pair in "sch_fq:${qdisc_fq_state}" "sch_htb:${qdisc_htb_state}" "sch_red:${qdisc_red_state}" "sch_netem:${qdisc_netem_state}"; do
  q="${pair%%:*}"
  st="${pair#*:}"
  if [ "$st" != "available" ]; then
    missing_qdiscs+=("$q")
  fi
done

# ---------------------------------------------------------------------------
# Headers & user-space toolchain
# ---------------------------------------------------------------------------
has_libbpf_h=0
if [ -n "${IG_TEST_HAS_LIBBPF_H:-}" ]; then
  has_libbpf_h="${IG_TEST_HAS_LIBBPF_H}"
elif [ -r /usr/include/bpf/libbpf.h ]; then
  has_libbpf_h=1
fi

has_kernel_headers=0
if [ -n "${IG_TEST_HAS_KERNEL_HEADERS:-}" ]; then
  has_kernel_headers="${IG_TEST_HAS_KERNEL_HEADERS}"
elif [ -d "/lib/modules/${KERNEL_RELEASE}/build" ]; then
  has_kernel_headers=1
fi

check_tool() {
  local tool="$1"
  if [ -n "${IG_TEST_TOOLS_PRESENT:-}" ]; then
    case " ${IG_TEST_TOOLS_PRESENT} " in
      *" ${tool} "*) return 0 ;;
      *) return 1 ;;
    esac
  fi
  command -v "$tool" >/dev/null 2>&1
}

REQUIRED_TOOLS=(gcc clang llvm-strip bpftool make pkg-config ip tc ethtool python3 git)
missing_tools=()
present_tools=()
for t in "${REQUIRED_TOOLS[@]}"; do
  if check_tool "$t"; then
    present_tools+=("$t")
  else
    missing_tools+=("$t")
  fi
done

# ---------------------------------------------------------------------------
# Classification: unsupported_environment (2) vs missing_dependencies (3) vs ready_static_checks (0)
# Note: struct_ops_load_verified is ALWAYS false in this read-only audit.
# ---------------------------------------------------------------------------
unsupported_reasons=()
if [ "$is_gvisor" -eq 1 ]; then
  unsupported_reasons+=("gVisor sandbox kernel detected (${KERNEL_RELEASE}); native Linux kernel required")
fi
if [ "$has_btf" -ne 1 ]; then
  unsupported_reasons+=("/sys/kernel/btf/vmlinux unavailable (CONFIG_DEBUG_INFO_BTF required)")
fi
if [ "$bpf_syscall_available" -ne 1 ]; then
  unsupported_reasons+=("BPF syscall unavailable (${bpf_syscall_status}: ${bpf_syscall_detail})")
fi
if [ "$tc_supported" -ne 1 ]; then
  unsupported_reasons+=("tc netlink qdisc query unsupported (${tc_probe_note})")
fi
if [ "$has_tcp_ecn_sysctl" -ne 1 ]; then
  unsupported_reasons+=("/proc/sys/net/ipv4/tcp_ecn sysctl absent")
fi

missing_dep_reasons=()
if [ "${#missing_tools[@]}" -gt 0 ]; then
  missing_dep_reasons+=("Missing tools: ${missing_tools[*]}")
fi
if [ "$has_libbpf_h" -ne 1 ]; then
  missing_dep_reasons+=("Missing /usr/include/bpf/libbpf.h (install libbpf-dev)")
fi
if [ "$has_kernel_headers" -ne 1 ]; then
  missing_dep_reasons+=("Missing /lib/modules/${KERNEL_RELEASE}/build (install linux-headers)")
fi
if [ "${#missing_cc[@]}" -gt 0 ]; then
  missing_dep_reasons+=("TCP CC algorithms unavailable: ${missing_cc[*]}")
fi
if [ "${#loadable_only_cc[@]}" -gt 0 ]; then
  missing_dep_reasons+=("TCP CC modules loadable but not currently loaded: ${loadable_only_cc[*]}")
fi
if [ "${#missing_qdiscs[@]}" -gt 0 ] && [ "$tc_supported" -eq 1 ]; then
  missing_dep_reasons+=("Required qdiscs missing: ${missing_qdiscs[*]}")
fi

status="ready_static_checks"
exit_code=0
if [ "${#unsupported_reasons[@]}" -gt 0 ]; then
  status="unsupported_environment"
  exit_code=2
elif [ "${#missing_dep_reasons[@]}" -gt 0 ]; then
  status="missing_dependencies"
  exit_code=3
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

json_array() {
  local first=1
  printf '['
  for item in "$@"; do
    if [ "$first" -eq 0 ]; then
      printf ', '
    fi
    printf '"%s"' "$(json_escape "$item")"
    first=0
  done
  printf ']'
}

if [ "$OUTPUT_JSON" -eq 1 ]; then
  printf '{\n'
  printf '  "status": "%s",\n' "$status"
  printf '  "exit_code": %d,\n' "$exit_code"
  printf '  "read_only": true,\n'
  printf '  "struct_ops_load_verified": false,\n'
  printf '  "system": {\n'
  printf '    "os": "%s",\n' "$(json_escape "$OS_PRETTY")"
  printf '    "kernel_release": "%s",\n' "$(json_escape "$KERNEL_RELEASE")"
  printf '    "arch": "%s",\n' "$(json_escape "$KERNEL_ARCH")"
  printf '    "uid": %s,\n' "$UID_VAL"
  printf '    "is_gvisor": %s\n' "$([ "$is_gvisor" -eq 1 ] && echo true || echo false)"
  printf '  },\n'
  printf '  "capabilities": {\n'
  printf '    "btf": {\n'
  printf '      "available": %s,\n' "$([ "$has_btf" -eq 1 ] && echo true || echo false)"
  printf '      "path": "/sys/kernel/btf/vmlinux",\n'
  printf '      "bpffs_dir_present": %s\n' "$([ "$has_bpffs" -eq 1 ] && echo true || echo false)"
  printf '    },\n'
  printf '    "bpf_syscall": {\n'
  printf '      "available": %s,\n' "$([ "$bpf_syscall_available" -eq 1 ] && echo true || echo false)"
  printf '      "status": "%s",\n' "$(json_escape "$bpf_syscall_status")"
  printf '      "detail": "%s"\n' "$(json_escape "$bpf_syscall_detail")"
  printf '    },\n'
  printf '    "tcp_congestion_control": {\n'
  printf '      "ecn_sysctl_present": %s,\n' "$([ "$has_tcp_ecn_sysctl" -eq 1 ] && echo true || echo false)"
  printf '      "ecn_value": "%s",\n' "$(json_escape "$tcp_ecn_val")"
  printf '      "available_sysctl": "%s",\n' "$(json_escape "$tcp_available_cc")"
  printf '      "cubic": "%s",\n' "$cc_cubic_state"
  printf '      "bbr": "%s",\n' "$cc_bbr_state"
  printf '      "dctcp": "%s"\n' "$cc_dctcp_state"
  printf '    },\n'
  printf '    "qdisc": {\n'
  printf '      "tc_netlink_supported": %s,\n' "$([ "$tc_supported" -eq 1 ] && echo true || echo false)"
  printf '      "tc_probe_detail": "%s",\n' "$(json_escape "$tc_probe_note")"
  printf '      "sch_fq": "%s",\n' "$qdisc_fq_state"
  printf '      "sch_htb": "%s",\n' "$qdisc_htb_state"
  printf '      "sch_red": "%s",\n' "$qdisc_red_state"
  printf '      "sch_netem": "%s"\n' "$qdisc_netem_state"
  printf '    },\n'
  printf '    "struct_ops_loading": {\n'
  printf '      "verified": false,\n'
  printf '      "status": "unverified_requires_real_load_test",\n'
  printf '      "note": "Read-only audit never marks struct_ops verified based on BTF, BPF syscall, or bpftool alone; requires loading a minimal real tcp_congestion_ops program on the target kernel."\n'
  printf '    }\n'
  printf '  },\n'
  printf '  "headers": {\n'
  printf '    "libbpf_header": %s,\n' "$([ "$has_libbpf_h" -eq 1 ] && echo true || echo false)"
  printf '    "kernel_headers": %s\n' "$([ "$has_kernel_headers" -eq 1 ] && echo true || echo false)"
  printf '  },\n'
  printf '  "present_tools": '
  if [ "${#present_tools[@]}" -gt 0 ]; then json_array "${present_tools[@]}"; else printf '[]'; fi
  printf ',\n'
  printf '  "missing_tools": '
  if [ "${#missing_tools[@]}" -gt 0 ]; then json_array "${missing_tools[@]}"; else printf '[]'; fi
  printf ',\n'
  printf '  "unsupported_reasons": '
  if [ "${#unsupported_reasons[@]}" -gt 0 ]; then json_array "${unsupported_reasons[@]}"; else printf '[]'; fi
  printf ',\n'
  printf '  "missing_dependency_reasons": '
  if [ "${#missing_dep_reasons[@]}" -gt 0 ]; then json_array "${missing_dep_reasons[@]}"; else printf '[]'; fi
  printf '\n}\n'
  exit "$exit_code"
fi

echo "=== IncastGuard-BPF Phase 0 Environment Audit (Strictly Read-Only) ==="
echo "OS                      : ${OS_PRETTY}"
echo "Kernel                  : ${KERNEL_RELEASE} (${KERNEL_ARCH})"
echo "UID                     : ${UID_VAL}"
echo "gVisor sandbox          : $([ "$is_gvisor" -eq 1 ] && echo YES || echo no)"
echo ""
echo "1. BTF availability     : $([ "$has_btf" -eq 1 ] && echo AVAILABLE || echo MISSING) (/sys/kernel/btf/vmlinux; bpffs dir: $([ "$has_bpffs" -eq 1 ] && echo present || echo missing))"
echo "2. BPF syscall          : ${bpf_syscall_status} (${bpf_syscall_detail})"
echo "3. TCP congestion ctrl  : cubic=${cc_cubic_state}, bbr=${cc_bbr_state}, dctcp=${cc_dctcp_state} (tcp_ecn=${tcp_ecn_val})"
echo "4. Qdisc availability   : tc_netlink=$([ "$tc_supported" -eq 1 ] && echo OK || echo UNSUPPORTED); sch_fq=${qdisc_fq_state}, sch_htb=${qdisc_htb_state}, sch_red=${qdisc_red_state}, sch_netem=${qdisc_netem_state}"
echo "5. struct_ops loading   : UNVERIFIED (struct_ops_load_verified=false; requires real tcp_congestion_ops load test)"
echo ""
echo "Headers                 : libbpf.h=$([ "$has_libbpf_h" -eq 1 ] && echo OK || echo MISSING), kernel_headers=$([ "$has_kernel_headers" -eq 1 ] && echo OK || echo MISSING)"
echo "Tools present           : ${present_tools[*]:-none}"
echo "Tools missing           : ${missing_tools[*]:-none}"
echo ""
echo "Verdict                 : ${status} (exit ${exit_code})"

if [ "${#unsupported_reasons[@]}" -gt 0 ]; then
  echo ""
  echo "Unsupported Environment Blockers:"
  for r in "${unsupported_reasons[@]}"; do
    echo "  - $r"
  done
fi

if [ "${#missing_dep_reasons[@]}" -gt 0 ]; then
  echo ""
  echo "Missing Dependencies / Unloaded Modules:"
  for r in "${missing_dep_reasons[@]}"; do
    echo "  - $r"
  done
fi

exit "$exit_code"
