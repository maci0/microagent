#!/bin/sh
# Broken module + the test that defines "done". The starter must fail its
# check: a calc.py that already raises on [] passes with no edit at all, so
# every harness reads pass and +0/-0 in seconds while having done no work,
# and a regression in the agent loop is credited as a correct fix.
set -e
# Write each file to a temp beside its target, then rename, as parse-bug's
# setup does: an interrupted or concurrent run must never leave a
# half-written calc.py or test_calc.py where the next step reads it as the
# whole file, and a truncated test that still prints ok would pass a
# broken mean. `set -e` plus the rename makes a failed write refuse
# rather than judge the tree by a partial file.
# Stage both files first, publish second: publishing calc.py before its
# test is staged lets a concurrent check/read see the new module against
# the previous test (or a torn pair if a second setup interleaves its two
# renames). Staging all tmps, then renaming back-to-back, narrows that
# window to the two renames themselves -- POSIX cannot rename two paths
# atomically, so this is the smallest race-free ordering available in sh.
# The trap names every staged tmp at once: a per-publish trap replaced by
# the next publish stranded the earlier tmp on interruption.
stage_calc="$(mktemp .tmp.calc.XXXXXX)"
stage_test="$(mktemp .tmp.test.XXXXXX)"
# INT/TERM exit like check.sh's: the EXIT trap still removes both staged
# files, and a bare rm handler would resume into the renames below and
# publish a pair the interrupt meant to stop.
trap 'rm -f "$stage_calc" "$stage_test"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cat >"$stage_calc" <<'PY'
def mean(xs):
    total = 0
    for x in xs:
        total += x
    return total / len(xs)
PY
cat >"$stage_test" <<'PY'
from calc import mean

cases = [([1, 2, 3], 2), ([5], 5), ([1, 2], 1.5), ([2, 4], 3), ([-1, 1], 0), ([1.5, 2.5], 2.0)]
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
assert ran == len(cases) == 6, f"ran {ran} of {len(cases)} cases"
try:
    mean([])
except ValueError:
    pass
else:
    raise SystemExit("mean([]) must raise ValueError")
# Counts beside the verdict, as check.sh's pristine copy prints its
# own: a bare "ok" is forgeable at import over zero cases run.
print(f"ok {ran} 1")
PY

mv -f "$stage_calc" calc.py
mv -f "$stage_test" test_calc.py
trap - EXIT INT TERM
