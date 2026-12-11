#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a broken duration.py. Carry the pristine test here and
# refuse any other: the verdict must come from the cases setup.sh wrote.
# Publish by rename from a temp beside the target, so a concurrent reader
# (or an interrupted check) never sees a half-written test file.
tmp="$(mktemp .tmp.test.XXXXXX)"
trap 'rm -f "$tmp"' EXIT INT TERM
cat > "$tmp" <<'PY'
from duration import parse_duration

cases = {"45s": 45, "2m": 120, "1h": 3600, "1h30m": 5400, "1h2m3s": 3723}
ran = 0
for text, want in cases.items():
    got = parse_duration(text)
    ran += 1
    assert got == want, f"{text}: got {got}, want {want}"
# An empty or truncated case list must refuse, not pass: with no count
# check the loop above runs zero cases on a broken parse_duration and
# still prints ok, so the verdict would say the work was done when none ran.
assert ran == len(cases) == 5, f"ran {ran} of {len(cases)} cases"
# The verdict line carries the count the loop just proved, and is printed
# only after it: an `ok` printed by the code under repair at import, then
# an exit before any case ran, carries no count and refuses below, where a
# bare `ok` matched it and passed a forge over zero cases.
print(f"ok {ran}")
PY
mv -f "$tmp" test_duration.py
trap - EXIT INT TERM
# The verdict is the test's own `ok 5` line beside its exit status, not the
# status alone: code under repair that exits the interpreter at import
# (`sys.exit(0)`, `os._exit(0)`) or returns from a case without printing
# would otherwise read as a pass over zero cases run, which is the same
# unrun-work verdict the count assert above refuses in the other shape.
# `ok` alone did not bind it: code printing `ok` (flushed) at import and
# exiting before the loop left exactly that line and a 0 status, so the
# bare word passed a forge over zero cases. The count is printed only
# after the loop proved it, so an import-time exit must at least forge
# `ok 5` rather than the bare word the test itself printed throughout.
# Capture under `set +e` so a failing test still fails here with its own
# output shown, then require both: exit 0 and that line.
out_file="$(mktemp .tmp.out.XXXXXX)"
trap 'rm -f "$out_file"' EXIT INT TERM
set +e
python3 test_duration.py >"$out_file" 2>&1
rc=$?
set -e
cat "$out_file"
trap - EXIT INT TERM
if test "$rc" -ne 0; then
  rm -f "$out_file"
  exit "$rc"
fi
if grep -qx 'ok 5' "$out_file"; then
  rm -f "$out_file"
else
  rm -f "$out_file"
  echo "check.sh: test_duration.py exited 0 without printing ok, so no case verdict was reached" >&2
  exit 1
fi
