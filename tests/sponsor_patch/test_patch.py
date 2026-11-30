#!/usr/bin/env python3
"""Tests for scripts/patch-3xui-sponsors.py.

The real binary is exercised separately during the release build; these tests
pin the byte-level contract with synthetic files.
"""

from __future__ import annotations

import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PATCHER = ROOT / "scripts" / "patch-3xui-sponsors.py"

CURRENT = (
    b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/sponsors.json",
    b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/logos/",
)
CURRENT_BLOCKED = (
    b"https://sponsors-blocked.invalid/by-admin-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/",
    b"https://sponsors-blocked.invalid/by-admin-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
)
LEGACY = (
    b"https://sponsors.sanaei.dev/3X/sponsors.json",
    b"https://sponsors.sanaei.dev/3X/logos/",
)
LEGACY_BLOCKED = (
    b"https://sponsors-blocked.invalid/x-xxxxxxxxx",
    b"https://sponsors-blocked.invalid/x-xx",
)


class PatchFileTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.binary = Path(self.tempdir.name) / "x-ui"
        self.addCleanup(self.tempdir.cleanup)

    def write(self, data: bytes, mode: int = 0o755) -> None:
        self.binary.write_bytes(data)
        os.chmod(self.binary, mode)

    def run_patcher(self) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(PATCHER), str(self.binary)],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_current_urls_are_replaced_at_the_same_size(self) -> None:
        original = b"ELF-prefix\0" + CURRENT[0] + b"middle" + CURRENT[1] + b"\0suffix"
        self.write(original)

        result = self.run_patcher()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "patched")
        patched = self.binary.read_bytes()
        self.assertEqual(len(patched), len(original))
        for original_url in CURRENT:
            self.assertNotIn(original_url, patched)
        for blocked_url in CURRENT_BLOCKED:
            self.assertIn(blocked_url, patched)

        again = self.run_patcher()
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual(again.stdout.strip(), "already-patched")
        self.assertEqual(self.binary.read_bytes(), patched)

    def test_legacy_urls_are_replaced(self) -> None:
        original = b"ELF-prefix\0" + LEGACY[0] + b"middle" + LEGACY[1]
        self.write(original)

        result = self.run_patcher()

        self.assertEqual(result.returncode, 0, result.stderr)
        patched = self.binary.read_bytes()
        self.assertEqual(len(patched), len(original))
        for blocked_url in LEGACY_BLOCKED:
            self.assertIn(blocked_url, patched)

    def test_unknown_binary_is_left_untouched(self) -> None:
        original = b"ELF-prefix\0no sponsor URLs here"
        self.write(original)

        result = self.run_patcher()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("FATAL", result.stderr)
        self.assertEqual(self.binary.read_bytes(), original)
        self.assertFalse(Path(str(self.binary) + ".patching").exists())

    def test_duplicate_url_is_refused(self) -> None:
        original = b"ELF-prefix\0" + CURRENT[0] + b"middle" + CURRENT[0] + CURRENT[1]
        self.write(original)

        result = self.run_patcher()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected exactly one occurrence", result.stderr)
        self.assertEqual(self.binary.read_bytes(), original)

    def test_partially_patched_binary_is_refused(self) -> None:
        original = b"ELF-prefix\0" + CURRENT[0] + b"middle" + CURRENT_BLOCKED[1]
        self.write(original)

        result = self.run_patcher()

        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.binary.read_bytes(), original)

    def test_mode_is_preserved(self) -> None:
        self.write(b"ELF-prefix\0" + CURRENT[0] + CURRENT[1], mode=0o750)

        result = self.run_patcher()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(stat.S_IMODE(self.binary.stat().st_mode), 0o750)


if __name__ == "__main__":
    unittest.main()
