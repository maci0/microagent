#!/bin/sh
# The shell in a GitHub Actions workflow is the one place a defect is published
# rather than reported: a step that does what it means is what gates a release
# and what writes its assets, and a typo in one is a red or a green run nobody
# reads. None of it is a tracked .sh file, so `make lint-shell` never sees it.
#
# This parses the `run:` bodies out of the workflows and the composite actions
# and runs shellcheck over them with the same options `make lint-shell` runs
# over the scripts, so the two gates cannot drift into checking different
# things. Both body forms are covered, because both are shell: the block
# scalars in the release and setup steps, and the one-line `run: make ...`
# steps, which is where a `${{ ... }}` expression or an unbalanced quote is
# easiest to leave behind.
#
# A body is written to a temporary file so the checker can be given a path at
# all, and a manifest records where each of those files came from, because the
# report names a temporary path and a temporary line and neither is something
# an author can act on. It is rewritten back to the workflow and the line the
# line is on before it is printed.
#
# Every disable in a body has to be preceded by a `# because:` line saying what
# it silences, the same rule `make lint-shell` enforces in the scripts: a
# reason written beside the scripts does not travel with a step copied out of
# them. A reason is spent by the disable it precedes, so two disables in a row
# need two of them. Without that, the second silenced itself in silence and the
# gate reported a body with an unreasoned suppression as a clean one.
#
# A body also has to name the checks it silences, for the reason the same rule
# is enforced in the scripts: `disable=` and `disable=all` both parse, so
# without it a step could have arrived silencing every check with its reason
# written out, and the reason would be the only thing standing between a
# blanket suppression and a body nothing checks.
#
# Usage: lint-ci-shell.sh <workflow.yaml> [workflow.yaml ...]
set -eu

# The options are read from the environment rather than from the argument list
# so the Makefile's SHELLCHECK_OPTS reaches them whole, and the file list stays
# a plain list of paths.
: "${SHELLCHECK_OPTS:=-x}"
: "${1:?usage: lint-ci-shell.sh <yaml> [yaml ...]}"

# The variables the Actions runner exports into every step. A `run:` body has
# no assignment for any of them for a checker to find, so SC2154 reads each as
# a typo of a variable the step never meant. They are declared, one no-op
# default per name, at the top of every extracted body: a name outside this
# list is still reported, which is the half of the rule that catches a typo.
# `github_expr` is declared with them: it is the extractor's stand-in for a
# `${{ ... }}` expression, and a quoted expansion of a declared variable is
# what keeps such a subject from reading as a constant (SC2194) while a bare
# word beside it would be an unquoted expansion (SC2086). It is this
# checker's own name, not one the runner exports, so it is kept apart from
# the list below rather than written among them as if it were.
RUNNER_VARS="github_expr CI GITHUB_ACTION GITHUB_ACTION_PATH GITHUB_ACTION_REPOSITORY
GITHUB_ACTIONS GITHUB_ACTOR GITHUB_ACTOR_ID GITHUB_API_URL GITHUB_BASE_REF
GITHUB_ENV GITHUB_EVENT_NAME GITHUB_EVENT_PATH GITHUB_GRAPHQL_URL
GITHUB_HEAD_REF GITHUB_JOB GITHUB_OUTPUT GITHUB_PATH GITHUB_REF
GITHUB_REF_NAME GITHUB_REF_PROTECTED GITHUB_REF_TYPE GITHUB_REPOSITORY
GITHUB_REPOSITORY_ID GITHUB_REPOSITORY_OWNER GITHUB_REPOSITORY_OWNER_ID
GITHUB_RETENTION_DAYS GITHUB_RUN_ATTEMPT GITHUB_RUN_ID GITHUB_RUN_NUMBER
GITHUB_SERVER_URL GITHUB_SHA GITHUB_STEP_SUMMARY GITHUB_TRIGGERING_ACTOR
GITHUB_WORKFLOW GITHUB_WORKFLOW_REF GITHUB_WORKFLOW_SHA GITHUB_WORKSPACE
RUNNER_ARCH RUNNER_DEBUG RUNNER_NAME RUNNER_OS RUNNER_TEMP RUNNER_TOOL_CACHE"
# because: the single quotes are the point, the prelude is the literal text a
# checked body starts with, and the split is the point, one word per name
# shellcheck disable=SC2016,SC2086
prelude="$(printf ': "${%s:=}"\n' $RUNNER_VARS)"
# The lines every extracted file spends before its first line of body: the
# shell declaration and the prelude. The report is translated back to the
# workflow by adding this to the number shellcheck prints, so it has to be the
# same number the extractor wrote. The prelude holds one line per name in
# RUNNER_VARS, so its line count is that word count, counted here rather than
# by spawning a printf and an awk over the text just built. The count must
# stay this loop, not `set -- $RUNNER_VARS`: `$@` is the workflow list the
# extractor below is handed.
prelude_lines=0
# because: the runner names arrive as one space-separated list and the count is its word count, so the split is the point
# shellcheck disable=SC2086
for _ in $RUNNER_VARS; do prelude_lines=$((prelude_lines + 1)); done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A body is named for the file it came from and its position in that file, so
# two workflows cannot overwrite each other's bodies and a manifest row is keyed
# by something that cannot collide or be misparsed. The extraction is a tracked
# Python file rather than a heredoc, so ruff reads it and an editor does too;
# PyYAML is already in the hashed linter install it imports. Parsing the scalar
# gives the checker exactly what Actions runs, including YAML quotes, folded
# lines, chomping indicators, aliases and text resembling keys inside a heredoc.
python3 "$(dirname "$0")/lint-ci-shell-extract.py" "$tmp" "$prelude" "$((prelude_lines + 2))" "$@"

