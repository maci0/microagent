"""A count a shell field holds, as both bench row scripts read it."""

from __future__ import annotations

MAX_EXACT = 2**53 - 1
_MAX_EXACT_SPELLING = str(MAX_EXACT)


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
    # The bound is checked on the spelling before `int()`: a field longer
    # than `int()`'s conversion limit (4300 digits by default) raised
    # `ValueError` there instead of reading as absent, and a run of leading
    # zeros spelled a small count at that length. Length first, zeros
    # aside, then the exact comparison `review_row.counted` makes.
    # `isascii()`+`isdigit()` already spell plain ASCII digits (and exclude
    # empty), so no second per-char scan; the bound's spelling is a module
    # fact, computed once rather than per call.
    # A spelling of at most 16 digits cannot reach `int()`'s conversion
    # limit, so it is read and bound-checked as a number without the
    # strip below: the strip is a second scan of every ordinary count to
    # reach the bound the number itself reaches in one compare. Past 16
    # the strip is what separates padding from length.
    if len(value) <= 16:
        count = int(value)
        return count if count <= MAX_EXACT else None
    digits = value.lstrip("0") or "0"
    if len(digits) > 16 or (len(digits) == 16 and digits > _MAX_EXACT_SPELLING):
        return None
    return int(digits)
