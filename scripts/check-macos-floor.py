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
LC_VERSION_MIN_MACOSX = 0x24
PLATFORM_MACOS = 1
# Position-independent executable. The Makefile's hardening note records
# that the macOS assets are PIE regardless (Mach-O MH_PIE) while Linux is
# linked fixed-address, a documented trade; nothing read the flag back, so
# a link change dropping it shipped quietly. Read beside the floor stamp.
MH_PIE = 0x200000


class RefusedError(Exception):
    def __init__(self, message: str) -> None:
        super().__init__(message)
        self.message = message


def version_tuple(word: int) -> tuple[int, int, int]:
    return (word >> 16, (word >> 8) & 0xFF, word & 0xFF)


def _dotted(version: tuple[int, int, int]) -> str:
    return ".".join(str(part) for part in version)


def floor_tuple(text: str) -> tuple[int, int, int]:
    parts = text.split(".")
    # Packed Mach-O versions hold a byte each for minor/patch and 16 bits for
    # major, so a wider component can never equal a stamp; refusing it here
    # beats comparing it against a stamp it cannot match. ASCII digits only:
    # ``str.isdigit`` also accepts e.g. '²', which ``int`` then refuses with a
    # traceback instead of this refusal, and a part past the int-string digit
    # limit raises the same way. Accumulate with an early cap instead of
    # ``int(part)``, so no length ever reaches the parser.
    limits = (0xFFFF, 0xFF, 0xFF)
    if not parts or len(parts) > 3:
        raise RefusedError(f"floor {text!r} is not a MAJOR.MINOR[.PATCH] version")
    numbers: list[int] = []
    for index, part in enumerate(parts):
        if not part or any(not "0" <= char <= "9" for char in part):
            raise RefusedError(f"floor {text!r} is not a MAJOR.MINOR[.PATCH] version")
        value = 0
        for char in part:
            value = value * 10 + (ord(char) - ord("0"))
            if value > limits[index]:
                raise RefusedError(f"floor {text!r} is not a MAJOR.MINOR[.PATCH] version")
        numbers.append(value)
    numbers += [0] * (3 - len(numbers))
    return (numbers[0], numbers[1], numbers[2])


def _agreeing_floor(
    stamped: tuple[int, int, int], found: tuple[int, int, int] | None, source: str
) -> tuple[int, int, int]:
    """`stamped` unless a stamp already seen names a different floor."""
    if found is not None and stamped != found:
        dotted = ".".join(str(part) for part in stamped)
        raise RefusedError(f"stamps macOS {dotted} in {source}, not the stamped floor it was built for")
    return stamped


def _command_floor(
    region: bytes, offset: int, cmd: int, cmdsize: int, found: tuple[int, int, int] | None
) -> tuple[int, int, int] | None:
    """The floor `found` becomes after one load command at `offset` in `region`."""
    if cmd == LC_BUILD_VERSION:
        # A second LC_BUILD_VERSION would name a different floor for the
        # same loader: walk on, so a later stamp cannot hide behind the
        # first, and the first stamp is not the verdict until every stamp
        # has agreed to be macOS.
        if cmdsize < 24:
            raise RefusedError("has a truncated LC_BUILD_VERSION load command")
        platform, minos = struct.unpack_from("<II", region, offset + 8)
        if platform != PLATFORM_MACOS:
            raise RefusedError(f"stamps platform {platform}, not macOS, so its floor is not a macOS floor")
        return _agreeing_floor(version_tuple(minos), found, "a later LC_BUILD_VERSION")
    if cmd == LC_VERSION_MIN_MACOSX:
        # The pre-BUILD_VERSION stamp carries its own floor and stays in
        # force beside a BUILD_VERSION one: walk on past it rather than
        # return at the first BUILD_VERSION, so an asset whose old stamp
        # is above the floor is refused for that stamp and not passed on
        # the newer one's word alone.
        if cmdsize < 16:
            raise RefusedError("has a truncated LC_VERSION_MIN_MACOSX load command")
        minos = struct.unpack_from("<I", region, offset + 8)[0]
        return _agreeing_floor(version_tuple(minos), found, "LC_VERSION_MIN_MACOSX")
    return found


