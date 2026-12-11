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

# Prefer libyaml when the installed PyYAML was built with it: composing the
# four workflow files dominates this script's runtime in the pure-Python
# parser (~8 ms/file vs ~0.4 ms/file measured; the substitute scan over the
# extracted bodies is under 1 ms/file). The node tree this script reads --
# mapping/sequence/scalar shape, `value`, `style` for block scalars, and
# `start_mark.line` -- is identical under CSafeLoader except plain scalars
# report style '' where BaseLoader reports None; `extract` normalizes that
# one spelling so the manifest lines cannot depend on which parser ran.
# A PyYAML built without libyaml has no CSafeLoader attribute and keeps the
# pure loader, so the check still runs everywhere the pinned requirements do.
YAML_LOADER = getattr(yaml, "CSafeLoader", None) or yaml.BaseLoader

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
HEREDOC_OPERATOR = re.compile(
    r"<<(-)?[ \t]*(?:\\('[^'\n]*'|\"[^\"\n]*\"|[A-Za-z_][A-Za-z0-9_]*)|"
    r"'([^'\n]*)'|\"([^\"\n]*)\"|([A-Za-z_][A-Za-z0-9_]*))"
)


def _body_line(value: str, out: list[str], start: int, index: int, active: list[tuple[str, bool]]) -> tuple[int, int]:
    """Consume one heredoc body line at `index`, returning the new slice bounds."""
    value_len = len(value)
    delimiter, dash = active[0]
    end = value.find("\n", index)
    line = value[index:] if end < 0 else value[index:end]
    body = line.lstrip("\t") if dash else line
    if body.rstrip("\r") == delimiter:
        # The terminator line stays in the pending slice, verbatim.
        active.pop(0)
        return (value_len if end < 0 else end), start
    if end == index:
        # An empty body line: the slice holds nothing to rewrite, but
        # returning `end` as the next index would hand the caller the same
        # line-start again -- `value[index - 1]` is still the previous
        # newline -- and its body loop would spin on this line forever,
        # so the gate hangs rather than reporting. Step past the newline,
        # leaving it in the pending slice for the next flush.
        return end + 1, start
    # One body line: verbatim except expressions, which take the
    # plain-word stand-in. Flush the pending slice first so the
    # replacement lands in order.
    if start < index:
        out.append(value[start:index])
    line_end = value_len if end < 0 else end
    consumed = _body_expressions(value, out, index, line_end)
    return consumed, consumed


def _body_expressions(value: str, out: list[str], index: int, line_end: int) -> int:
    """Append one heredoc body span with its expressions stood in.

    An expression may span lines: Actions substitutes it before the shell
    reads the body, so a `${{` opened on one body line and closed on a later
    one is one expression, not a literal on this line and body text on the
    next. Matching only within the first line left it in the extracted body
    verbatim, where shellcheck reads `${{` as a syntax error and reports
    the line beside the real finding. The match is anchored at a `${{`
    found within the first line but may end in a later one; the rest of the
    line it ends on is still heredoc body, so the span runs to that line's
    end rather than handing it back to the ordinary scan as shell text.
    """
    value_len = len(value)
    pos = scan = index
    end_of_span = line_end
    while True:
        at = value.find("${{", scan, end_of_span)
        if at < 0:
            break
        match = GITHUB_EXPR.match(value, at)
        if match is None:
            # No closing `}}` anywhere: not an expression Actions would
            # substitute, so it stays verbatim for the checker to refuse.
            # Only the search cursor advances; `pos` still owes the text
            # from here to the next real expression, or to span end.
            scan = at + 3
            continue
        out.append(value[pos:at])
        out.append("github_expr")
        out.append("\\\n" * match.group().count("\n"))
        pos = scan = match.end()
        if pos > end_of_span:
            next_end = value.find("\n", pos)
            end_of_span = value_len if next_end < 0 else next_end
    out.append(value[pos:end_of_span])
    return end_of_span


