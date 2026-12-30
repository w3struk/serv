#!/usr/bin/env python3
"""Tests for force_client_encryption_1rtt in setup.sh."""

from __future__ import annotations

import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SETUP = ROOT / "setup.sh"

KEY43 = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_abc"  # 43 chars, like a raw X25519 key


def extract_function(name: str) -> str:
    lines = SETUP.read_text(encoding="utf-8").splitlines()
    start = next(i for i, l in enumerate(lines) if l.startswith(f"{name}() {{"))
    for end in range(start + 1, len(lines)):
        if lines[end] == "}":
            return "\n".join(lines[start : end + 1])
    raise AssertionError(f"end of function {name} not found")


@unittest.skipUnless(shutil.which("bash"), "bash is required to evaluate setup.sh helpers")
class ForceClientEncryption1RttTest(unittest.TestCase):
    def run_force(self, value: str) -> subprocess.CompletedProcess:
        body = extract_function("force_client_encryption_1rtt")
        script = body + '\nforce_client_encryption_1rtt "$1"\n'
        return subprocess.run(
            ["bash", "-c", script, "--", value],
            capture_output=True,
            text=True,
        )

    def ok(self, value: str) -> str:
        r = self.run_force(value)
        self.assertEqual(r.returncode, 0, f"expected success for {value!r}: {r.stderr}")
        return r.stdout.strip()

    def test_0rtt_becomes_1rtt_keys_preserved(self) -> None:
        src = f"mlkem768x25519plus.native.0rtt.{KEY43}"
        self.assertEqual(self.ok(src), f"mlkem768x25519plus.native.1rtt.{KEY43}")

    def test_already_1rtt_unchanged(self) -> None:
        src = f"mlkem768x25519plus.native.1rtt.{KEY43}"
        self.assertEqual(self.ok(src), src)

    def test_mode_and_padding_preserved(self) -> None:
        src = f"mlkem768x25519plus.xorpub.0rtt.100-1000.{KEY43}"
        self.assertEqual(self.ok(src), f"mlkem768x25519plus.xorpub.1rtt.100-1000.{KEY43}")

    def test_multiple_keys_preserved(self) -> None:
        key2 = "K" * 100
        src = f"mlkem768x25519plus.random.0rtt.{KEY43}.{key2}"
        self.assertEqual(self.ok(src), f"mlkem768x25519plus.random.1rtt.{KEY43}.{key2}")

    def test_too_few_segments_rejected(self) -> None:
        r = self.run_force("mlkem768x25519plus.native.0rtt")
        self.assertNotEqual(r.returncode, 0)

    def test_wrong_prefix_rejected(self) -> None:
        r = self.run_force(f"other.native.0rtt.{KEY43}")
        self.assertNotEqual(r.returncode, 0)

    def test_decryption_lifetime_rejected(self) -> None:
        # A server decryption string (600s ticket lifetime) must never be
        # treated as a client string.
        r = self.run_force(f"mlkem768x25519plus.native.600s.{KEY43}")
        self.assertNotEqual(r.returncode, 0)

    def test_unknown_rtt_rejected(self) -> None:
        r = self.run_force(f"mlkem768x25519plus.native.2rtt.{KEY43}")
        self.assertNotEqual(r.returncode, 0)

    def test_generate_pair_wires_the_rewrite(self) -> None:
        text = SETUP.read_text(encoding="utf-8")
        self.assertIn('enc_1rtt=$(force_client_encryption_1rtt "$enc")', text)


if __name__ == "__main__":
    unittest.main()
