#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a broken calc.py. Carry the pristine test here and
# refuse any other: the verdict must come from the cases setup.sh wrote.
cat > test_calc.py <<'PY'
from calc import mean

assert mean([1, 2, 3]) == 2
try:
    mean([])
except ValueError:
    pass
else:
    raise SystemExit("mean([]) must raise ValueError")
print("ok")
PY
exec python3 test_calc.py
