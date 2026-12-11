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
print("ok")
PY
mv -f "$tmp" test_duration.py
trap - EXIT INT TERM
exec python3 test_duration.py
