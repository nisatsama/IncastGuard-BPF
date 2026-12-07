import json
import os
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
AUDIT_SCRIPT = REPO_ROOT / "scripts" / "setup" / "check_environment.sh"


def run_audit(extra_env=None, args=None):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    cmd = ["bash", str(AUDIT_SCRIPT)] + (args or ["--json"])
    return subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)


class TestCheckEnvironmentScript(unittest.TestCase):
    def test_script_exists(self):
        self.assertTrue(AUDIT_SCRIPT.is_file(), f"Missing {AUDIT_SCRIPT}")

    def test_live_workspace_audit_is_read_only_and_honest(self):
        """Smoke test against the live workspace environment (strictly read-only)."""
        res = run_audit(args=["--json"])
        self.assertIn(res.returncode, (0, 2, 3), f"Unexpected exit code: {res.returncode}, stderr={res.stderr}")
        payload = json.loads(res.stdout)
        self.assertTrue(payload["read_only"])
        self.assertFalse(payload["struct_ops_load_verified"])
        self.assertFalse(payload["capabilities"]["struct_ops_loading"]["verified"])
        self.assertEqual(payload["exit_code"], res.returncode)
        if payload["system"]["is_gvisor"]:
            self.assertEqual(res.returncode, 2)
            self.assertEqual(payload["status"], "unsupported_environment")
            self.assertFalse(payload["capabilities"]["btf"]["available"])
            self.assertFalse(payload["capabilities"]["bpf_syscall"]["available"])
            self.assertEqual(payload["capabilities"]["bpf_syscall"]["status"], "unsupported")
            self.assertFalse(payload["capabilities"]["qdisc"]["tc_netlink_supported"])

    def test_ubuntu_2404_ready_never_marks_struct_ops_verified(self):
        """Even when BTF, BPF syscall, bpftool, CC, and qdiscs all exist, struct_ops_load_verified stays false."""
        res = run_audit(
            extra_env={
                "IG_TEST_OS_PRETTY": "Ubuntu 24.04.1 LTS",
                "IG_TEST_KERNEL_RELEASE": "6.8.0-45-generic",
                "IG_TEST_ARCH": "x86_64",
                "IG_TEST_UID": "0",
                "IG_TEST_HAS_BTF": "1",
                "IG_TEST_HAS_BPFFS": "1",
                "IG_TEST_BPF_SYSCALL": "available",
                "IG_TEST_HAS_LIBBPF_H": "1",
                "IG_TEST_HAS_KERNEL_HEADERS": "1",
                "IG_TEST_TCP_ECN": "2",
                "IG_TEST_TCP_CC": "reno cubic bbr dctcp",
                "IG_TEST_TC_SUPPORTED": "1",
                "IG_TEST_QDISCS_PRESENT": "sch_fq sch_htb sch_red sch_netem",
                "IG_TEST_TOOLS_PRESENT": "gcc clang llvm-strip bpftool make pkg-config ip tc ethtool python3 git",
            }
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["status"], "ready_static_checks")
        self.assertTrue(payload["capabilities"]["btf"]["available"])
        self.assertTrue(payload["capabilities"]["bpf_syscall"]["available"])
        self.assertEqual(payload["capabilities"]["tcp_congestion_control"]["dctcp"], "loaded")
        self.assertEqual(payload["capabilities"]["qdisc"]["sch_fq"], "available")
        self.assertEqual(payload["capabilities"]["qdisc"]["sch_htb"], "available")
        self.assertEqual(payload["capabilities"]["qdisc"]["sch_red"], "available")
        self.assertFalse(payload["struct_ops_load_verified"])
        self.assertFalse(payload["capabilities"]["struct_ops_loading"]["verified"])
        self.assertEqual(
            payload["capabilities"]["struct_ops_loading"]["status"],
            "unverified_requires_real_load_test",
        )

    def test_ubuntu_2404_distinguishes_loadable_cc_and_missing_qdisc(self):
        """Fixture verifying exit 3 when CC modules are loadable-not-loaded or qdisc/tools missing."""
        res = run_audit(
            extra_env={
                "IG_TEST_OS_PRETTY": "Ubuntu 24.04.1 LTS",
                "IG_TEST_KERNEL_RELEASE": "6.8.0-45-generic",
                "IG_TEST_ARCH": "x86_64",
                "IG_TEST_UID": "1000",
                "IG_TEST_HAS_BTF": "1",
                "IG_TEST_HAS_BPFFS": "1",
                "IG_TEST_BPF_SYSCALL": "available_requires_privilege",
                "IG_TEST_HAS_LIBBPF_H": "0",
                "IG_TEST_HAS_KERNEL_HEADERS": "1",
                "IG_TEST_TCP_ECN": "2",
                "IG_TEST_TCP_CC": "reno cubic",
                "IG_TEST_CC_LOADABLE": "bbr dctcp",
                "IG_TEST_TC_SUPPORTED": "1",
                "IG_TEST_QDISCS_PRESENT": "sch_fq sch_htb sch_netem",
                "IG_TEST_TOOLS_PRESENT": "gcc make ip tc python3 git",
            }
        )
        self.assertEqual(res.returncode, 3, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["status"], "missing_dependencies")
        self.assertTrue(payload["capabilities"]["bpf_syscall"]["available"])
        self.assertEqual(payload["capabilities"]["tcp_congestion_control"]["cubic"], "loaded")
        self.assertEqual(payload["capabilities"]["tcp_congestion_control"]["bbr"], "loadable_module")
        self.assertEqual(payload["capabilities"]["tcp_congestion_control"]["dctcp"], "loadable_module")
        self.assertEqual(payload["capabilities"]["qdisc"]["sch_red"], "missing")
        self.assertEqual(payload["unsupported_reasons"], [])
        self.assertFalse(payload["struct_ops_load_verified"])

    def test_btf_present_but_bpf_syscall_unsupported_returns_exit_2(self):
        """Fixture verifying BTF and BPF syscall are tracked independently."""
        res = run_audit(
            extra_env={
                "IG_TEST_OS_PRETTY": "Ubuntu 24.04.1 LTS",
                "IG_TEST_KERNEL_RELEASE": "6.8.0-custom",
                "IG_TEST_ARCH": "x86_64",
                "IG_TEST_UID": "0",
                "IG_TEST_HAS_BTF": "1",
                "IG_TEST_HAS_BPFFS": "0",
                "IG_TEST_BPF_SYSCALL": "unsupported",
                "IG_TEST_HAS_LIBBPF_H": "1",
                "IG_TEST_HAS_KERNEL_HEADERS": "1",
                "IG_TEST_TCP_ECN": "2",
                "IG_TEST_TCP_CC": "reno cubic bbr dctcp",
                "IG_TEST_TC_SUPPORTED": "1",
                "IG_TEST_QDISCS_PRESENT": "sch_fq sch_htb sch_red sch_netem",
                "IG_TEST_TOOLS_PRESENT": "gcc clang llvm-strip bpftool make pkg-config ip tc ethtool python3 git",
            }
        )
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["status"], "unsupported_environment")
        self.assertTrue(payload["capabilities"]["btf"]["available"])
        self.assertFalse(payload["capabilities"]["bpf_syscall"]["available"])
        self.assertFalse(payload["struct_ops_load_verified"])

    def test_simulated_gvisor_unsupported_environment(self):
        """Fixture verifying exit 2 for gVisor sandbox."""
        res = run_audit(
            extra_env={
                "IG_TEST_OS_PRETTY": "Debian GNU/Linux 12 (bookworm)",
                "IG_TEST_KERNEL_RELEASE": "4.19.0-gvisor",
                "IG_TEST_ARCH": "x86_64",
                "IG_TEST_UID": "0",
                "IG_TEST_HAS_BTF": "0",
                "IG_TEST_HAS_BPFFS": "0",
                "IG_TEST_BPF_SYSCALL": "unsupported",
                "IG_TEST_HAS_LIBBPF_H": "0",
                "IG_TEST_HAS_KERNEL_HEADERS": "0",
                "IG_TEST_TCP_ECN": "missing",
                "IG_TEST_TCP_CC": "reno",
                "IG_TEST_TC_SUPPORTED": "0",
                "IG_TEST_TOOLS_PRESENT": "gcc make ip tc python3 git",
            }
        )
        self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
        payload = json.loads(res.stdout)
        self.assertEqual(payload["status"], "unsupported_environment")
        self.assertTrue(payload["system"]["is_gvisor"])
        self.assertGreaterEqual(len(payload["unsupported_reasons"]), 4)
        self.assertFalse(payload["struct_ops_load_verified"])


if __name__ == "__main__":
    unittest.main()