def _expression(value: str, out: list[str], start: int, index: int, standin: str) -> tuple[int, int] | None:
    """Replace the expression at `index`, or None when no expression starts there.

    Inside double quotes the stand-in is the expansion alone:
    `"$github_expr"` written there unquotes it (SC2027). Outside them it is
    quoted, so a bare `TARGET=${{ ... }}` is not the unquoted expansion
    SC2086 reports.
    """
    match = GITHUB_EXPR.match(value, index)
    if match is None:
        return None
    if start < index:
        out.append(value[start:index])
    out.append(standin)
    # `match.end()` is where the scan resumes: a newline inside the replaced
    # span is already past it, and the stand-in re-emits one continuation per
    # such newline to keep later lines aligned. Counting them in the span
    # `value[index:match.end()]` only, rather than in the whole match text,
    # keeps a match that starts past `index` — there is none here, the match
    # is anchored at `index` — from double-counting.
    out.append("\\\n" * value.count("\n", index, match.end()))
    return match.end(), match.end()


def _dollar(
    value: str, out: list[str], start: int, index: int, quotes: tuple[bool, bool]
) -> tuple[int, int, bool] | None:
    """Take the `$` at `index`: open arithmetic, or replace an expression there.

    Returns the new scan index and slice start, and whether arithmetic
    opened for the caller to count, or None when the `$` opens neither --
    a plain expansion the ordinary scan steps over. `quotes` is the
    caller's `(in_single, in_double)` pair, packed so the helper stays at
    the argument cap; the stand-in follows it, as `_expression` spells it.
    """
    in_single, in_double = quotes
    if not in_single and value[index : index + 3] == "$((":
        return index + 3, start, True
    standin = "github_expr" if in_single else "$github_expr" if in_double else '"$github_expr"'
    replaced = _expression(value, out, start, index, standin)
    if replaced is None:
        return None
    return replaced[0], replaced[1], False


def _heredoc_at(value: str, index: int) -> tuple[tuple[str, bool], int] | None:
    """The `(delimiter, quoted)` queued by a heredoc operator at `index`, and its end."""
    operator = HEREDOC_OPERATOR.match(value, index)
    if operator is None:
        return None
    delimiter = next(group for group in operator.groups()[1:] if group is not None)
    return (delimiter, operator.group(1) is not None), operator.end()


def _pending_heredoc(
    value: str, index: int, *, in_single: bool, in_double: bool, arith: int
) -> tuple[tuple[str, bool], int] | None:
    """The heredoc queued at `index` when one starts there in ordinary shell text."""
    if (
        value[index] != "<"
        or in_single
        or in_double
        or arith
        or value[index + 1 : index + 2] != "<"
        or value[index + 2 : index + 3] == "<"
        # A herestring `<<<WORD`: the third `<` is part of this operator, so
        # the `<<` starting at its second `<` is not a heredoc either. Without
        # this, `cat <<<EOF` queued a heredoc named EOF, every following line
        # read as literal body text (plain-word stand-in, quotes frozen), and
        # an unquoted-expansion finding on such a line was hidden.
        or value[index - 1 : index] == "<"
    ):
        return None
    return _heredoc_at(value, index)


def _step_tail(
    value: str, index: int, value_len: int, *, in_single: bool, in_double: bool
) -> tuple[int, bool, bool, bool]:
    """One comment, escape, or quote step at `index`; the last flag says one fired."""
    char = value[index]
    if char == "#" and not in_single and not in_double and (index == 0 or value[index - 1] in " \t\n;|&()"):
        end = value.find("\n", index)
        return (value_len if end < 0 else end), in_single, in_double, True
    if char == "\\" and not in_single:
        # The escaped character cannot flip a quote or open a comment, so
        # it stays in the pending slice; running past the end is a step
        # of one, as before.
        return index + (2 if index + 1 < value_len else 1), in_single, in_double, True
    if char == "'" and not in_double:
        return index + 1, not in_single, in_double, True
    if char == '"' and not in_single:
        return index + 1, in_single, not in_double, True
    return index + 1, in_single, in_double, True


