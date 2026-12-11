# shellcheck shell=sh
# Monotonic nanoseconds, as a sourced shell function. Not meant to be run.
#
# POSIX sh has no monotonic clock, so these scripts reached for `date +%s`,
# which reads a clock NTP and an admin can step. A step inside a run makes
# end-start negative or an hour long, and that number is appended to
# results.jsonl as if it had been measured. (BSD date also has no %N, so the
# sub-second form silently measured the literal string "1756...N" on the machine
# that wrote it.)
#
# The sources below are tried in order. Reading another process is the only way
# to reach a monotonic clock from sh, hence the awk and perl calls. Each source
# is used only if it prints a number, and every source answers in nanoseconds: a
# source that fails has to fall through rather than poison the difference with a
# wrong unit.
#
# The sources do NOT answer the same question. `/proc/uptime` includes time
# spent in suspend (it is CLOCK_BOOTTIME in effect); perl's CLOCK_MONOTONIC
# stops while suspended. A pair that reads its start from one source and its
# end from the other subtracts unlike quantities and books the suspend (or
# the whole uptime) as harness time. The callers read the two ends in
# separate command substitutions, so no pin set by one reading survives into
# the next: the only rule that holds across a pair is per reading - perl
# present means perl or refusal, never the uptime clock, and a host without
# perl says once on stderr that its durations are suspend-inclusive and not
# comparable with a perl reading, rather than recording them beside perl
# durations as if they were the same quantity. A refusal is the no-clock
# row callers already write; a mixed subtraction is a number nobody measured.
#
#   perl Time::HiRes  CLOCK_MONOTONIC, stops during suspend (macOS ships perl)
#   /proc/uptime      Linux, 10 ms resolution, includes suspend
#
# There is no third source. `date` was one and is gone: a wall clock is not a
# fallback for a measurement, it is a different quantity, so a host with neither
# source above is told no duration was measured rather than handed one.
monotonic_ns() {
	if command -v perl >/dev/null 2>&1; then
		# The constant has to be Time::HiRes's own: a bare CLOCK_MONOTONIC in
		# the main package is not defined and reads CLOCK_REALTIME instead.
		# clock_gettime answers in seconds as a double, not nanoseconds:
		# scalar context is the only form it has, and `sec * 1000000000`
		# in one multiply rounds the whole reading to the double spacing
		# at that magnitude (256 ns at a day of uptime, 32 us at a year),
		# so the integer and fractional parts are split before scaling:
		# the fraction is below one second and its nanoseconds stay exact
		# to the double's resolution of a sub-second value. Rounding the
		# fraction half-up, rather than truncating it, keeps the split
		# reading no farther from the double than the multiply was. The two
		# parts are printed apart and joined as digits, carry included:
		# `$sec * 1000000000` in one multiply overflows a signed 64-bit IV
		# past ~292 years of uptime and prints garbage there, while the
		# split spelling stays exact in the decimal digits a shell reads.
		#
		# A perl that is installed but does not answer refuses here: falling
		# through to /proc/uptime would let the second reading of a pair
		# (the callers read start and end in separate command substitutions,
		# so no variable set here survives into the next reading) subtract a
		# suspend-inclusive uptime from a CLOCK_MONOTONIC start, which is a
		# duration of neither clock. Refusing is the no-clock row the
		# callers already write.
		value=$(perl -MTime::HiRes -e \
			'my $s = Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()); my $sec = int($s); my $frac = int(($s - $sec) * 1000000000 + 0.5); if ($frac >= 1000000000) { $frac -= 1000000000; $sec += 1; } printf "%d%09d\n", $sec, $frac' 2>/dev/null) || value=
		case "$value" in
		'' | *[!0-9]*)
			printf '%s\n' 'bench/monotonic.sh: perl is installed but its CLOCK_MONOTONIC reading failed, so no duration measured here can be trusted; refusing rather than subtracting a different clock' >&2
			return 1
			;;
		*) printf '%s\n' "$value"; return 0 ;;
		esac
	fi
	if [ -r /proc/uptime ]; then
		# Perl is absent, not failing: this shell never had a CLOCK_MONOTONIC
		# reading to mix with, on either end of the pair. $1 is system uptime
		# in seconds, suspend included: see the header for why that makes
		# these durations a different quantity, named once on stderr rather
		# than recorded beside perl durations as if they were the same one.
		# Every caller reads this through a command substitution
		# (`start=$(monotonic_ns)`), which forks: a variable set here dies
		# with that subshell and the next reading warns again -- one warning
		# per reading of a long run, not once per run, and no variable a
		# subshell sets reaches its parent. Naming the fallback once per
		# run can only be done where the run's own shell still runs, so
		# it is done when this file is sourced (below), and a caller that
		# sources it in a command substitution of its own warns once for
		# that substitution instead. This test stays as the guard for a
		# caller that unset the flag after sourcing.
		if [ -z "${MONOTONIC_WARNED:-}" ]; then
			MONOTONIC_WARNED=1
			printf '%s\n' 'bench/monotonic.sh: no perl clock here, so durations are read from /proc/uptime: they include time spent suspended and are not comparable with a CLOCK_MONOTONIC reading' >&2
		fi
		# Split in the spelling, not in doubles: $1 * 1000000000 past
		# 2**53 nanoseconds (about 104 days of uptime) is rounded to the
		# double spacing there, so 34560000.12 printed ...996 for a true
		# ...000. Concatenating the whole seconds with the fraction padded
		# to nine digits is exact at any uptime /proc/uptime can spell;
		# a tenth digit, which its centisecond spelling never carries,
		# rounds half-up the way the perl reading above rounds.
		value=$(awk '{ n = split($1, a, "."); s = a[1]; while (length(s) > 1 && substr(s, 1, 1) == "0") s = substr(s, 2); f = (n > 1 ? a[2] : ""); if (length(f) > 9) { r = substr(f, 10, 1) >= "5"; f = substr(f, 1, 9) } else f = f substr("000000000", 1, 9 - length(f)); if (n > 1 && r) { c = 1; for (i = 9; i >= 1 && c; i--) { d = substr(f, i, 1) + 1; if (d == 10) { f = substr(f, 1, i - 1) "0" substr(f, i + 1); c = 1 } else { f = substr(f, 1, i - 1) d substr(f, i + 1); c = 0 } } if (c) { t = length(s); while (t > 0 && c) { d = substr(s, t, 1) + 1; if (d == 10) { s = substr(s, 1, t - 1) "0" substr(s, t + 1); t-- } else { s = substr(s, 1, t - 1) d substr(s, t + 1); c = 0 } } if (c) s = "1" s } } o = s f; sub(/^0+/, "", o); if (o == "") o = "0"; printf "%s\n", o }' /proc/uptime 2>/dev/null)
		case "$value" in
		'' | *[!0-9]*) ;;
		*) printf '%s\n' "$value"; return 0 ;;
		esac
	fi
	# A wall clock is not a fallback for a measurement, it is a different
	# quantity: an NTP step inside a run makes the difference negative or an
	# hour long, and one-second resolution records a 17.7 s task as 17.0. So
	# rather than answer and let the number be recorded as if it were measured,
	# this refuses, and says which machines get here.
	printf 'bench/monotonic.sh: no monotonic clock: perl is not installed and /proc/uptime is unreadable, so no duration measured here can be trusted\n' >&2
	return 1
}

# Name the uptime fallback once, here, where the sourcing shell still runs:
# every caller reads `monotonic_ns` through a command substitution, whose
# fork cannot set a variable its parent shell reads, so a warning deferred
# to the first reading repeats on every reading. Sourcing decides which
# clock this run has -- perl absent and /proc/uptime readable -- and a
# perl that is present but failing is not named here: it refuses per
# reading, and naming it at source time would warn on a host whose perl
# answers perfectly well later. A caller that sources this file inside
# its own command substitution gets one warning for that substitution,
# which is the wording's own scope -- once per shell that sources it.
if [ -z "${MONOTONIC_WARNED:-}" ] && ! command -v perl >/dev/null 2>&1 && [ -r /proc/uptime ]; then
	MONOTONIC_WARNED=1
	printf '%s\n' 'bench/monotonic.sh: no perl clock here, so durations are read from /proc/uptime: they include time spent suspended and are not comparable with a CLOCK_MONOTONIC reading' >&2
fi
