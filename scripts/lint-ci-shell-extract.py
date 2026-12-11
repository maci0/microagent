"""Every `run:` body a workflow or composite action carries, as shellcheck sees it.

    lint-ci-shell-extract.py DIRECTORY PRELUDE HEAD [YAML ...]

Writes one `<NNNNNN.NNNNNN>.sh` per body into DIRECTORY and a `manifest` of
where each came from, so the report shellcheck prints over temporary paths and
lines can be rewritten back to the workflow and the line an author can act on.

The scalar is parsed through PyYAML rather than read as text, which is what gives
the checker exactly what Actions runs: YAML quotes, folded lines, chomping
indicators, aliases, and text that resembles a key inside a heredoc.

PRELUDE is the declaration block written at the head of every body, and HEAD is
how many lines that block occupies including the shebang comment, so the
manifest's line shift is the header this script writes rather than any of the
body's own lines.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.exit(
        "lint-ci-shell.sh: Python needs PyYAML; install the pinned lint-requirements.txt "
        "with '--require-hashes' into a venv on PATH (see CONTRIBUTING.md)"
    )

# A `${{ ... }}` expression is not shell, and shellcheck reads it as a syntax
# error whatever it says. It is replaced rather than left, because the point of
# the extraction is to check the shell around it, and the replacement keeps one
# `\`+newline per line the expression spanned so a folded expression does not
# move the line a finding is reported on.
# ponytail: the inner quote forms cover both GitHub string styles, single-
# quoted (with `''` doubling) and double-quoted (with `\"` escapes); an
# expression holding a brace inside a string is not covered.
GITHUB_EXPR = re.compile(r"\$\{\{(?:'(?:[^']|'')*'|\"(?:\\.|[^\"\\])*\"|[^'\"])*?\}\}")

# A heredoc operator `<<WORD` or `<<-WORD`, the word optionally quoted. The
# delimiter is what ends the body, so an apostrophe inside the body must not
# be read as opening a single quote that swallows the rest of the body.
HEREDOC_OPERATOR = re.compile(r"<<(-)?[ \t]*(?:\\('[^'\n]*'|\"[^\"\n]*\"|[A-Za-z_][A-Za-z0-9_]*)|'([^'\n]*)'|\"([^\"\n]*)\"|([A-Za-z_][A-Za-z0-9_]*))")


def substitute_expressions(value: str) -> str:
    """`value` with every `${{ ... }}` expression replaced by its stand-in.

    The stand-in is a quoted expansion of a variable the checker's prelude
    declares, `"$github_expr"`, outside single quotes: a plain word there
    reads as a constant to a `case` subject (SC2194), which is the
    `case "${{ runner.os }}-${{ runner.arch }}"` in setup-linters, and a bare
    expansion there is unquoted (SC2086). Inside single quotes the expansion
    would not expand, so the plain word stands: Actions substitutes before
    the shell reads the literal either way, and a `$` there is a literal the
    checker would flag as one that does not expand (SC2016). Quote state is
    tracked across the body, comment text included not at all, so an
    apostrophe in a comment does not leave the rest of the body reading as
    single-quoted.
    """
    # Plain runs between the specials below are copied as slices, on the
    # `start`..`index` span, rather than appended a character at a time: a
    # `run:` body is mostly ordinary shell, and one list entry per character
    # is one allocation per character of the whole workflow set. The slice
    # boundaries are exactly the spots the old per-character loop rewrote:
    # an expression, which is replaced. Everything else — quote flips, a
    # backslash escaping the next character (which must not flip a quote or
    # open a comment), a comment running to end of line — is still stepped
    # through, and stays inside the pending slice untouched.
    out: list[str] = []
    index = start = 0
    in_single = in_double = False
    # Length of `value`, re-read per iteration in the loops below: hoisted
    # once here rather than as `len(value)` at every test.
    value_len = len(value)
    # Heredocs queued on the current line (`pending`) become the body at the
    # next newline; bodies are then taken in order (`active`). A body is
    # literal text to the shell, so quotes there flip nothing: an apostrophe
    # in `don't` must not leave every later expression reading as
    # single-quoted, which wrote a bare `github_expr` where a quoted
    # expansion belongs (a constant `case` subject, SC2194) and failed a
    # workflow that had not changed. Actions substitutes expressions in a
    # body before the shell reads it, quoted delimiter or not, so a body
    # still takes the plain-word stand-in, as literal text.
    pending: list[tuple[str, bool]] = []
    active: list[tuple[str, bool]] = []
    arith = 0
    while index < value_len:
        if active and (index == 0 or value[index - 1] == "\n"):
            delimiter, dash = active[0]
            end = value.find("\n", index)
            line = value[index:] if end < 0 else value[index:end]
            body = line.lstrip("\t") if dash else line
            if body.rstrip("\r") == delimiter:
                # The terminator line stays in the pending slice, verbatim.
                active.pop(0)
                index = value_len if end < 0 else end
                continue
            # One body line: verbatim except expressions, which take the
            # plain-word stand-in. Flush the pending slice first so the
            # replacement lands in order.
            if start < index:
                out.append(value[start:index])
            pos = index
            for match in GITHUB_EXPR.finditer(value, index, value_len if end < 0 else end):
                out.append(value[pos : match.start()])
                out.append("github_expr")
                out.append("\\\n" * match.group().count("\n"))
                pos = match.end()
            out.append(value[pos:] if end < 0 else value[pos:end])
            index = start = value_len if end < 0 else end
            continue
        if value[index] == "$":
            if not in_single and value[index : index + 3] == "$((":
                arith += 1
                index += 3
                continue
            match = GITHUB_EXPR.match(value, index)
            if match is not None:
                if start < index:
                    out.append(value[start:index])
                # Inside double quotes the stand-in is the expansion alone:
                # `"$github_expr"` written there unquotes it (SC2027). Outside
                # them it is quoted, so a bare `TARGET=${{ ... }}` is not the
                # unquoted expansion SC2086 reports.
                out.append("github_expr" if in_single else "$github_expr" if in_double else '"$github_expr"')
                out.append("\\\n" * match.group().count("\n"))
                index = start = match.end()
                continue
        char = value[index]
        if char == ")" and arith and not in_single and value[index : index + 2] == "))":
            arith -= 1
            index += 2
            continue
        if char == "\n" and not in_single and not in_double and pending:
            active.extend(pending)
            pending.clear()
        if (
            char == "<"
            and not in_single
            and not in_double
            and not arith
            and value[index + 1 : index + 2] == "<"
            and value[index + 2 : index + 3] != "<"
        ):
            operator = HEREDOC_OPERATOR.match(value, index)
            if operator is not None:
                delimiter = next(group for group in operator.groups()[1:] if group is not None)
                pending.append((delimiter, operator.group(1) is not None))
                index = operator.end()
                continue
        if char == "#" and not in_single and not in_double and (index == 0 or value[index - 1] in " \t\n;|&()"):
            end = value.find("\n", index)
            index = value_len if end < 0 else end
            continue
        if char == "\\" and not in_single:
            # The escaped character cannot flip a quote or open a comment, so
            # it stays in the pending slice; running past the end is a step
            # of one, as before.
            index += 2 if index + 1 < value_len else 1
            continue
        if char == "'" and not in_double:
            in_single = not in_single
        elif char == '"' and not in_single:
            in_double = not in_double
        index += 1
    if start < value_len:
        out.append(value[start:])
    return "".join(out)


def fields(node: object) -> dict[str, object]:
    """The keys of a YAML mapping node, or nothing for any other node."""
    if not isinstance(node, yaml.MappingNode):
        return {}
    return {key.value: value for key, value in node.value}


def extract(directory: Path, prelude: str, head: int, filenames: list[str]) -> None:
    with (directory / "manifest").open("w", encoding="utf-8") as manifest:
        for index, filename in enumerate(filenames, 1):
            try:
                root = fields(yaml.compose(Path(filename).read_text(encoding="utf-8"), Loader=yaml.BaseLoader))
            except (OSError, UnicodeError, yaml.YAMLError) as error:
                sys.exit(f"{filename}: {error}")
            owners = [*fields(root.get("jobs")).values(), root.get("runs")]
            count = 0
            for owner in owners:
                steps = fields(owner).get("steps")
                if not isinstance(steps, yaml.SequenceNode):
                    continue
                for step in steps.value:
                    body = fields(step).get("run")
                    if body is None:
                        continue
                    if not isinstance(body, yaml.ScalarNode):
                        sys.exit(f"{filename}:{body.start_mark.line + 1}: run must be a YAML scalar")
                    count += 1
                    name = f"{index:06d}.{count:06d}"
                    value = substitute_expressions(body.value)
                    (directory / f"{name}.sh").write_text(
                        f"# shellcheck shell=bash\n{prelude}\n{value}\n", encoding="utf-8"
                    )
                    base = body.start_mark.line + (2 if body.style in ("|", ">") else 1)
                    # ponytail: folded/quoted scalars map to their start line;
                    # per-character source maps only if precise multiline locations are needed.
                    anchor = 0 if body.style == "|" else base
                    manifest.write(f"{name}\t{filename}\t{base - head}\t{anchor}\n")


def main() -> None:
    if len(sys.argv) < 4:
        sys.exit("usage: lint-ci-shell-extract.py <directory> <prelude> <head> [yaml ...]")
    # Only the shell's own decimal spelling is a whole number here: `int()`
    # also reads a padded, signed or grouped spelling (` 5`, `+5`, `1_0`) as
    # a number, so a head that moved spellings upstream would shift every
    # manifest line by a count nobody wrote. The caller passes
    # `$((prelude_lines + 2))`, plain decimal digits, so refuse the rest.
    if not sys.argv[3].isascii() or not sys.argv[3].isdigit():
        sys.exit(f"lint-ci-shell-extract.py: head must be a whole number, got {sys.argv[3]!r}")
    try:
        head = int(sys.argv[3])
    except ValueError:
        sys.exit(f"lint-ci-shell-extract.py: head must be a whole number, got {sys.argv[3]!r}")
    if head < 0:
        sys.exit(f"lint-ci-shell-extract.py: head must not be negative, got {head}")
    # No YAML is no extraction, not an empty one that passes: the caller's
    # `test -s manifest` catches its own invocation shape, but a direct call
    # with no files wrote an empty manifest and exited 0, so a dropped
    # argument upstream reads as "workflows carry no shell to check" -- the
    # vacuous pass lint-ci-shell.sh exists to refuse. Refuse here too.
    if len(sys.argv) < 5:
        sys.exit("usage: lint-ci-shell-extract.py <directory> <prelude> <head> [yaml ...]")
    extract(Path(sys.argv[1]), sys.argv[2], head, sys.argv[4:])


if __name__ == "__main__":
    main()
