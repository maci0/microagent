#!/usr/bin/env python3
"""Refuse an ELF asset whose program headers lack the hardening the linker gives.

Usage: check-hardening.py ELF-FILE

Both published Linux targets are ELF64 little-endian (check-assets already
pins their machine words), so the program-header fields are read at their
ELF64 offsets and a header that is not that shape is refused rather than
read the wrong way round. GNU_RELRO (0x6474E552) must be present and
GNU_STACK (0x6474E551) must not carry the execute flag: a future link change
that drops either fails `make check-assets`, which runs this check after
`make release-assets`, instead of shipping quietly. The absence of a
PT_DYNAMIC is what makes GNU_RELRO alone sufficient here: both targets are
fully static, so there is no lazy binding left for a DT_BIND_NOW to close,
and the fixed-address link (`build.zig` sets `pie = false` on Linux for
resident memory, a documented trade) is not asked to change.
"""

from __future__ import annotations

import struct
import sys
from pathlib import Path
from typing import BinaryIO

PT_GNU_STACK = 0x6474E551
PT_GNU_RELRO = 0x6474E552
PF_X = 0x1
PT_DYNAMIC = 2


class RefusedError(Exception):
    def __init__(self, message: str) -> None:
        super().__init__(message)
        self.message = message


def program_header_count(handle: BinaryIO, data: bytes, phnum: int) -> int:
    # PN_XNUM (0xFFFF) is not a count: the real program-header count is then
    # the section header 0's sh_info, and the low half-word in the ELF
    # header is its escape marker. Reading 0xFFFF as the count refused a
    # valid header whose table is shorter than that claim as truncated.
    # Resolving it here makes the refusal name an unresolvable count
    # instead, and keeps a count the escape spells from being read as a
    # plain one. Below the escape the header word is the count, as the
    # loader reads it. Only section header 0 is read, at e_shoff, so the
    # rest of the file stays unread as in program_headers.
    if phnum != 0xFFFF:
        return phnum
    shoff = struct.unpack_from("<Q", data, 40)[0]
    shentsize = struct.unpack_from("<H", data, 58)[0]
    if shoff == 0 or shentsize < 64:
        raise RefusedError("uses PN_XNUM but has no section header 0 to spell its program-header count")
    handle.seek(shoff)
    section = handle.read(64)
    if len(section) < 64:
        raise RefusedError("uses PN_XNUM but has no section header 0 to spell its program-header count")
    count = struct.unpack_from("<I", section, 44)[0]
    if count == 0:
        raise RefusedError("uses PN_XNUM but section header 0 spells no program-header count")
    return count


def program_headers(path: Path) -> list[tuple[int, int]]:
    # Only the 64-byte ELF header and the program-header table are read: a
    # published asset is tens of megabytes, and pulling the whole file in to
    # check two small tables at its front costs that much I/O and memory per
    # asset for bytes no check here reads. The table's extent is measured
    # against the file size instead of a loaded length, so a header claiming
    # a table past the end of the file is still refused as truncated.
    try:
        with path.open("rb") as handle:
            data = handle.read(64)
            if len(data) < 64:
                raise RefusedError("is truncated inside its ELF header")
            if data[:4] != bytes((0x7F, 0x45, 0x4C, 0x46)):
                raise RefusedError("is not an ELF file, so its load hardening cannot be checked here")
            if data[4] != 2 or data[5] != 1:
                raise RefusedError("is not ELF64 little-endian, the shape both published Linux targets carry")
            phoff = struct.unpack_from("<Q", data, 32)[0]
            phentsize, phnum = struct.unpack_from("<HH", data, 54)
            phnum = program_header_count(handle, data, phnum)
            # An ELF64 program header is 56 bytes (p_type and p_flags are its
            # first two words). Accepting a smaller stride reads entries at
            # offsets the loader never uses: a header claiming 8-byte entries
            # passes here over a benign stack word planted inside the first
            # real entry while the real 56-stride table carries an executable
            # stack the reader never sees. A larger stride only skips bytes
            # between entries the loader also skips, so it stays readable; a
            # smaller one is not this shape.
            if phentsize < 56 or phoff == 0:
                raise RefusedError("has no program-header table to check")
            if handle.seek(0, 2) < phoff + phentsize * phnum:
                raise RefusedError("is truncated inside its program headers")
            handle.seek(phoff)
            table = handle.read(phentsize * phnum)
    except (OSError, ValueError) as err:
        # ValueError beside OSError: a header can spell an e_shoff past
        # what a Python file offset holds, and seek() then raises it
        # (not OSError) out of program_header_count. Left uncaught it
        # reached the caller as a traceback naming no file, exit 1 by
        # accident rather than as the refusal this reader exists to give.
        raise RefusedError(f"cannot be read: {err}") from err
    if len(table) < phentsize * phnum:
        raise RefusedError("is truncated inside its program headers")
    return [struct.unpack_from("<II", table, index * phentsize) for index in range(phnum)]


def check(path: Path) -> None:
    headers = program_headers(path)
    types = {p_type for p_type, _flags in headers}
    stack_flags = {flags for p_type, flags in headers if p_type == PT_GNU_STACK}
    if PT_DYNAMIC in types:
        raise RefusedError("is dynamically linked, so GNU_RELRO alone is not full RELRO without DT_BIND_NOW")
    if PT_GNU_RELRO not in types:
        raise RefusedError("has no GNU_RELRO segment, so its GOT is not read-only after relocation")
    if not stack_flags:
        raise RefusedError("has no GNU_STACK segment, so its stack executability is the loader default")
    if any(flags & PF_X for flags in stack_flags):
        raise RefusedError(f"GNU_STACK is executable (flags {sorted(stack_flags)})")


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    path = Path(argv[1])
    try:
        check(path)
    except RefusedError as err:
        print(f"{path} {err.message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
