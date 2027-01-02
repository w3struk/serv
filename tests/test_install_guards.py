#!/usr/bin/env python3
"""Tests for setup.sh install guards: tmux relaunch and duplicate-inbound refusal."""

from __future__ import annotations

import os
import select
import shutil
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


def make_tmux_stub(tmp: Path) -> Path:
    bindir = tmp / "bin"
    bindir.mkdir(parents=True, exist_ok=True)
    stub = bindir / "tmux"
    stub.write_text(
        "#!/bin/sh\n"
        'echo "FAKE_TMUX_ARGS:$*"\n'
        'printf \'%s\\n\' "$*" >> "$TMUX_STUB_LOG"\n'
        "exit 0\n",
        encoding="utf-8",
    )
    stub.chmod(0o755)
    return bindir


def run_in_pty(script: str, env_extra: dict) -> tuple[int, str]:
    import pty

    master, slave = pty.openpty()
    env = dict(os.environ)
    env.update(env_extra)
    p = subprocess.Popen(
        ["bash", "-c", script],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        env=env,
        close_fds=True,
    )
    os.close(slave)
    out = b""
    deadline = 10.0
    import time

    t0 = time.time()
    while time.time() - t0 < deadline:
        r, _, _ = select.select([master], [], [], 0.5)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        if p.poll() is not None:
            # drain whatever is left, briefly
            try:
                while True:
                    r, _, _ = select.select([master], [], [], 0.2)
                    if not r:
                        break
                    chunk = os.read(master, 4096)
                    if not chunk:
                        break
                    out += chunk
            except OSError:
                pass
            break
    if p.poll() is None:
        p.kill()
    rc = p.wait(timeout=5)
    os.close(master)
    return rc, out.decode("utf-8", "replace")


@unittest.skipUnless(shutil.which("bash") and shutil.which("jq"), "bash and jq are required")
class TmuxRelaunchTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.bindir = make_tmux_stub(self.tmp)
        self.log = self.tmp / "tmux-stub.log"
        self.env = {
            "PATH": f"{self.bindir}:{os.environ.get('PATH', '')}",
            "TMUX_STUB_LOG": str(self.log),
        }

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def script(self, arg: str) -> str:
        body = extract_function("maybe_relaunch_in_tmux")
        return (
            f"SCRIPT_DIR={ROOT}\n"
            + body
            + f'\nmaybe_relaunch_in_tmux {arg}\n'
            + 'echo "AFTER_RELAUNCH rc=$?"\n'
        )

    @unittest.skipUnless(hasattr(os, "openpty"), "pty is required")
    def test_relaunches_for_interactive_install(self) -> None:
        env = dict(self.env)
        env.pop("TMUX", None)
        env.pop("SERV_NO_TMUX", None)
        rc, out = run_in_pty(self.script("install"), env)
        self.assertIn("FAKE_TMUX_ARGS:new-session -A -s serv-setup", out)
        self.assertIn("serv-setup", self.log.read_text(encoding="utf-8"))
        self.assertNotIn("AFTER_RELAUNCH", out)  # exec replaced the shell

    @unittest.skipUnless(hasattr(os, "openpty"), "pty is required")
    def test_opts_out_with_env(self) -> None:
        env = dict(self.env, SERV_NO_TMUX="1")
        env.pop("TMUX", None)
        rc, out = run_in_pty(self.script("install"), env)
        self.assertIn("AFTER_RELAUNCH", out)
        self.assertFalse(self.log.exists())

    @unittest.skipUnless(hasattr(os, "openpty"), "pty is required")
    def test_skips_when_already_in_tmux(self) -> None:
        env = dict(self.env, TMUX="/tmp/tmux-1000/default,1,0")
        rc, out = run_in_pty(self.script("install"), env)
        self.assertIn("AFTER_RELAUNCH", out)
        self.assertFalse(self.log.exists())

    @unittest.skipUnless(hasattr(os, "openpty"), "pty is required")
    def test_skips_for_non_install_command(self) -> None:
        env = dict(self.env)
        env.pop("TMUX", None)
        rc, out = run_in_pty(self.script("status"), env)
        self.assertIn("AFTER_RELAUNCH", out)
        self.assertFalse(self.log.exists())

    def test_skips_without_tty(self) -> None:
        env = dict(os.environ)
        env.update(self.env)
        env.pop("TMUX", None)
        env.pop("SERV_NO_TMUX", None)
        body = extract_function("maybe_relaunch_in_tmux")
        script = f"SCRIPT_DIR={ROOT}\n" + body + '\nmaybe_relaunch_in_tmux install\necho "AFTER_RELAUNCH"\n'
        r = subprocess.run(
            ["bash", "-c", script],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("AFTER_RELAUNCH", r.stdout)
        self.assertFalse(self.log.exists())

    def test_dispatch_wires_relaunch_before_install(self) -> None:
        text = SETUP.read_text(encoding="utf-8")
        self.assertIn('maybe_relaunch_in_tmux "${1:-install}"', text)


@unittest.skipUnless(shutil.which("bash") and shutil.which("jq"), "bash and jq are required")
class DuplicateInboundGuardTest(unittest.TestCase):
    def count(self, payload: str) -> str:
        body = extract_function("select_xhttp_inbound") + "\n" + extract_function(
            "xhttp_inbound_candidate_count"
        )
        script = body + "\nxhttp_inbound_candidate_count\n"
        r = subprocess.run(
            ["bash", "-c", script],
            input=payload,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def test_counts_existing_xhttp_inbound(self) -> None:
        payload = (
            '{"success":true,"obj":['
            '{"id":9,"remark":"DE","protocol":"vless","listen":"@uds_xhttp","port":0,'
            '"streamSettings":"{\\"network\\":\\"xhttp\\"}"},'
            '{"id":3,"protocol":"vless","listen":"0.0.0.0","port":443,'
            '"streamSettings":"{\\"network\\":\\"tcp\\"}"}'
            "]}"
        )
        self.assertEqual(self.count(payload), "1")

    def test_zero_on_fresh_panel(self) -> None:
        self.assertEqual(self.count('{"success":true,"obj":[]}'), "0")
        tcp_only = (
            '{"success":true,"obj":[{"id":3,"protocol":"vless","listen":"0.0.0.0",'
            '"port":443,"streamSettings":"{\\"network\\":\\"tcp\\"}"}]}'
        )
        self.assertEqual(self.count(tcp_only), "0")

    def test_guard_runs_before_inbound_add(self) -> None:
        text = SETUP.read_text(encoding="utf-8")
        guard_at = text.index("xhttp_inbound_candidate_count")
        add_at = text.index("/panel/api/inbounds/add")
        self.assertLess(guard_at, add_at)
        self.assertIn("refuses to add a second backend inbound", text)
        self.assertIn("add-client", text)


if __name__ == "__main__":
    unittest.main()
