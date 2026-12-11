#!/bin/sh
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a wc.py that never learned --unique. Carry the pristine
# test here and refuse any other: the verdict must come from the cases
# setup.sh wrote, exactly as parse-bug's check does.
cat > test_wc.py <<'PY'
import subprocess

out = subprocess.run(["python3", "wc.py"], input="a b a", capture_output=True, text=True)
assert out.stdout.strip() == "3", out
out = subprocess.run(["python3", "wc.py", "--unique"], input="a b a", capture_output=True, text=True)
assert out.stdout.strip() == "2", out
print("ok")
PY
exec python3 test_wc.py
