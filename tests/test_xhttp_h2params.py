#!/usr/bin/env python3
"""Tests for h2Params in setup.sh build_xhttp_payload."""

from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SETUP = ROOT / "setup.sh"
EXPECTED_H2 = {
    "maxReceiveBufferPerStream": 6291456,
    "maxReceiveBufferPerConnection": 67108864,
}


def extract_function(name: str) -> str:
    lines = SETUP.read_text(encoding="utf-8").splitlines()
    start = next(i for i, l in enumerate(lines) if l.startswith(f"{name}() {{"))
    for end in range(start + 1, len(lines)):
        if lines[end] == "}":
            return "\n".join(lines[start : end + 1])
    raise AssertionError(f"end of function {name} not found")


@unittest.skipUnless(shutil.which("jq"), "jq is required to evaluate setup.sh jq builders")
class XhttpH2ParamsTest(unittest.TestCase):
    def build(self, advanced_obfs: str) -> dict:
        body = extract_function("build_xhttp_payload")
        script = body + '\nbuild_xhttp_payload "$@"\n'
        r = subprocess.run(
            ["bash", "-c", script, "--", "api/v821", advanced_obfs, "dec_key_str", "enc_key_str", "TestRemark"],
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(r.stdout)

    def check_payload(self, payload: dict, adv: bool) -> None:
        self.assertEqual(payload["listen"], "@uds_xhttp")
        self.assertEqual(payload["port"], 0)
        self.assertEqual(payload["protocol"], "vless")
        self.assertEqual(payload["remark"], "TestRemark")
        self.assertTrue(payload["enable"])

        st = json.loads(payload["settings"])
        self.assertEqual(st["decryption"], "dec_key_str")
        self.assertEqual(st["encryption"], "enc_key_str")
        self.assertIsInstance(st["clients"], list)

        ss = json.loads(payload["streamSettings"])
        self.assertEqual(ss["network"], "xhttp")
        self.assertEqual(ss["security"], "none")
        self.assertEqual(ss["sockopt"]["acceptProxyProtocol"], True)
        xs = ss["xhttpSettings"]
        self.assertEqual(xs["path"], "/api/v821")
        self.assertEqual(xs["mode"], "stream-up")
        self.assertEqual(xs["h2Params"], EXPECTED_H2)
        if adv:
            self.assertTrue(xs["xPaddingObfsMode"])
            self.assertEqual(xs["serverMaxHeaderBytes"], 16384)
            # advanced obfs fields must not clobber h2Params
            self.assertEqual(xs["h2Params"], EXPECTED_H2)
        else:
            self.assertNotIn("xPaddingObfsMode", xs)

    def test_h2params_present_default(self) -> None:
        self.check_payload(self.build("false"), adv=False)

    def test_h2params_present_with_advanced_obfs(self) -> None:
        self.check_payload(self.build("true"), adv=True)


if __name__ == "__main__":
    unittest.main()
