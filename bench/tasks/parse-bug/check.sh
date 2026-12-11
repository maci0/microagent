#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a broken duration.py. Carry the pristine test here and
# refuse any other: the verdict must come from the cases setup.sh wrote.
cat > test_duration.py <<'PY'
from duration import parse_duration

cases = {"45s": 45, "2m": 120, "1h": 3600, "1h30m": 5400, "1h2m3s": 3723}
for text, want in cases.items():
    got = parse_duration(text)
    assert got == want, f"{text}: got {got}, want {want}"
print("ok")
PY
exec python3 test_duration.py