# Every character that can change how the scan steps from here: a `$` may open
# an expression or `((`, `)` may close arithmetic, `<` may open a heredoc, a
# newline may activate one, `#` may open a comment, `\` escapes the next
# character, and `'`/`"` flip quote state. An ordinary run holds none of them.
SPECIALS = re.compile(r"[$)<\n#\\'\"]")
SPECIALS_CHARS = frozenset("$)<\n#\\'\"")


def _ordinary_run_end(value: str, index: int, value_len: int) -> int:
    """Index where the ordinary run starting at `index` ends.

    The first special at or after `index`, or `value_len` when there is none.
    A `#` that opens no comment (no word boundary before it) is ordinary
    text, so the run extends past it exactly as `_step_tail` would step over
    it one character at a time. Landing ON the special that ends the run is
    the point: the caller then runs quote state and its `$`/`<`/`((` checks on
    it in their original order, rather than stepping its tail here past
    those checks — stepping in the same iteration would flip a quote before
    a following expression was seen, so one right after a quote was missed.

    A special sitting at `index` is the common case in quote-dense text, and
    it needs no search at all: the run is empty there unless the special is a
    `#` no word boundary precedes, which is ordinary text the run extends
    past. Testing the one character before searching keeps the regex — one
    C scan for the run that actually has length — off every empty run, where
    the match object it builds was the whole cost.
    """
    first = value[index]
    if first in SPECIALS_CHARS and not (first == "#" and index > 0 and value[index - 1] not in " \t\n;|&()"):
        return index
    search_from = index + 1 if first == "#" else index
    nxt = SPECIALS.search(value, search_from)
    plain_end = value_len if nxt is None else nxt.start()
    while (
        plain_end < value_len and value[plain_end] == "#" and plain_end > 0 and value[plain_end - 1] not in " \t\n;|&()"
    ):
        nxt = SPECIALS.search(value, plain_end + 1)
        plain_end = value_len if nxt is None else nxt.start()
    return plain_end


def _run_step(
    value: str, index: int, value_len: int, *, in_single: bool, in_double: bool
) -> tuple[int, bool, bool] | object:
    """Advance over the ordinary run at `index`, or take the tail step at it.

    A run that reaches the end consumes the rest of the body. A run of zero
    length leaves its special in hand for the caller's checks and tail step,
    in their original order, so the tail step is taken here instead.
    """
    plain_end = _ordinary_run_end(value, index, value_len)
    if plain_end >= value_len:
        return value_len, in_single, in_double
    if plain_end == index:
        index, in_single, in_double, _ = _step_tail(value, index, value_len, in_single=in_single, in_double=in_double)
        return index, in_single, in_double
    return plain_end, in_single, in_double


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
            index, start = _body_line(value, out, start, index, active)
            continue
        # `$` is the only ordinary character that can open arithmetic or an
        # expression: both are taken in one helper so this loop's branch
        # count stays at the cap, and the helper says whether it opened
        # arithmetic for the count below.
        if value[index] == "$":
            dollar = _dollar(value, out, start, index, (in_single, in_double))
            if dollar is not None:
                index, start, opened = dollar
                arith += opened
                continue
        char = value[index]
        if char == ")" and arith and not in_single and value[index : index + 2] == "))":
            arith -= 1
            index += 2
            continue
        if char == "\n" and not in_single and not in_double and pending:
            active.extend(pending)
            pending.clear()
        # `_pending_heredoc`'s own guard, spelled at the call site so the
        # common ordinary character -- not `<`, or quoted, or in arithmetic
        # -- never pays a call to be told no: the guard is the helper's first
        # test verbatim, and the helper still decides every `<` that passes it.
        if value[index] == "<" and not in_single and not in_double and not arith:
            queued = _pending_heredoc(value, index, in_single=in_single, in_double=in_double, arith=arith)
            if queued is not None:
                pending.append(queued[0])
                index = queued[1]
                continue
        # Ordinary run: jump to the next character that could change how the
        # scan steps (see `_ordinary_run_end`) instead of stepping one
        # character at a time through the bulk of the body. Nothing inside
        # such a run can flip a quote, open a comment or heredoc, open `((`,
        # close `))`, or start an expression, and `pending`/`active`/`arith`
        # only change at a newline, which is among the specials, so quote
        # state carries across the jump unchanged and no heredoc body is
        # entered by crossing one.
        # `_run_step`'s decision spelled here, so a step does not pay that
        # call on top of `_ordinary_run_end`'s: a special at `index` steps
        # through `_step_tail` exactly as `_run_step` did, and a run lands
        # where `_ordinary_run_end` stopped, quote state carried unchanged.
        plain_end = _ordinary_run_end(value, index, value_len)
        stepped = (
            _step_tail(value, index, value_len, in_single=in_single, in_double=in_double)
            if plain_end == index
            else (plain_end, in_single, in_double, False)
        )
        index, in_single, in_double = stepped[0], stepped[1], stepped[2]
    if start < value_len:
        out.append(value[start:])
    return "".join(out)


