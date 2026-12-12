#!/bin/sh
set -e
# The test file lives beside the code under repair, so a weakened or deleted
# test would pass a broken duration.py. Carry the pristine test here and
# refuse any other: the verdict must come from the cases setup.sh wrote.
# Publish by rename from a temp beside the target, so a concurrent reader
# (or an interrupted check) never sees a half-written test file.
tmp="$(mktemp .tmp.test.XXXXXX)"
pub="$(mktemp .tmp.pub.XXXXXX)"
trap 'rm -f "$tmp" "$pub"' EXIT INT TERM
cat > "$tmp" <<'PY'
import subprocess
import sys

# The first five cases are setup.sh's; the last four are held out of it:
# a lookup table keyed on the starter's inputs passes those five while
# never parsing any other, so a parser is judged only on inputs it was
# not shown (as cli-flag's and empty-mean's checks already hold them).
cases = {"45s": 45, "2m": 120, "1h": 3600, "1h30m": 5400, "1h2m3s": 3723, "0s": 0, "1m15s": 75, "2h45m": 9900, "10h": 36000}
# All nine cases run in one child process, which imports duration once
# and prints each call's result as its own line only if the call
# returns. The parent compares the child's whole stdout against the
# expected nine lines, so an import- or call-time exit (`sys.exit(0)`,
# `os._exit(0)`) leaves fewer lines (or the forge's own line) where the
# expected numbers belong and the compare refuses it -- the same
# guarantee the per-case subprocesses gave, without nine interpreter
# starts for nine short inputs. A raise in the child is a nonzero
# exit, refused the same way.
out = subprocess.run(
    [
        sys.executable,
        "-c",
        "import sys\nfrom duration import parse_duration\nfor a in sys.argv[1:]:\n    print(parse_duration(a))\n",
        *cases,
    ],
    capture_output=True,
    text=True,
)
assert out.returncode == 0, (out.returncode, out.stdout, out.stderr)
want = "".join(f"{value}\n" for value in cases.values())
assert out.stdout == want, (out.stdout, want)
ran = len(cases)
# An empty or truncated case list must refuse, not pass: with no count
# check the compare above runs zero cases on a broken parse_duration
# and still prints ok, so the verdict would say the work was done when
# none ran.
assert ran == len(cases) == 9, f"ran {ran} of {len(cases)} cases"
# The verdict line carries the count the assert just proved, and is printed
# only after it, by this parent process: code under repair runs only in
# the child above, so it cannot print this line over zero cases.
print(f"ok {ran}")
PY
# Publish a copy by atomic rename for any reader of test_duration.py, then
# judge the private tmp inode itself -- never by reopening the published
# name, as empty-mean's check does: a concurrent setup/check renaming its
# own test over that path between publish and exec would judge duration.py
# by whichever file landed last, and the tmp name is unique to this process.
cp "$tmp" "$pub"
mv -f "$pub" test_duration.py
# The verdict is the test's own whole output beside its exit status, not
# a matching line within it: work handed to a background process could
# print `ok 9` into this capture beside the test's own line, and a line
# search would pass that pair over a run whose real verdict is neither.
# The test prints nothing else, so its whole output must be that one
# line, byte for byte. Not `exec`: replacing the shell would skip the
# EXIT trap and strand the private tmp in the tree.
# Capture under `set +e` so a failing test still fails here with its own
# output shown, then require both: exit 0 and that whole output.
out_file="$(mktemp .tmp.out.XXXXXX)"
trap 'rm -f "$tmp" "$pub" "$out_file"' EXIT INT TERM
set +e
python3 "$tmp" >"$out_file" 2>&1
rc=$?
set -e
cat "$out_file"
if test "$rc" -ne 0; then
  rm -f "$tmp" "$out_file"
  trap - EXIT INT TERM
  exit "$rc"
fi
if printf 'ok 9\n' | cmp -s - "$out_file"; then
  rm -f "$tmp" "$out_file"
  trap - EXIT INT TERM
  exit 0
fi
rm -f "$tmp" "$out_file"
trap - EXIT INT TERM
echo "check.sh: test_duration.py exited 0 without printing ok 9 as its whole output, so no case verdict was reached" >&2
exit 1
