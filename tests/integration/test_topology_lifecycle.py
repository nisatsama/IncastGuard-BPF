import json
import os
import subprocess
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SETUP_SH = REPO_ROOT / "scripts" / "topology" / "setup_topology.sh"
CLEANUP_SH = REPO_ROOT / "scripts" / "topology" / "cleanup_topology.sh"
INSPECT_SH = REPO_ROOT / "scripts" / "topology" / "inspect_topology.sh"
VALIDATE_SH = REPO_ROOT / "scripts" / "topology" / "validate_topology.sh"
STATE_FILE = Path("/tmp/ig-test-topology-state.json")


def is_root() -> bool:
    return os.geteuid() == 0


def is_gvisor() -> bool:
    return "gvisor" in os.uname().release.lower()


def kernel_supports_tc_and_ecn() -> bool:
    if is_gvisor() or not Path("/proc/sys/net/ipv4/tcp_ecn").exists():
        return False
    res = subprocess.run(["tc", "qdisc", "show"], capture_output=True, text=True, check=False)
    return res.returncode == 0


def host_network_snapshot():
    links = subprocess.run(["ip", "-o", "link", "show"], capture_output=True, text=True, check=True).stdout
    routes = subprocess.run(["ip", "route", "show"], capture_output=True, text=True, check=True).stdout
    link_names = sorted(
        line.split(": ", 2)[1].split("@", 1)[0]
        for line in links.strip().splitlines()
        if line.strip()
    )
    return link_names, routes.strip()


def project_namespaces():
    res = subprocess.run(["ip", "netns", "list"], capture_output=True, text=True, check=False)
    if res.returncode != 0:
        return []
    return sorted(
        line.split()[0]
        for line in res.stdout.strip().splitlines()
        if line.strip() and line.split()[0].startswith("ig-")
    )