def fields(node: object) -> dict[str, object]:
    """The keys of a YAML mapping node, or nothing for any other node."""
    if not isinstance(node, yaml.MappingNode):
        return {}
    return {key.value: value for key, value in node.value}


def refuse_bad_owner(filename: str, owner: object) -> None:
    """Refuse one job/`runs` owner whose steps/step shape the runner rejects."""
    if owner is None:
        return
    if not isinstance(owner, yaml.MappingNode):
        sys.exit(f"{filename}:{owner.start_mark.line + 1}: job and runs must be YAML mappings")
    steps = fields(owner).get("steps")
    if steps is not None and not isinstance(steps, yaml.SequenceNode):
        sys.exit(f"{filename}:{steps.start_mark.line + 1}: steps must be a YAML sequence")
    if isinstance(steps, yaml.SequenceNode):
        for step in steps.value:
            if not isinstance(step, yaml.MappingNode):
                sys.exit(f"{filename}:{step.start_mark.line + 1}: step must be a YAML mapping")


def refuse_bad_shapes(filename: str, root: dict[str, object]) -> None:
    """Refuse present-but-wrong jobs/runs/steps/step shapes by name.

    `fields` reads a non-mapping shape as an empty one, so a workflow whose
    `jobs`/`runs`/`steps` stopped being the mapping/sequence the runner
    requires extracted zero bodies and lint-ci-shell.sh reported a green
    run over work no step carried -- the vacuous pass this gate exists to
    refuse when a shape changes under it. A document with no jobs or runs
    at all is left alone: the caller's non-empty-manifest check over the
    whole file list is what refuses a tree with no shell in it.
    """
    if not root:
        return
    jobs = root.get("jobs")
    if jobs is not None and not isinstance(jobs, yaml.MappingNode):
        sys.exit(f"{filename}:{jobs.start_mark.line + 1}: jobs must be a YAML mapping")
    runs = root.get("runs")
    if runs is not None and not isinstance(runs, yaml.MappingNode):
        sys.exit(f"{filename}:{runs.start_mark.line + 1}: runs must be a YAML mapping")
    for owner in [*fields(jobs).values(), runs]:
        refuse_bad_owner(filename, owner)


def extract(directory: Path, prelude: str, head: int, filenames: list[str]) -> None:
    with (directory / "manifest").open("w", encoding="utf-8") as manifest:
        for index, filename in enumerate(filenames, 1):
            try:
                root = fields(yaml.compose(Path(filename).read_text(encoding="utf-8"), Loader=YAML_LOADER))
            except (OSError, UnicodeError, yaml.YAMLError) as error:
                sys.exit(f"{filename}: {error}")
            refuse_bad_shapes(filename, root)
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
                    # '' (libyaml plain) and None (pure plain) are one style.
                    style = body.style or None
                    base = body.start_mark.line + (2 if style in ("|", ">") else 1)
                    # ponytail: folded/quoted scalars map to their start line;
                    # per-character source maps only if precise multiline locations are needed.
                    anchor = 0 if style == "|" else base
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