# A workflow with no `run:` step is not an error: dependabot.yml is a schedule.
# A tree with no shell at all is, because then the extraction is broken and the
# gate would pass on having checked nothing.
test -s "$tmp/manifest" || { echo "no run: body was extracted, so the workflows carry no shell to check" >&2; exit 1; }

# An extracted body holding only the prelude checked nothing either: an
# empty `run:` still produced a manifest row and a file shellcheck read as
# clean over the checker's own declarations. Refuse it by name, as a body
# that never reached the work.
for body_file in "$tmp"/*.sh; do
  if ! awk -v skip="$((prelude_lines + 1))" 'NR > skip && NF { found = 1 } END { exit(found ? 0 : 1) }' "$body_file"; then
    echo "$body_file: no run: body was extracted, so there is no shell to check" >&2
    exit 1
  fi
done

# The reason rule, over the extracted bodies rather than the scripts.
awk -F'\t' '
  FNR == NR { where[$1] = $2; shift_of[$1] = $3; next }
  function why(line,   words) { sub(/^[[:space:]]+/, "", line); return split(line, words, /[[:space:]]+/) >= 3 && words[1] == "#" && words[2] == "because:" && length(words[3]) > 0 }
  function unscoped(line,   words, n, i) {
    sub(/^[[:space:]]*#[[:space:]]*shellcheck[= ]disable=/, "", line); gsub(/[[:space:]]/, "", line);
    if (line == "") return 1;
    n = split(line, words, ",");
    for (i = 1; i <= n; i++) if (words[i] == "" || words[i] == "all") return 1;
    return 0;
  }
  function origin(   name) {
    name = FILENAME;
    sub("^.*/", "", name);
    sub("[.]sh$", "", name);
    return where[name];
  }
  /^[[:space:]]*#[[:space:]]*shellcheck[= ]disable=/ { if (!marked) print origin() ": " $0; if (unscoped($0)) print origin() ": " $0 " names no check of its own, and a reason does not make a blanket one narrow"; marked = 0; next }
  /shellcheck[= ]disable=/ { print origin() ": " $0 " disables a check outside the own-line, because-marked form this gate reads; the silent form decides nothing"; marked = 0; next }
  /^[[:space:]]*#/ { if (why($0)) marked = 1; else marked = 0; next }
  { marked = 0 }
