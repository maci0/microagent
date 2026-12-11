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
publish() {
  tmp="$(mktemp .tmp.XXXXXX)"
  trap 'rm -f "$tmp"' EXIT INT TERM
  cat >"$tmp"
  mv -f "$tmp" "$1"
  trap - EXIT INT TERM
}
publish calc.py <<'PY'
def mean(xs):
    total = 0
    for x in xs:
        total += x
    return total / len(xs)
PY
publish test_calc.py <<'PY'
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
print("ok")
PY
