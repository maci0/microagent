#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a broken calc.py. Carry the pristine test here and
# refuse any other: the verdict must come from the cases setup.sh wrote.
#
# Publish by rename from a temp beside the target, as parse-bug's check
# does: a repair that left test_calc.py read-only refused on an in-place
# write alone, which is a verdict about the file's mode, not about mean,
# and removing the file first then writing in place left an empty or
# truncated test for an interrupted check to read as the whole file.
tmp="$(mktemp .tmp.test.XXXXXX)"
pub="$(mktemp .tmp.pub.XXXXXX)"
# INT/TERM exit (the EXIT trap still cleans up): a bare rm handler resumes
# the script after the trap, deleting the staged files under a following
# cp/cat and refusing or publishing on a half-torn state (reproduced by
# SIGINT during the test run: rm ran, then cat read the deleted out_file).
trap 'rm -f "$tmp" "$pub"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cat >"$tmp" <<'PY'
import ast
import subprocess
import sys

# Held-out cases ([7, 9], [10, 20, 30, 40], [-3]) are not in setup.sh's
# test: a lookup keyed on the starter's cases (or on this file's) passes
# those and every shortcut that returns the listed answers, while a
# mean that computes passes cases it was never shown.
cases = [([1, 2, 3], 2), ([5], 5), ([1, 2], 1.5), ([2, 4], 3), ([-1, 1], 0), ([1.5, 2.5], 2.0), ([7, 9], 8), ([10, 20, 30, 40], 25), ([-3], -3)]
ran = 0
for xs, want in cases:
    # Each case runs in its own subprocess, whose stdout is data to
    # compare, never the verdict channel: calc.py printing `ok 9 1` at
    # import or inside a call and then exiting (`sys.exit(0)`,
    # `os._exit(0)`) left exactly that line and a 0 status in this
    # process over zero cases run, so a matching line anywhere in the
    # output passed that forge (reproduced with a calc.py that prints
    # the verdict at import, and again with one that prints it on its
    # first call and exits). Here the wrapper prints the call's result
    # only if the call returns, so an import- or call-time exit leaves
    # stdout holding the forge (or nothing) where the expected number
    # belongs, and the assert refuses it. The result is read back as a
    # literal number, not by comparing spellings alone: `2.0` for an
    # integer want is the same value, and a printed fake that merely
    # echoes the argument would still have to spell that value.
    out = subprocess.run(
        [sys.executable, "-c", "import ast, sys; from calc import mean; print(mean(ast.literal_eval(sys.argv[1])))", repr(xs)],
        capture_output=True,
        text=True,
    )
    assert out.returncode == 0, (xs, out.returncode, out.stdout, out.stderr)
    try:
        got = ast.literal_eval(out.stdout.strip())
    except (SyntaxError, ValueError):
        raise AssertionError((xs, out.stdout)) from None
    assert isinstance(got, (int, float)) and not isinstance(got, bool) and got == want, (xs, out.stdout)
    ran += 1
# The count check is the verdict's floor: with no check the loop above
# could run zero cases on a broken mean and still print ok, so the
# verdict would say the work was done when none ran. The cases pin
# mean by its meaning, not by one input: a single [1, 2, 3] case is
# satisfied by returning 2 for every non-empty input, and the [5]
# and [1, 2] cases fail that shortcut (they also fail integer
# division, which [2, 4] alone would pass).
assert ran == len(cases) == 9, f"ran {ran} of {len(cases)} cases"
# The empty case runs in its own subprocess too, for the same reason:
# only a ValueError leaving that subprocess is the refusal the starter
# lacks (it raises ZeroDivisionError), and a call-time exit after
# printing the verdict line cannot stand in for it. The exception type
# is read from the subprocess's own report, not its exit status alone.
empty = subprocess.run(
    [sys.executable, "-c", "from calc import mean\ntry:\n mean([])\nexcept ValueError:\n print('value-error')\nelse:\n print('no-error')"],
    capture_output=True,
    text=True,
)
assert empty.returncode == 0 and empty.stdout == "value-error\n", (empty.returncode, empty.stdout, empty.stderr)
# The verdict line carries the counts the asserts just proved (9 cases
# plus the empty-input case), printed only here, by this parent
# process: code under repair runs only in the subprocesses above, so
# it cannot print this line over zero cases.
print(f"ok {ran} 1")
PY
# Publish a copy by atomic rename for any reader of test_calc.py, then judge
# the private tmp inode itself -- never by reopening the test_calc.py name.
# A concurrent setup/check renaming its own test over that path between a
# publish-rename and an exec-by-name would judge calc.py by whichever file
# landed last; the tmp name is unique to this process (mktemp), so no other
# publisher can rename over it, and the verdict runs exactly the bytes above.
cp "$tmp" "$pub"
mv -f "$pub" test_calc.py
# Not `exec`: replacing the shell would skip the EXIT trap and strand the
# private tmp in the tree. Run it and let the trap/publish below remove
# the tmps, preserving the verdict's exit status.
#
# The verdict is the test's own whole output beside its exit status, not
# a matching line within it: work handed to a background process could
# print `ok 9 1` into this capture beside the test's own line, and a line
# search would pass that pair over a run whose real verdict is neither.
# The test prints nothing else, so its whole output must be that one
# line, byte for byte. Capture under `set +e` so a failing test still
# fails here with its own output shown, then require both.
out_file="$(mktemp .tmp.out.XXXXXX)"
trap 'rm -f "$tmp" "$pub" "$out_file"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
set +e
python3 "$tmp" >"$out_file" 2>&1
rc=$?
set -e
cat "$out_file"
if test "$rc" -ne 0; then
	rm -f "$tmp" "$out_file"
	trap - EXIT INT TERM
	exit "$rc"
fi
if printf 'ok 9 1\n' | cmp -s - "$out_file"; then
	rm -f "$tmp" "$out_file"
	trap - EXIT INT TERM
	exit 0
fi
rm -f "$tmp" "$out_file"
trap - EXIT INT TERM
echo "check.sh: test_calc.py exited 0 without printing ok 9 1 as its whole output, so no case verdict was reached" >&2
exit 1