' "$tmp/manifest" "$tmp"/*.sh > "$tmp/reasons"
if [ -s "$tmp/reasons" ]; then
  cat "$tmp/reasons" >&2
  echo "every shellcheck disable in a workflow run: body is preceded by a '# because:' line saying what it silences, and names the checks it silences:" >&2
  echo "'disable=' and 'disable=all' are refused: the first silences nothing and the second silences every check the gate enables" >&2
  exit 1
fi

# The whole set goes in one invocation so one report covers every body, and
# `-s bash` because a `run:` body carries no shebang of its own: the step's
# `shell:` key, or its bash default, is what the runner hands to /bin/bash.
# The status is held because the report still has to be translated and printed
# when there are findings, and a script that stopped at the checker would show
# a temp path and no line an author can act on.
status=0
# because: the options arrive as one Makefile variable and shellcheck takes
# them as separate words, so the split is the point
# shellcheck disable=SC2086
shellcheck $SHELLCHECK_OPTS -s bash "$tmp"/*.sh > "$tmp/report" || status=$?

# The same bodies are asked the question the scripts are asked above: a
# directive naming a check nothing raises is silencing nothing. Two were
# carrying that here, both `SC2312` in a step running `set -o pipefail`, which
# the checker reads itself and so never raised it; they are gone. The check runs
# over the extracted bodies rather than the documents because the bodies are
# what the checker reads, so the answer is about the same text the report above
# is about, and `-s bash` is passed on for the reason the invocation above
# passes it: a body carries no shebang. The bodies are the glob the checker
# above reads, so the question is asked of exactly the files its report is
# about.
status_stale=0
# because: the options arrive as one Makefile variable and shellcheck takes
# them as separate words, so the split is the point
# shellcheck disable=SC2086
SHELLCHECK_OPTS="$SHELLCHECK_OPTS" sh "$(dirname "$0")/lint-shell-stale.sh" \
  -s bash "$tmp"/*.sh > "$tmp/stale" 2>&1 || status_stale=$?

# The report, named back to the workflow it came from: shellcheck opens each
# finding with `In <file> line <n>:`, and both halves are a temporary path and
# a line counted from a header this script wrote. Literal blocks map line by
# line; quoted and folded scalars name the beginning of the scalar.
awk -v base="$tmp/" '
  FNR == NR { shift_of[$1] = $3; where[$1] = $2; anchor[$1] = $4; next }
  /^In / {
    name = $0;
    sub("^In " base, "", name);
    sub(" line [0-9]+:$", "", name);
    sub("[.]sh$", "", name);
    line = $0;
    sub("^.* line ", "", line);
    sub(":$", "", line);
    if (name in shift_of) {
      printf "In %s line %d:\n", where[name], anchor[name] ? anchor[name] : line + shift_of[name];
      next;
    }
    print $0;
    next;
  }
  { print }
' "$tmp/manifest" "$tmp/report"

# The stale report is named back the same way, and it is what the gate fails on
# when it names anything. The line is the directive's own in the body, so the
# same header shift the report above applies applies here too.
if [ "$status_stale" -ne 0 ] && [ -s "$tmp/stale" ]; then
  awk -F: -v base="$tmp/" '
    FNR == NR { split($0, f, "\t"); shift_of[f[1]] = f[3]; where[f[1]] = f[2]; next }
    {
      path = $1
      sub("^" base, "", path)
      sub("[.]sh$", "", path)
      # The rest of the line carries the temporary path the body was extracted
      # to, which is the half of the report an author cannot act on, so it is
      # dropped: the line in front is the workflow and the line in it.
      msg = $0
      sub("^" $1 ":" $2 ":", "", msg)
      if (path in where) printf "%s:%d: %s\n", where[path], $2 + shift_of[path], msg
      else print $0
    }
  ' "$tmp/manifest" "$tmp/stale" >&2
  echo "every shellcheck disable in a workflow run: body names a check the tree never raises, so it silences nothing" >&2
fi

rm -rf "$tmp"
trap - EXIT
# The checker's own status is what the gate exits on, and the stale check only
# ever turns a pass into a failure, so a report that named nothing leaves it
# exactly as it was rather than resetting it to zero.
if [ "$status_stale" -ne 0 ]; then
  status="$status_stale"
fi
exit "$status"
