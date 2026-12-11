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
trap 'rm -f "$tmp" "$pub"' EXIT INT TERM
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
print("ok")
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
# private tmp in the tree. Run it and let the trap remove it, preserving
# the verdict's exit status.
set +e
python3 "$tmp"
rc=$?
set -e
rm -f "$tmp"
trap - EXIT INT TERM
exit "$rc"
