"""A count a shell field holds, as both bench row scripts read it."""

from __future__ import annotations

MAX_EXACT = 2**53 - 1


def counted(value: str) -> int | None:
    """The count a shell field holds, or None when it holds no count.

    `null` and `-` spell an absent field. Only the shell's own decimal
    spelling is a count: `int()` also reads `+5`, a padded or grouped or
    non-ASCII spelling (` 5`, `1_0`, full-width digits) as a number, so a
    field that moved spellings upstream would land in the file as a measured
    count beside the counts the shells spelled in plain decimal digits.

    A count past `2**53 - 1` is absent for the same reason: the JSON readers of
    these rows hold numbers as IEEE-754 doubles, which cannot spell every
    integer past that bound, so two different counts would read back as one.
    """
    if value in ("null", "-") or not value.isascii() or not value.isdigit():
        return None
    if not value or any(c < "0" or c > "9" for c in value):
        return None
    result = int(value)
    return result if result <= MAX_EXACT else None
