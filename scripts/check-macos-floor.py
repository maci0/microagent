#!/usr/bin/env python3
"""Refuse a Mach-O asset whose stamped minimum macOS version is not the floor.

Usage: check-macos-floor.py MACHO-FILE MAJOR.MINOR

The published macOS targets are 64-bit little-endian Mach-O (check-assets
already pins their magic and machine words), so mach_header_64 is read at its
own offsets and a header that is not that shape is refused rather than read
the wrong way round. LC_BUILD_VERSION (0x32) carries the platform and the
minimum OS version the linker stamped: platform 1 is macOS, and the version
is the packed major/minor/patch word the loader compares against the running
system before it maps the file. An asset built without the floor in its
triple carries the toolchain's default instead, which today stamps 15.0.0:
every older Mac then refuses the file at exec, and nothing names the version
that was refused. The Makefile passes the floor it builds with, so the stamp
this reads is the one `release-assets` asked for.
"""

from __future__ import annotations

import struct
import sys
from pathlib import Path

LC_BUILD_VERSION = 0x32
PLATFORM_MACOS = 1


class RefusedError(Exception):
    def __init__(self, message: str) -> None:
        super().__init__(message)
        self.message = message


def version_tuple(word: int) -> tuple[int, int, int]:
    return (word >> 16, (word >> 8) & 0xFF, word & 0xFF)


def floor_tuple(text: str) -> tuple[int, int, int]:
    parts = text.split(".")
    if not parts or len(parts) > 3 or any(not part.isdigit() for part in parts):
        raise RefusedError(f"floor {text!r} is not a MAJOR.MINOR[.PATCH] version")
    numbers = [int(part) for part in parts] + [0] * (3 - len(parts))
    return (numbers[0], numbers[1], numbers[2])


def stamped_floor(path: Path) -> tuple[int, int, int]:
    try:
        data = path.read_bytes()
    except OSError as err:
        raise RefusedError(f"cannot be read: {err}") from err
    if len(data) < 32:
        raise RefusedError("is truncated inside its Mach-O header")
    if data[:4] != bytes((0xCF, 0xFA, 0xED, 0xFE)):
        raise RefusedError("is not a 64-bit little-endian Mach-O, so its stamped floor cannot be checked here")
    ncmds = struct.unpack_from("<I", data, 16)[0]
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > len(data):
            raise RefusedError("is truncated inside its load commands")
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmdsize < 8 or offset + cmdsize > len(data):
            raise RefusedError("is truncated inside its load commands")
        if cmd == LC_BUILD_VERSION:
            if cmdsize < 24:
                raise RefusedError("has a truncated LC_BUILD_VERSION load command")
            platform, minos = struct.unpack_from("<II", data, offset + 8)
            if platform != PLATFORM_MACOS:
                raise RefusedError(f"stamps platform {platform}, not macOS, so its floor is not a macOS floor")
            return version_tuple(minos)
        offset += cmdsize
    raise RefusedError("has no LC_BUILD_VERSION load command, so no minimum macOS version is stamped")


def check(path: Path, floor: str) -> None:
    want = floor_tuple(floor)
    got = stamped_floor(path)
    if got != want:
        dotted = ".".join(str(part) for part in got)
        raise RefusedError(f"stamps macOS {dotted} as its minimum, not the {floor} floor it was built for")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    path = Path(argv[1])
    try:
        check(path, argv[2])
    except RefusedError as err:
        print(f"{path} {err.message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
