import re
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
COMMON_SH = REPO_ROOT / "scripts" / "topology" / "common.sh"
SETUP_SH = REPO_ROOT / "scripts" / "topology" / "setup_topology.sh"
VALIDATE_SH = REPO_ROOT / "scripts" / "topology" / "validate_topology.sh"
VERIFY_SH = REPO_ROOT / "scripts" / "topology" / "verify_bottleneck.sh"


def run_bash(snippet: str) -> subprocess.CompletedProcess:
    cmd = ["bash", "-euo", "pipefail", "-c", f'source "{COMMON_SH}"; {snippet}']
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


class TestTopologyCommonUnit(unittest.TestCase):
    def test_interface_names_respect_prefix_and_ifnamsiz_limit(self):
        for idx in (1, 4, 8, 16, 32, 64, 250):
            res = run_bash(f'echo "$(ig_sender_ns {idx}) $(ig_sender_if {idx}) $(ig_tor_sender_if {idx})"')
            self.assertEqual(res.returncode, 0, res.stderr)
            ns, s_if, t_if = res.stdout.strip().split()
            self.assertTrue(ns.startswith("ig-"))
            self.assertTrue(s_if.startswith("ig-"))
            self.assertTrue(t_if.startswith("ig-"))
            self.assertLessEqual(len(s_if), 15, f"{s_if} exceeds IFNAMSIZ")
            self.assertLessEqual(len(t_if), 15, f"{t_if} exceeds IFNAMSIZ")

    def test_ip_plan_is_unique_and_non_overlapping(self):
        seen = set()
        for idx in range(1, 33):
            res = run_bash(f'echo "$(ig_tor_sender_ip {idx}) $(ig_sender_ip {idx}) $(ig_sender_subnet {idx})"')
            self.assertEqual(res.returncode, 0, res.stderr)
            tor_ip, sender_ip, subnet = res.stdout.strip().split()
            self.assertEqual(tor_ip, f"10.200.{idx}.1")
            self.assertEqual(sender_ip, f"10.200.{idx}.2")
            self.assertEqual(subnet, f"10.200.{idx}.0/30")
            self.assertNotIn(tor_ip, seen)
            self.assertNotIn(sender_ip, seen)
            seen.add(tor_ip)
            seen.add(sender_ip)
        self.assertNotIn("10.201.0.1", seen)
        self.assertNotIn("10.201.0.2", seen)

    def test_valid_parameters_accepted(self):
        res = run_bash('ig_validate_topology_params 32 200 1.0 150000 30000 45000 1.0 15000 fq 1 auto')
        self.assertEqual(res.returncode, 0, res.stderr)
        res_override = run_bash('ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.0 15000 default 1 25')
        self.assertEqual(res_override.returncode, 0, res_override.stderr)

    def test_invalid_parameters_rejected(self):
        invalid_cases = [
            "ig_validate_topology_params 0 200 1.0 150000 30000 45000 1.0 15000 default 1 auto",
            "ig_validate_topology_params 251 200 1.0 150000 30000 45000 1.0 15000 default 1 auto",
            "ig_validate_topology_params 4 0 1.0 150000 30000 45000 1.0 15000 default 1 auto",
            "ig_validate_topology_params 4 200 -1 150000 30000 45000 1.0 15000 default 1 auto",
            # red_min >= red_max
            "ig_validate_topology_params 4 200 1.0 150000 45000 45000 1.0 15000 default 1 auto",
            # red_max > queue_limit
            "ig_validate_topology_params 4 200 1.0 40000 30000 45000 1.0 15000 default 1 auto",
            # red_prob out of (0, 1]
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 0 15000 default 1 auto",
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.5 15000 default 1 auto",
            # htb_burst < 1600
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.0 1000 default 1 auto",
            # invalid red_burst override
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.0 15000 default 1 1",
            # invalid sender qdisc
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.0 15000 invalid 1 auto",
            # invalid ecn mode
            "ig_validate_topology_params 4 200 1.0 150000 30000 45000 1.0 15000 default 9 auto",
        ]
        for snippet in invalid_cases:
            res = run_bash(snippet)
            self.assertNotEqual(res.returncode, 0, f"Expected failure for: {snippet}")

    def test_cleanup_safety_regex_never_matches_unrelated_resources(self):
        res = run_bash('printf "%s\n%s\n" "$IG_NS_REGEX" "$IG_IF_REGEX"')
        self.assertEqual(res.returncode, 0, res.stderr)
        ns_pat, if_pat = res.stdout.strip().splitlines()
        ns_re = re.compile(ns_pat)
        if_re = re.compile(if_pat)

        for valid_ns in ("ig-tor", "ig-agg", "ig-sender-1", "ig-sender-32"):
            self.assertIsNotNone(ns_re.match(valid_ns), f"Should match {valid_ns}")
        for unrelated_ns in ("default", "docker-1", "my-ig-tor", "ig-tor-prod", "ig-sender-abc", "ig-other"):
            self.assertIsNone(ns_re.match(unrelated_ns), f"Must NOT match {unrelated_ns}")

        for valid_if in ("ig-s1-eth0", "ig-s32-eth0", "ig-t-s1", "ig-t-s32", "ig-tor-agg", "ig-agg-tor"):
            self.assertIsNotNone(if_re.match(valid_if), f"Should match {valid_if}")
        for unrelated_if in ("lo", "eth0", "ens3", "wlan0", "docker0", "veth1234", "my-ig-tor-agg", "ig-custom0"):
            self.assertIsNone(if_re.match(unrelated_if), f"Must NOT match {unrelated_if}")

    def test_red_burst_calculation_meets_iproute2_minimum(self):
        res = run_bash("ig_calc_red_burst 30000 45000 1500")
        self.assertEqual(res.returncode, 0, res.stderr)
        burst = int(res.stdout.strip())
        self.assertGreaterEqual(burst, 23)

    def test_regression_guard_forbids_tbf_to_red_and_enforces_htb_classful_hierarchy(self):
        """Regression guard: bottleneck must use classful HTB -> class 1:10 -> RED (never TBF -> RED)."""
        setup_text = SETUP_SH.read_text()
        validate_text = VALIDATE_SH.read_text()

        # Strip comment lines and join shell line continuations so multi-line tc commands match cleanly
        setup_code = re.sub(
            r"\\\n\s*",
            " ",
            "\n".join(line for line in setup_text.splitlines() if not line.lstrip().startswith("#")),
        )
        validate_code = re.sub(
            r"\\\n\s*",
            " ",
            "\n".join(line for line in validate_text.splitlines() if not line.lstrip().startswith("#")),
        )

        # Must NEVER configure TBF as the bottleneck root qdisc in setup or validator
        self.assertIsNone(
            re.search(r"\btc\s+qdisc\b.*\btbf\b", setup_code),
            "Regression detected: setup_topology.sh must not use TBF -> RED hierarchy",
        )
        self.assertNotIn("qdisc tbf", validate_code)

        # Must configure valid classful HTB root -> HTB class -> RED leaf
        self.assertRegex(setup_code, r'tc\s+qdisc\s+replace\b[^\n]*root\s+handle\s+"\$IG_HTB_ROOT_HANDLE"\s+htb\s+default')
        self.assertRegex(setup_code, r'tc\s+class\s+replace\b[^\n]*parent\s+"\$IG_HTB_ROOT_HANDLE"\s+classid\s+"\$IG_HTB_CLASS_ID"\s+htb')
        self.assertRegex(setup_code, r'parent\s+"\$IG_HTB_CLASS_ID"\s+handle\s+"\$IG_RED_LEAF_HANDLE"\s+red')

        # Validator must check HTB root, HTB class, RED leaf, and all 5 ECN stages
        self.assertIn("tc -s class show", validate_code)
        for stage_label in (
            "ECN Stage 1",
            "ECN Stage 2",
            "ECN Stage 3",
            "ECN Stage 4",
            "ECN Stage 5",
        ):
            self.assertIn(stage_label, validate_code)

    def test_setup_and_verify_help_succeed_without_root(self):
        for script, flag in ((SETUP_SH, "--htb-burst"), (VERIFY_SH, "--expected-rate-mbit")):
            res = subprocess.run(["bash", str(script), "--help"], capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn(flag, res.stdout)

    def test_verify_bottleneck_rejects_invalid_arguments(self):
        res = subprocess.run(
            ["bash", str(VERIFY_SH), "--expected-rate-mbit", "0"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(res.returncode, 0)
        res2 = subprocess.run(
            ["bash", str(VERIFY_SH), "--duration", "1"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(res2.returncode, 0)


if __name__ == "__main__":
    unittest.main()