def _build_version_floor(fd: object, size: int, ncmds: int, sizeofcmds: int) -> tuple[int, int, int] | None:
    # Load commands are contiguous after the 32-byte header and bounded by
    # the header's own `sizeofcmds`, so one read of that region replaces a
    # seek+read per command (ncmds syscalls); walking it in memory refuses
    # the same truncations at the same offsets, and the read never reaches
    # past the commands into the asset body.
    if ncmds == 0:
        return None
    if size < 32:
        raise RefusedError("is truncated inside its load commands")
    region_len = min(size - 32, sizeofcmds)
    fd.seek(32)
    region = fd.read(region_len)
    if len(region) < region_len:
        raise RefusedError("is truncated inside its load commands")
    offset = 0
    found: tuple[int, int, int] | None = None
    for _ in range(ncmds):
        if offset + 8 > region_len:
            raise RefusedError("is truncated inside its load commands")
        cmd, cmdsize = struct.unpack_from("<II", region, offset)
        if cmdsize < 8 or offset + cmdsize > region_len:
            raise RefusedError("is truncated inside its load commands")
        found = _command_floor(region, offset, cmd, cmdsize, found)
        offset += cmdsize
    return found


def stamped_floor(header: bytes, fd: object, size: int) -> tuple[tuple[int, int, int], int]:
    # Only the header and the load commands are read, at their offsets: the
    # asset body is never pulled in to answer a question about its header, so
    # the cost is the commands' size rather than the whole binary's. The file
    # size from fstat stands in for len(data) in the old whole-file checks, so
    # every truncation refusal keeps its offset and its word. The header and
    # the descriptor arrive from `check`'s one open, so the floor and the PIE
    # flag read beside it are verdicts about the same file: two opens of the
    # path let a swapped asset pass on one file's floor and another's flags.
    if len(header) < 32:
        raise RefusedError("is truncated inside its Mach-O header")
    if header[:4] != bytes((0xCF, 0xFA, 0xED, 0xFE)):
        raise RefusedError("is not a 64-bit little-endian Mach-O, so its stamped floor cannot be checked here")
    ncmds = struct.unpack_from("<I", header, 16)[0]
    sizeofcmds = struct.unpack_from("<I", header, 20)[0]
    try:
        found = _build_version_floor(fd, size, ncmds, sizeofcmds)
    except OSError as err:
        raise RefusedError(f"cannot be read: {err}") from err
    if found is not None:
        return found, struct.unpack_from("<I", header, 24)[0]
    raise RefusedError("has no LC_BUILD_VERSION load command, so no minimum macOS version is stamped")


def check(path: Path, floor: str) -> None:
    want = floor_tuple(floor)
    # One open for both verdicts: the floor walk and the PIE flag below
    # read the same descriptor, so an asset swapped between two opens
    # cannot lend its floor to a file that never carried it.
    try:
        fd = path.open("rb")
    except OSError as err:
        raise RefusedError(f"cannot be read: {err}") from err
    with fd:
        try:
            size = fd.seek(0, 2)
            fd.seek(0)
            header = fd.read(32)
        except OSError as err:
            raise RefusedError(f"cannot be read: {err}") from err
        got, flags = stamped_floor(header, fd, size)
        if got != want:
            raise RefusedError(f"stamps macOS {_dotted(got)} as its minimum, not the {floor} floor it was built for")
        # The floor is agreed; the PIE flag rides in the same 32-byte header
        # the floor read already holds, so it is checked from that read
        # rather than a second open of the asset: one open and one header
        # read answer both questions on the only check every macOS asset
        # already passes through, rather than installed a second gate
        # beside check-hardening (which reads ELF headers only).
        # `stamped_floor` refused a short header first, so the flags word
        # it returned comes from a full 32-byte header.
        if not flags & MH_PIE:
            raise RefusedError("is not a position-independent executable (MH_PIE clear in its Mach-O flags)")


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
