#!/usr/bin/env python3
"""Unit tests for setup.sh ensure_bbr with stubbed sysctl/modprobe and temp files."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SETUP = ROOT / "setup.sh"


def extract_function(name: str) -> str:
    lines = SETUP.read_text(encoding="utf-8").splitlines()
    start = next(i for i, l in enumerate(lines) if l.startswith(f"{name}() {{"))
    for end in range(start + 1, len(lines)):
        if lines[end] == "}":
            return "\n".join(lines[start : end + 1])
    raise AssertionError(f"end of function {name} not found")


SYSCTL_STUB = r"""#!/usr/bin/env bash
set -u
echo "sysctl $*" >> "$STUB_LOG"
if [ "${1:-}" = "-n" ]; then
    case "${2:-}" in
        net.ipv4.tcp_available_congestion_control) cat "$STATE_DIR/avail" ;;
        net.ipv4.tcp_congestion_control) cat "$STATE_DIR/cc" ;;
        net.core.default_qdisc) cat "$STATE_DIR/qdisc" ;;
    esac
    exit 0
fi
if [ "${1:-}" = "-w" ]; then
    case "${2:-}" in
        net.core.default_qdisc=fq)
            [ "${FAIL_QDISC_W:-0}" = "1" ] && exit 1
            printf '%s\n' "${SIM_QDISC:-fq}" > "$STATE_DIR/qdisc"
            exit 0 ;;
        net.ipv4.tcp_congestion_control=bbr)
            [ "${FAIL_BBR_W:-0}" = "1" ] && exit 1
            printf '%s\n' "${SIM_CC:-bbr}" > "$STATE_DIR/cc"
            exit 0 ;;
    esac
fi
exit 1
"""

MODPROBE_STUB = r"""#!/usr/bin/env bash
set -u
echo "modprobe $*" >> "$STUB_LOG"
if [ "${MODPROBE_FAIL:-0}" = "1" ]; then
    exit 1
fi
if [ "${1:-}" = "tcp_bbr" ]; then
    grep -qw bbr "$STATE_DIR/avail" || printf '%s bbr\n' "$(cat "$STATE_DIR/avail")" > "$STATE_DIR/avail"
fi
exit 0
"""


class EnsureBbrTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.bin = base / "bin"
        self.bin.mkdir()
        self.state = base / "state"
        self.state.mkdir()
        self.sysctl_file = base / "sysctl.d" / "99-serv-bbr.conf"
        self.modules_file = base / "modules-load.d" / "serv-bbr.conf"
        self.log = base / "calls.log"
        self.log.write_text("")

        for name, body in [("sysctl", SYSCTL_STUB), ("modprobe", MODPROBE_STUB)]:
            p = self.bin / name
            p.write_text(body, encoding="utf-8")
            p.chmod(0o755)

        (self.state / "avail").write_text("reno cubic\n")
        (self.state / "cc").write_text("cubic\n")
        (self.state / "qdisc").write_text("fq_codel\n")

    def run_bbr(self, **extra_env: str) -> subprocess.CompletedProcess[str]:
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            STATE_DIR=str(self.state),
            STUB_LOG=str(self.log),
            SERV_BBR_SYSCTL_FILE=str(self.sysctl_file),
            SERV_BBR_MODULES_FILE=str(self.modules_file),
            R="",
            G="",
            Y="",
            N="",
        )
        env.update(extra_env)
        script = "G= R= N= Y=\n" + extract_function("ensure_bbr") + "\nensure_bbr\n"
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, check=False)

    def test_enables_bbr_and_writes_dropins(self) -> None:
        r = self.run_bbr()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("bbr", self.sysctl_file.read_text())
        self.assertIn("net.core.default_qdisc = fq", self.sysctl_file.read_text())
        self.assertEqual(self.modules_file.read_text(), "tcp_bbr\n")
        self.assertEqual((self.state / "cc").read_text().strip(), "bbr")
        self.assertEqual((self.state / "qdisc").read_text().strip(), "fq")
        log = self.log.read_text()
        self.assertIn("modprobe tcp_bbr", log)
        self.assertIn("sysctl -w net.ipv4.tcp_congestion_control=bbr", log)
        self.assertIn("sysctl -w net.core.default_qdisc=fq", log)

    def test_builtin_bbr_tolerates_modprobe_failure(self) -> None:
        (self.state / "avail").write_text("reno cubic bbr\n")
        r = self.run_bbr(MODPROBE_FAIL="1")
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_unsupported_kernel_fails_before_writing_files(self) -> None:
        r = self.run_bbr(MODPROBE_FAIL="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Kernel does not provide BBR", r.stderr)
        self.assertFalse(self.sysctl_file.exists())
        self.assertFalse(self.modules_file.exists())

    def test_sysctl_write_failure_is_reported(self) -> None:
        r = self.run_bbr(FAIL_BBR_W="1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Failed to apply net.ipv4.tcp_congestion_control=bbr", r.stderr)

    def test_runtime_mismatch_is_rejected_not_faked(self) -> None:
        r = self.run_bbr(SIM_CC="cubic")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("BBR verification failed", r.stderr)


if __name__ == "__main__":
    unittest.main()
