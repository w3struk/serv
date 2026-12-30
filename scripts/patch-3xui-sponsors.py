#!/usr/bin/env python3
"""Redirect 3x-ui's built-in sponsor fetch to an RFC 2606 `.invalid` host.

The panel fetches `sponsors.json` and sponsor logos from GitHub raw without an
opt-out. Replacing those strings with a same-length `.invalid` URL makes the
request fail at DNS resolution; the panel treats that exactly like an
unreachable sponsor server and renders no ads. Nothing else in the binary is
touched, and the file size does not change.

The patcher is deliberately fail-closed: it refuses an unknown binary (for
example after an upstream URL change) and any replacement whose byte length
differs from the original.
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys

DEFAULT_BINARY = "/app/x-ui"

# 3x-ui v3.10.2+ (including v3.13.0 and v3.13.5). Keep the originals byte-for-byte in sync
# with internal/web/service/panel/sponsor.go; the replacements must have the
# same byte length because the URL lives in .rodata, where a longer or shorter
# value would shift every following string and corrupt the binary.
CURRENT_URLS = (
    (
        b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/sponsors.json",
        b"https://sponsors-blocked.invalid/by-admin-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/",
    ),
    (
        b"https://raw.githubusercontent.com/MHSanaei/sponsors/refs/heads/main/3X/logos/",
        b"https://sponsors-blocked.invalid/by-admin-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
    ),
)

# 3x-ui v3.9.0 - v3.10.1. Kept so a rollback to an older pinned image still
# builds; the current pin only needs CURRENT_URLS.
LEGACY_URLS = (
    (
        b"https://sponsors.sanaei.dev/3X/sponsors.json",
        b"https://sponsors-blocked.invalid/x-xxxxxxxxx",
    ),
    (
        b"https://sponsors.sanaei.dev/3X/logos/",
        b"https://sponsors-blocked.invalid/x-xx",
    ),
)


class PatchError(Exception):
    """The binary does not contain exactly one copy of a known URL pair."""


def _replace_set(data: bytes, pairs: tuple[tuple[bytes, bytes], ...]) -> bytes | None:
    """Return patched bytes, or None when this URL set is already patched.

    Raises PatchError when the set does not match the binary exactly once.
    """
    originals = [original for original, _ in pairs]
    replacements = [replacement for _, replacement in pairs]

    already_patched = all(replacement in data for replacement in replacements) and not any(
        original in data for original in originals
    )
    if already_patched:
        return None

    for original, replacement in pairs:
        if len(original) != len(replacement):
            raise PatchError(f"replacement length differs for {original!r}")
        count = data.count(original)
        if count != 1:
            raise PatchError(f"expected exactly one occurrence of {original!r}, found {count}")

    patched = data
    for original, replacement in pairs:
        patched = patched.replace(original, replacement)

    if len(patched) != len(data):
        raise PatchError("binary size changed after replacement")
    for original in originals:
        if original in patched:
            raise PatchError(f"original URL still present after patch: {original!r}")
    if not all(replacement in patched for replacement in replacements):
        raise PatchError("replacement URL is missing after patch")
    return patched


def patch_file(binary: str) -> str:
    """Patch `binary` in place and return 'patched' or 'already-patched'."""
    with open(binary, "rb") as handle:
        data = handle.read()

    errors: list[str] = []
    for pairs in (CURRENT_URLS, LEGACY_URLS):
        try:
            patched = _replace_set(data, pairs)
        except PatchError as error:
            errors.append(str(error))
            continue
        if patched is None:
            return "already-patched"

        temp = binary + ".patching"
        try:
            with open(temp, "wb") as handle:
                handle.write(patched)
            shutil.copystat(binary, temp)
            os.replace(temp, binary)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
        return "patched"

    raise PatchError(
        "unknown 3x-ui binary: none of the known sponsor URL pairs matched exactly once "
        f"({'; '.join(errors)})"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="?", default=DEFAULT_BINARY, help="panel binary to patch")
    args = parser.parse_args()
    try:
        print(patch_file(args.binary))
    except (OSError, PatchError) as error:
        print(f"FATAL: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
