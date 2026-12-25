#!/usr/bin/env python3
"""Pin-consistency checks across docker-compose.yml and derived Dockerfiles."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class VersionPinsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.compose = (ROOT / "docker-compose.yml").read_text(encoding="utf-8")
        cls.df_3xui = (ROOT / "Dockerfile.3xui").read_text(encoding="utf-8")
        cls.df_lampac = (ROOT / "Dockerfile.lampac").read_text(encoding="utf-8")

    def test_3xui_pin_matches_everywhere(self) -> None:
        compose_pin = re.search(r"XUI_IMAGE:\s*(\S+)", self.compose)
        arg_pin = re.search(r"ARG XUI_IMAGE=(\S+)", self.df_3xui)
        self.assertIsNotNone(compose_pin)
        self.assertIsNotNone(arg_pin)
        self.assertEqual(compose_pin.group(1), arg_pin.group(1))

        pin = compose_pin.group(1)
        m = re.fullmatch(r"ghcr\.io/mhsanaei/3x-ui:v(\d+\.\d+\.\d+)@sha256:[0-9a-f]{64}", pin)
        self.assertIsNotNone(m, f"unexpected XUI_IMAGE format: {pin}")
        version = m.group(1)

        image_tag = re.search(r"^\s*image:\s*(serv-3xui:\S+)\s*$", self.compose, re.M)
        self.assertIsNotNone(image_tag)
        self.assertEqual(image_tag.group(1), f"serv-3xui:{version}")

    def test_lampac_pin_matches_everywhere(self) -> None:
        compose_pin = re.search(r"LAMPAC_IMAGE:\s*(\S+)", self.compose)
        arg_pin = re.search(r"ARG LAMPAC_IMAGE=(\S+)", self.df_lampac)
        self.assertIsNotNone(compose_pin)
        self.assertIsNotNone(arg_pin)
        self.assertEqual(compose_pin.group(1), arg_pin.group(1))

        pin = compose_pin.group(1)
        self.assertRegex(pin, r"^ghcr\.io/lampac-nextgen/lampac@sha256:[0-9a-f]{64}$")
        digest = pin.split("@", 1)[1]

        image_tag = re.search(r"^\s*image:\s*(serv-lampac:\S+)\s*$", self.compose, re.M)
        self.assertIsNotNone(image_tag)
        label_version = re.search(r'org\.opencontainers\.image\.version="([^"]+)"', self.df_lampac)
        label_digest = re.search(r'org\.opencontainers\.image\.base\.digest="([^"]+)"', self.df_lampac)
        self.assertIsNotNone(label_version)
        self.assertIsNotNone(label_digest)

        version = label_version.group(1)
        self.assertRegex(version, r"^\d+\.\d+\.\d+$")
        self.assertEqual(image_tag.group(1), f"serv-lampac:{version}")
        self.assertEqual(label_digest.group(1), digest)

    def test_setup_lampac_version_message_matches_label(self) -> None:
        label_version = re.search(r'org\.opencontainers\.image\.version="([^"]+)"', self.df_lampac).group(1)
        setup = (ROOT / "setup.sh").read_text(encoding="utf-8")
        self.assertIn(f"Upstream Lampac {label_version} does not use", setup)


if __name__ == "__main__":
    unittest.main()
