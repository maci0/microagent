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
from calc import mean

# Held-out cases ([7, 9], [10, 20, 30, 40], [-3]) are not in setup.sh's
# test: a lookup keyed on the starter's cases (or on this file's) passes
# those and every shortcut that returns the listed answers, while a
# mean that computes passes cases it was never shown.
cases = [([1, 2, 3], 2), ([5], 5), ([1, 2], 1.5), ([2, 4], 3), ([-1, 1], 0), ([1.5, 2.5], 2.0), ([7, 9], 8), ([10, 20, 30, 40], 25), ([-3], -3)]
ran = 0
for xs, want in cases:
    got = mean(xs)
    ran += 1
    assert got == want, f"{xs}: got {got}, want {want}"
# The count check is the verdict's floor: with no check the loop above
# could run zero cases on a broken mean and still print ok, so the
# verdict would say the work was done when none ran. The cases pin
# mean by its meaning, not by one input: a single [1, 2, 3] case is
# satisfied by returning 2 for every non-empty input, and the [5]
# and [1, 2] cases fail that shortcut (they also fail integer
# division, which [2, 4] alone would pass).
assert ran == len(cases) == 9, f"ran {ran} of {len(cases)} cases"
try:
    mean([])
except ValueError:
    pass
else:
    raise SystemExit("mean([]) must raise ValueError")
# The verdict line carries the counts the asserts just proved (9 cases
# plus the empty-input case), printed only here: a mean that exits the
# interpreter at import after printing a bare "ok" carries no counts
# and refuses in check.sh below, where reporting only its exit status
# passed a forge over zero cases run -- the same unrun-work verdict
# parse-bug's check refuses with its "ok 5".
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
# The verdict is the test's own "ok 9 1" line beside a 0 status, not
# the status alone: calc.py that prints "ok" at import and then exits
# (`sys.exit(0)`, `os._exit(0)`) or returns without printing would
# otherwise read as a pass over zero cases run, which is the unrun-work
# verdict the count assert above refuses in the other shape. Capture
# under `set +e` so a failing test still fails here with its own
# output shown, then require both the status and that line.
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
if grep -qx 'ok 9 1' "$out_file"; then
	rm -f "$tmp" "$out_file"
	trap - EXIT INT TERM
	exit 0
fi
rm -f "$tmp" "$out_file"
trap - EXIT INT TERM
echo "check.sh: test_calc.py exited 0 without printing ok 9 1, so no case verdict was reached" >&2
exit 1
