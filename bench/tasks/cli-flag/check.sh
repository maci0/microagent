#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a wc.py that never learned --unique. Carry the pristine
# test here and refuse any other: the verdict must come from the cases
# setup.sh wrote, exactly as parse-bug's check does.
#
# `set -e` is load-bearing, not habit: without it a failed write of the
# pristine test (a test_wc.py the repair left read-only, say) fell through
# to `exec python3 test_wc.py` over the weakened file still on disk, and
# printed ok for a wc.py that never learned --unique. Removing the
# read-only file first makes the write unconditional; set -e makes a
# write that still fails refuse instead of judging the tree by the test
# the tree wrote for itself.
#
# The cases pin --unique by its meaning, not by one input's arithmetic:
# a single "a b a" input is also satisfied by counting words minus one
# and by answering 2 whenever the flag is present, so the second input
# has all-distinct words and the third has one word repeated. A fix
# that counts distinct words passes all three; either shortcut fails
# at least one.
set -e
rm -f test_wc.py
cat > test_wc.py <<'PY'
import subprocess

ran = 0

def run(args, text):
    global ran
    out = subprocess.run(["python3", "wc.py", *args], input=text, capture_output=True, text=True)
    assert out.returncode == 0, out
    ran += 1
    return out.stdout.strip()

assert run([], "a b a") == "3"
assert run(["--unique"], "a b a") == "2"
assert run(["--unique"], "a b c") == "3"
assert run(["--unique"], "a a a") == "1"
assert run([], "") == "0"
assert run(["--unique"], "") == "0"
# An empty or truncated case list must refuse, not pass: with no count
# check a write the shell truncated but reported success on runs zero
# cases and still prints ok. `set -e` above refuses a write that
# reports failure; this refuses one that reports nothing.
assert ran == 6, f"ran {ran} of 6 cases"
print("ok")
PY
exec python3 test_wc.py
