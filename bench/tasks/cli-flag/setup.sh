#!/bin/sh
set -e
cat > wc.py <<'PY'
import sys

def count(text):
    return len(text.split())

def main(argv):
    print(count(sys.stdin.read()))

if __name__ == "__main__":
    main(sys.argv[1:])
PY
cat > test_wc.py <<'PY'
import subprocess

def run(args, text):
    out = subprocess.run(["python3", "wc.py", *args], input=text, capture_output=True, text=True)
    assert out.returncode == 0, out
    return out.stdout.strip()

assert run([], "a b a") == "3"
assert run(["--unique"], "a b a") == "2"
assert run(["--unique"], "a b c") == "3"
assert run(["--unique"], "a a a") == "1"
assert run([], "") == "0"
assert run(["--unique"], "") == "0"
print("ok")
PY
