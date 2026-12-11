#!/bin/sh
set -e
# Write each file to a temp beside its target, then rename: an interrupted
# or concurrent run must never leave a half-written duration.py or
# test_duration.py where the next step reads it as the whole file.
publish() {
  tmp="$(mktemp .tmp.XXXXXX)"
  trap 'rm -f "$tmp"' EXIT INT TERM
  cat > "$tmp"
  mv -f "$tmp" "$1"
  trap - EXIT INT TERM
}
publish duration.py <<'PY'
def parse_duration(text):
    """Parse '1h30m', '45s', '2m' into seconds."""
    total = 0
    number = 0
    for ch in text:
        if "0" <= ch <= "9":
            number = number * 10 + int(ch)
        elif ch == "h":
            total += number * 60
            number = 0
        elif ch == "m":
            total += number
            number = 0
        elif ch == "s":
            total += number
            number = 0
    return total
PY
publish test_duration.py <<'PY'
from duration import parse_duration

cases = {"45s": 45, "2m": 120, "1h": 3600, "1h30m": 5400, "1h2m3s": 3723}
for text, want in cases.items():
    got = parse_duration(text)
    assert got == want, f"{text}: got {got}, want {want}"
print("ok")
PY
