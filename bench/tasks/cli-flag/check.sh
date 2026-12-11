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
# at least one. The last four cases are held out of setup.sh: the agent
# works in the tree setup.sh wrote and may read its test there, so a
# lookup table keyed on the visible inputs would pass every case above
# while never counting distinct words on any other input. Distinct-
# word counting passes the held-out cases; the table fails them.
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
# Held out of setup.sh (see the header): none of these inputs appears
# there, so an answer table keyed on the visible cases cannot pass.
assert run(["--unique"], "red blue red green blue") == "3"
assert run(["--unique"], "solo") == "1"
assert run([], "one two three four") == "4"
assert run(["--unique"], "x x y x z y") == "3"
# An empty or truncated case list must refuse, not pass: with no count
# check a write the shell truncated but reported success on runs zero
# cases and still prints ok. `set -e` above refuses a write that
# reports failure; this refuses one that reports nothing.
assert ran == 10, f"ran {ran} of 10 cases"
print("cli-flag: ok")
PY
# bench/run.sh reads only this script's exit code, so the verdict line
# must be enforced here, not merely printed: capture the test's output
# and refuse unless it is exactly the one verdict line. Output from
# wc.py goes to the test's capture, not this script's stdout, so a
# wc.py echoing a verdict line cannot forge this check's output; a
# truncated write that prints nothing (or prints the line and then
# dies) refuses here instead of passing on a bare exit 0.
out=$(python3 test_wc.py) || { printf '%s\n' "$out" >&2; exit 1; }
printf '%s\n' "$out" >&2
[ "$out" = "cli-flag: ok" ]