@unittest.skipUnless(is_root(), "Integration tests require root privileges (run with sudo)")
class TestTopologyLifecycleIntegration(unittest.TestCase):
    def tearDown(self):
        subprocess.run(
            ["bash", str(CLEANUP_SH), "--quiet", "--state-file", str(STATE_FILE)],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_veth_lifecycle_host_isolation_and_repeated_cleanup(self):
        """Tests 1-3, 7-9: namespaces, veth hops, IP addressing, host isolation, repeated setup/cleanup."""
        before_links, before_routes = host_network_snapshot()

        base_args = [
            "bash",
            str(SETUP_SH),
            "--fan-in",
            "4",
            "--state-file",
            str(STATE_FILE),
        ]
        validate_args = ["bash", str(VALIDATE_SH), "--fan-in", "4"]
        if not kernel_supports_tc_and_ecn():
            base_args.extend(["--no-tc", "--no-ecn"])
            validate_args.append("--veth-hops-only" if is_gvisor() else "--l3-only")

        for cycle in range(2):
            setup_res = subprocess.run(base_args, capture_output=True, text=True, check=False)
            self.assertEqual(
                setup_res.returncode,
                0,
                f"Cycle {cycle + 1} setup failed:\n{setup_res.stdout}\n{setup_res.stderr}",
            )
            self.assertTrue(STATE_FILE.is_file(), "State manifest was not written")
            manifest = json.loads(STATE_FILE.read_text())
            self.assertEqual(manifest["fan_in"], 4)

            # Host isolation check while topology is active
            active_links, active_routes = host_network_snapshot()
            self.assertEqual(active_links, before_links, "Host interfaces changed during active topology")
            self.assertEqual(active_routes, before_routes, "Host routes changed during active topology")

            val_res = subprocess.run(validate_args, capture_output=True, text=True, check=False)
            self.assertEqual(
                val_res.returncode,
                0,
                f"Cycle {cycle + 1} validation failed:\n{val_res.stdout}\n{val_res.stderr}",
            )

            insp_res = subprocess.run(
                ["bash", str(INSPECT_SH), "--state-file", str(STATE_FILE)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(insp_res.returncode, 0, insp_res.stderr)
            self.assertIn("ig-tor", insp_res.stdout)
            self.assertIn("ig-agg", insp_res.stdout)

            clean_res = subprocess.run(
                ["bash", str(CLEANUP_SH), "--state-file", str(STATE_FILE)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(clean_res.returncode, 0, clean_res.stderr)
            self.assertEqual(project_namespaces(), [], "Leftover ig- namespaces after cleanup")
            self.assertFalse(STATE_FILE.exists(), "State manifest not removed by cleanup")

            after_links, after_routes = host_network_snapshot()
            self.assertEqual(after_links, before_links, "Host interfaces changed after cleanup")
            self.assertEqual(after_routes, before_routes, "Host routes changed after cleanup")

    def test_partial_setup_failure_cleanup_removes_orphaned_ig_veth(self):
        """Simulates an orphaned ig- veth left in root netns and verifies safe scoped cleanup."""
        before_links, _ = host_network_snapshot()
        create = subprocess.run(
            ["ip", "link", "add", "ig-s99-eth0", "type", "veth", "peer", "name", "ig-t-s99"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(create.returncode, 0, create.stderr)

        clean_res = subprocess.run(["bash", str(CLEANUP_SH)], capture_output=True, text=True, check=False)
        self.assertEqual(clean_res.returncode, 0, clean_res.stderr)
        after_links, _ = host_network_snapshot()
        self.assertEqual(after_links, before_links)

    def test_default_setup_fails_loudly_and_rolls_back_when_tc_or_ecn_unsupported(self):
        """Ensures default setup never silently fakes success and cleans up on exit 2."""
        if kernel_supports_tc_and_ecn():
            self.skipTest("Running on native Linux where tc and tcp_ecn are supported")
        res = subprocess.run(
            ["bash", str(SETUP_SH), "--fan-in", "4", "--state-file", str(STATE_FILE)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(res.returncode, 0, "Default setup must fail loudly when tc/ECN is unsupported")
        self.assertEqual(project_namespaces(), [], "Rollback must leave zero ig- namespaces behind")

    @unittest.skipUnless(
        kernel_supports_tc_and_ecn(),
        "UNSUPPORTED ENVIRONMENT (gVisor): multi-hop L3 forwarding, HTB+RED qdiscs, and observable ECN tests require native Linux (Ubuntu 24.04 VM)",
    )
    def test_native_linux_e2e_routing_htb_red_and_five_stage_ecn(self):
        """Tests 4, 5 & 6 (Native Linux only): verifies sender<->agg routing, HTB->RED+ECN, and 5-stage ECN probe."""
        setup_res = subprocess.run(
            [
                "bash",
                str(SETUP_SH),
                "--fan-in",
                "4",
                "--rate-mbit",
                "200",
                "--rtt-ms",
                "1.0",
                "--queue-limit",
                "150000",
                "--red-min",
                "15000",
                "--red-max",
                "30000",
                "--red-prob",
                "1.0",
                "--htb-burst",
                "15000",
                "--ecn",
                "1",
                "--sender-qdisc",
                "fq",
                "--state-file",
                str(STATE_FILE),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(setup_res.returncode, 0, setup_res.stdout + setup_res.stderr)

        val_res = subprocess.run(
            [
                "bash",
                str(VALIDATE_SH),
                "--fan-in",
                "4",
                "--expect-ecn",
                "1",
                "--expect-sender-qdisc",
                "fq",
                "--burst-bytes",
                "2097152",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(val_res.returncode, 0, val_res.stdout + val_res.stderr)
        for expected_marker in (
            "end-to-end routed reachable",
            "return routing verified",
            "Bottleneck HTB classful root qdisc",
            "Bottleneck HTB rate-limited class",
            "Bottleneck RED leaf qdisc",
            "ECN Stage 1",
            "ECN Stage 2",
            "ECN Stage 3",
            "ECN Stage 4",
            "ECN Stage 5",
        ):
            self.assertIn(expected_marker, val_res.stdout)


if __name__ == "__main__":
    unittest.main()
