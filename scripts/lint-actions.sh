#!/bin/sh
# Check actual workflow and composite-action references and the runner
# semantics the workflows depend on, using the same YAML parser as
# lint-ci-shell.sh so quoted refs and shell heredocs are unambiguous.
#
# Two passes over the same documents, both reporting against the file and line
# the reader can act on:
#
#   1. Every `uses:` outside this repository names a full 40-character commit
#      sha with the release it stands for in a trailing comment. A tag lets a
#      new upstream release decide what this repository executes, and the sha
#      is what stops it; the comment is what tells a reader which release the
#      sha is, so a bump is a diff rather than an opaque hash change.
#
#   2. The runner semantics lint-ci-shell.sh cannot see, because they are not
#      in a `run:` body. Each is one a runner enforces or defaults in a way
#      that turns a green run into the wrong work rather than into a red one,
#      so nothing here asks a step to be written a second way:
#
#      - a composite action's `run:` step must name a `shell:`. Actions runs
#        such a step with no default and fails the job with a message about
#        the missing key, so the cost is a failed run rather than a wrong
#        check; this is the one rule with no runner default at all.
#      - every job needs a `timeout-minutes`. Without one a job that hangs runs
#        until the workflow's six-hour ceiling and reports no failure: a stuck
#        install, a wedged test, a network call with no timeout.
#      - every workflow needs `permissions:`. The runner's default is the
#        repository setting, which for a repository created after this one is
#        read/write, so a job that never asks for `contents: read` silently
#        holds a token that can push to a branch. `write-all` and a bare
#        `permissions: write-all` are the same thing written out.
#      - every workflow needs `concurrency:`, because a commit that is pushed
#        and then superseded runs the whole gate again against a checkout that
#        is no longer the branch tip, and the two runs race to report. A group
#        with no `cancel-in-progress` still serializes them, which is the
#        property that matters; whether the older run is cancelled is a policy
#        decision the release workflow deliberately answers the other way,
#        because a cancelled publish leaves a half-written release.
#      - every `runs-on:` label must name a versioned image, never a floating
#        `-latest` alias. The alias resolves to whatever image GitHub currently
#        points it at, so the host tool versions and the runner's own
#        `uname -m` change without a diff in this tree; a versioned label
#        (`ubuntu-24.04`, `macos-15`) is the same image until a row here is
#        changed on purpose, checked on the spelling so a matrix alias cannot
#        hide it either.
#      - every `actions/checkout` step must set `persist-credentials: false`.
#        The default writes the job's token into `.git/config`, where a later
#        step that runs a build script, a test, or a fetched dependency has it
#        in its environment and in its git remote helpers. Asked of composite
#        actions too: a checkout there runs in the calling job with the same
#        token, and a rule that only read job steps never saw one.
#      - no `run:` body interpolates an attacker-writable context. Actions
#        substitutes `${{ }}` before the shell parses a word, so quoting the
#        expansion does not quote the value: a branch or issue title carrying
#        `$(...)` runs whatever it carries, in a job whose token the checkout
#        step above is at pains not to persist. The spellings that carry such
#        text are the event payload, the head/base/ref names, and a workflow
#        input; a value the workflow file itself declares (`matrix.*`,
#        `runner.*`, `steps.*` outputs) is not writable by anyone who can open
#        the pull request. The safe spelling is an `env:` block the script
#        reads quoted, which is the one release.yml already uses for its tag.
#
# The rules are asked of the workflows and composite actions alike, and a
# document with no `jobs:` (a Dependabot schedule, a composite action) is
# skipped rather than reported against: the checks that need a job list have
# nothing to say about one. A document matching none of those kinds -- no
# `jobs:`, no `runs.steps`, no `updates:` -- is refused rather than
# skipped: it names no runner work, so passing it reads in review as a
# checked workflow while gating nothing, the fewer-results-than-cases
# pass the empty and non-mapping refusals below already make.
set -eu
: "${1:?usage: lint-actions.sh <yaml> [yaml ...]}"
python3 - "$@" <<'PYTHON'
import re
import sys
from pathlib import Path

import yaml


def fields(node):
    return {key.value: value for key, value in node.value} if isinstance(node, yaml.MappingNode) else {}


def line_of(node):
    """The line a reader acts on: the start of a block scalar, the end of
    whatever the scalar is otherwise. Reported against a job's name, a `uses:`
    or a `permissions:`, so an error names the key rather than the first line
    of a long explanation comment above it."""
    if node is None:
        return 0
    if isinstance(node, yaml.ScalarNode):
        mark = node.start_mark if node.style in ("|", ">") else node.end_mark
        return mark.line + 1
    return node.start_mark.line + 1


def text_of(node):
    """The scalar's own text, or the empty string for a key with no value: a
    `permissions:` that is present but empty names every scope, so it reads
    as a grant rather than as an absence."""
    return node.value.strip() if isinstance(node, yaml.ScalarNode) else ""


# Compiled once, not per ref: a string pattern to re.fullmatch/re.search
# pays a compile-cache lookup on every call, and this runs per uses: ref.
SHA_PIN = re.compile(r"[0-9a-f]{40}")
VERSION_COMMENT = re.compile(r"#[ \t]*v[ \t]*$")
# The pattern is fixed for every file, so it is compiled with the other two
# rather than once per file before its step loop. Case-insensitive,
# because Actions context names are: `GitHub.Event.Issue.Title` resolves
# exactly as the lower-case spelling does, so a case-sensitive pattern
# read that injection as the safe `matrix.*`/`runner.*` spellings below
# and passed it. Whitespace is allowed around the dots for the same
# reason: `github . event . issue . title` is the same context.
UNTRUSTED = re.compile(
    r"\$\{\{[^}]*\b(?:github\s*(?:\.\s*|\[\s*['\"])(?:event\b|head_ref\b|base_ref\b|ref\b|ref_name\b)|inputs\s*(?:\.|\[\s*['\"]))",
    re.IGNORECASE,
)
# The two matrix-axis spellings a `runs-on:` expression can carry, compiled
# once for the same reason as the three above: they run per `runs-on:`
# text of every matrix job, and a string pattern pays the compile-cache
# lookup on every call.
MATRIX_AXIS_DOT = re.compile(r"matrix\s*\.\s*([A-Za-z0-9_-]+)", re.IGNORECASE)
MATRIX_AXIS_BRACKET = re.compile(r"matrix\s*\[\s*['\"]([A-Za-z0-9_-]+)['\"]\s*\]", re.IGNORECASE)


bad = False
for filename in sys.argv[1:]:
    try:
        text = Path(filename).read_text(encoding="utf-8")
        document = yaml.compose(text, Loader=yaml.BaseLoader)
    except (OSError, UnicodeError, yaml.YAMLError) as error:
        sys.exit(f"{filename}: {error}")
    if document is None:
        # An empty document composes to no node: it is neither a workflow
        # (no jobs to time out or permission) nor a composite action (no
        # runs to name a shell), and every rule below reads that absence
        # as "nothing to ask" and passes it. A workflow file emptied by a
        # bad edit or a truncated write then gates green over no checks
        # at all -- fewer results than cases, passed whole. It decides
        # nothing, so refuse it at the line a reader acts on.
        print(f"{filename}:1: the document is empty, so it is neither a workflow nor a composite action and no rule below has anything to check", file=sys.stderr)
        bad = True
        continue
    # Split once per file, not once per `uses:` ref: indexing a fresh
    # `splitlines()` list per ref re-splits the whole document per ref.
    lines = text.splitlines()
    if not isinstance(document, yaml.MappingNode):
        # A document that is a list or a bare scalar has no keys for any
        # rule below to read, so each pass found nothing and passed it --
        # the same zero-checks green as an empty document, spelled as
        # content. Neither a workflow, a composite action nor a Dependabot
        # schedule is a sequence or a scalar at the root, so refusing it
        # cannot refuse a document one of those kinds really takes.
        print(f"{filename}:{line_of(document)}: the document is not a mapping, so it is neither a workflow nor a composite action and no rule below has anything to check", file=sys.stderr)
        bad = True
        continue
    root = fields(document)
    owners = [*fields(root.get("jobs")).values(), root.get("runs")]
    # `fields(owner)` once per owner, not once per pass below: the refs loop,
    # the `run:` interpolation loop and `steps_of` each rebuilt the same
    # mapping for the same owner on every file. The dicts are the same
    # objects the passes already read, so the output is unchanged.
    owner_fields = [fields(owner) for owner in owners]
    # Steps and their field dicts once per owner, not rebuilt by steps_of and
    # fields(step) in each of the three passes below: same nodes, same dicts,
    # so every diagnostic keeps its bytes.
    owner_steps = []
    for f in owner_fields:
        steps = f.get("steps")
        owner_steps.append([fields(step) for step in steps.value] if isinstance(steps, yaml.SequenceNode) else [])

    refs = [f.get("uses") for f in owner_fields]
    for step_fields_list in owner_steps:
        refs.extend(step_fields.get("uses") for step_fields in step_fields_list)
    for node in refs:
        if node is None:
            continue
        ref = node.value if isinstance(node, yaml.ScalarNode) else ""
        if ref.startswith("./"):
            continue
        name, separator, pin = ref.rpartition("@")
        message = ""
        if not name or not separator or not SHA_PIN.fullmatch(pin):
            message = f"uses: must pin an external action or workflow to a full commit SHA: {ref}"
        else:
            mark = node.start_mark if node.style in ("|", ">") else node.end_mark
            comment = lines[mark.line][mark.column:]
            if VERSION_COMMENT.search(comment):
                message = "uses: version comment names no release"
        if message:
            print(f"{filename}:{node.start_mark.line + 1}: {message}", file=sys.stderr)
            bad = True

    # Steps shared by the rules below: a job's steps and a composite action's.
    # Both run in the calling job with its token, so a checkout or an
    # interpolation in either reaches the same `.git/config` and the same
    # shell. The `shell:` rule is composite-only, because a job step has the
    # runner's bash default and a composite step has none. `owner_steps`
    # above is that shared list of field dicts; the composite passes
    # below read the runs owner's entry (`owner_steps[-1]`) directly.

    def refuse(message):
        global bad
        print(f"{filename}:{message}", file=sys.stderr)
        bad = True

    # An attacker-writable `${{ }}` inside a `run:` body, in a job or a
    # composite action alike. Substitution happens before the shell parses,
    # so the quoting around the expression is not a defence the checker can
    # credit; the defence is the `env:` block, read quoted by the script.
    for step_fields_list in owner_steps:
        for step_fields in step_fields_list:
            body = step_fields.get("run")
            if isinstance(body, yaml.ScalarNode) and UNTRUSTED.search(body.value):
                refuse(
                    f"{body.start_mark.line + 1}: a run: body interpolates an attacker-writable context, "
                    "and Actions substitutes before the shell parses, so quoting it does not quote the value; "
                    "put it in an env: block and read it quoted there"
                )

    # The runner semantics below: workflow documents only. A composite action
    # has no jobs to time out and no permissions of its own; a Dependabot
    # schedule runs nothing. Both carry `jobs:` absent and are skipped for the
    # workflow rules, while the composite `shell:` rule and the two step rules
    # above are asked of them alone.
    composite_runs = root.get("runs")
    if isinstance(composite_runs, yaml.MappingNode):
        # The runs owner's steps are the last of `owner_steps`, already
        # fielded once above; reading them there keeps every diagnostic
        # byte-identical without rebuilding the same mapping twice more.
        for step_fields in owner_steps[-1]:
            if "run" in step_fields and "shell" not in step_fields:
                print(
                    f"{filename}:{line_of(step_fields['run'])}: "
                    "a composite action's run: step names no shell:, and Actions runs no default "
                    "for one: the job fails with a message about the missing key",
                    file=sys.stderr,
                )
                bad = True

    jobs_node = root.get("jobs")
    if jobs_node is not None and not isinstance(jobs_node, yaml.MappingNode):
        # A `jobs:` that is present but not a mapping -- a scalar, a list, a
        # valueless key -- has no jobs to ask the rules below of, and the
        # composite branch this used to fall into read that absence as
        # "nothing to ask" and passed it: a workflow whose job list was
        # replaced by one wrong line gated green over zero jobs, the same
        # fewer-results-than-cases pass the empty document above refuses.
        # A composite action carries no `jobs:` key at all, so presence
        # with the wrong shape is never one.
        print(
            f"{filename}:{line_of(jobs_node)}: jobs: is not a mapping of job definitions, so no job in this workflow can be checked for a timeout, permissions or a checkout",
            file=sys.stderr,
        )
        bad = True
        continue
    if isinstance(jobs_node, yaml.MappingNode) and not jobs_node.value:
        # `jobs: {}` names zero jobs: the rules below iterate an empty
        # mapping, find nothing to refuse, and pass a workflow that runs
        # no jobs at all -- with its concurrency and permissions present,
        # the file reads in review as a gated workflow while gating
        # nothing. A workflow the runner accepts has at least one job.
        print(
            f"{filename}:{line_of(jobs_node)}: jobs: names no jobs, so every workflow rule below has nothing to check and the file gates nothing",
            file=sys.stderr,
        )
        bad = True
        continue
    if not isinstance(jobs_node, yaml.MappingNode):
        # A document that is neither a workflow, a composite action nor a
        # Dependabot schedule names no runner work at all: no `jobs:`, no
        # composite `runs.steps`, no `updates:`. Skipping it passed a bare
        # `name: ci` (and an emptied workflow's remains) green as a checked
        # document while every rule below had nothing to ask -- fewer
        # results than cases. Refused at its first key, as an empty
        # document is refused at line 1. The kinds that do name work fall
        # through: a Dependabot schedule carries `updates:`, a composite
        # action carries `runs.steps`.
        runs_steps = fields(root.get("runs")).get("steps")
        if "updates" not in root and not (isinstance(runs_steps, yaml.SequenceNode) and runs_steps.value):
            print(
                f"{filename}:{line_of(document)}: the document is neither a workflow, a composite action nor a Dependabot schedule, so no rule here has anything to check and it gates nothing",
                file=sys.stderr,
            )
            bad = True
            continue
        # A composite action's steps run in the calling job, so its checkout
        # is asked the persist-credentials question here rather than skipped
        # with the workflow rules it has no jobs for.
        for step_fields in owner_steps[-1]:
            uses = step_fields.get("uses")
            if not isinstance(uses, yaml.ScalarNode) or not (uses.value.startswith("actions/checkout@") or uses.value.startswith("actions/checkout/")):
                continue
            options = step_fields.get("with")
            option_fields = fields(options) if isinstance(options, yaml.MappingNode) else {}
            if text_of(option_fields.get("persist-credentials")).lower() not in ("false", "no", "off"):
                refuse(
                    f"{line_of(uses)}: a composite action checks out without persist-credentials: false, "
                    "so the calling job's token is left in .git/config where a later build or test step can use it"
                )
        continue

    def workflow_message(node, message):
        global bad
        print(f"{filename}:{line_of(node)}: {message}", file=sys.stderr)
        bad = True

    if "concurrency" not in root:
        workflow_message(jobs_node, "the workflow declares no concurrency:, so a superseded push runs this gate again against a checkout that is no longer the branch tip")
    elif isinstance(root.get("concurrency"), yaml.ScalarNode) and text_of(root.get("concurrency")) == "":
        # Presence alone is not a group: `concurrency: ""` and a valueless
        # `concurrency:` name no group at all, so the push-superseding
        # protection above does not exist while the key reads in review
        # as declaring one -- the same spelling-over-presence reading the
        # timeout check below already makes for `timeout-minutes:`.
        workflow_message(root.get("concurrency"), "concurrency: names no group: an empty value holds no concurrency group, so a superseded push still runs this gate beside the run that replaced it")
    workflow_permissions = root.get("permissions")
    if workflow_permissions is None:
        workflow_message(jobs_node, "the workflow declares no permissions:, so every job holds the repository's default token scope rather than contents: read")
    elif isinstance(workflow_permissions, yaml.ScalarNode) and text_of(workflow_permissions).lower() in ("write-all", "", "null", "~"):
        workflow_message(workflow_permissions, "permissions: write-all grants every scope; name the ones the workflow needs")

    for job_index, (job_key, job_node) in enumerate(jobs_node.value):
        job = fields(job_node)
        label = text_of(job_key)
        if "timeout-minutes" not in job:
            workflow_message(job_key, f"job {label} declares no timeout-minutes:, so a step that hangs runs until the workflow's ceiling and reports no failure")
        else:
            # Presence alone is not a ceiling: `0` times a job out at once,
            # a negative or fractional spelling names no whole minutes the
            # runner can enforce, and `abc` names none at all -- each reads
            # in review as the hang protection above while enforcing
            # nothing (or failing the job for the wrong reason). Checked on
            # the spelling, ASCII digits with a non-zero value, so no
            # float or sign ever reaches the comparison.
            timeout_node = job["timeout-minutes"]
            timeout_text = text_of(timeout_node)
            # An expression's value is the runner's to judge at run time; a
            # literal spelling is judged here. The runner enforces a job
            # timeout of at most 360 minutes (its six-hour ceiling): a
            # spelling past that -- `99999999999999999999999999` reads in
            # review as a hang protection while the runner rejects it or
            # overflows it into no ceiling -- is refused on its digits,
            # stripped of leading zeros and length-checked before any
            # int() conversion, so a 5000-digit spelling is judged by
            # length rather than by a conversion Python itself refuses.
            stripped_timeout = timeout_text.lstrip("0") if timeout_text.isascii() and timeout_text.isdigit() else ""
            timeout_ok = bool(stripped_timeout) and len(stripped_timeout) <= 3 and int(stripped_timeout) <= 360
            if not timeout_text.startswith("${{") and not timeout_ok:
                workflow_message(timeout_node, f"job {label} declares timeout-minutes: {timeout_text!r}, which is not a positive whole number of minutes, so it enforces no ceiling a hanging step cannot pass")
        job_permissions = job.get("permissions")
        if isinstance(job_permissions, yaml.ScalarNode) and text_of(job_permissions).lower() in ("write-all", "", "null", "~"):
            workflow_message(job_permissions, f"job {label} requests permissions: write-all; name the scopes it needs")
        # A job that calls a reusable workflow runs that workflow, not its
        # own steps: Actions has no steps of its own to run on a caller, so
        # a `steps:` beside a job-level `uses:` is never executed. It reads
        # in review as the check that ran while the caller shipped nothing,
        # the same silent pass as a dropped scenario, rather than an error
        # the runner reports. Refuse the combination here.
        if "uses" in job and "steps" in job:
            workflow_message(job_key, f"job {label} declares both uses: and steps:, so its steps never run: a reusable-workflow caller has no steps of its own")
        # A floating runner label (`ubuntu-latest`) names no image this tree
        # chose: GitHub retargets it without a diff here, moving the host's
        # preinstalled tools and `uname` answers under the build. A versioned
        # label is checked on its spelling here rather than trusted, and the
        # matrix rows of a `runs-on: ${{ matrix.os }}` are checked member by
        # member, so a floating alias cannot hide behind the expression. An
        # expression no matrix in this job owns is the runner's to judge.
        #
        # The matrix side is read by the axis the expression names, never by
        # sweeping every value: `${{ matrix.os }}` draws on the `os` axis
        # (`matrix.os: [ubuntu-latest]`) and on the `os` key of each
        # `include:` row, so those two spellings are the labels. Sweeping
        # every include value also judged non-os keys (`release_target:
        # x86_64-latest` refused as a runner) and missed the axis form
        # entirely (passed green over `ubuntu-latest`): a gate that both
        # passes a floating label and refuses a versioned job decides
        # nothing about the host. An expression naming no axis of this
        # matrix, or a literal `runs-on:`, keeps the old reading: a scalar
        # label and a sequence of labels are judged as written, and a
        # matrix `os` axis is judged only when the step actually draws on
        # it, so an unused axis cannot refuse a job that never runs on it.
        runs_on = job.get("runs-on")
        if runs_on is not None:
            labels = []
            runs_on_script = text_of(runs_on) if isinstance(runs_on, yaml.ScalarNode) else ""
            if isinstance(runs_on, yaml.ScalarNode) and not runs_on_script.startswith("${{"):
                labels.append(runs_on_script)
            if isinstance(runs_on, yaml.SequenceNode):
                labels.extend(text_of(item) for item in runs_on.value)
            strategy = job.get("strategy")
            if isinstance(strategy, yaml.MappingNode):
                strategy_fields = fields(strategy)
                matrix_node = strategy_fields.get("matrix")
                if isinstance(matrix_node, yaml.MappingNode):
                    matrix_fields = fields(matrix_node)
                    # The axis an expression draws on, from every spelling
                    # that can name it: a scalar `runs-on:` and each element
                    # of a sequence `runs-on:` alike, plus a dimension
                    # written as a bare scalar (`os: ubuntu-latest`) beside
                    # the list dimension (`os: [ubuntu-latest]`). Only that
                    # axis is read, for the reason above: sweeping every
                    # dimension or include value judged labels the job
                    # never runs on and non-runner keys such as
                    # `release_target`.
                    if isinstance(runs_on, yaml.ScalarNode):
                        runs_on_texts = [runs_on_script]
                    elif isinstance(runs_on, yaml.SequenceNode):
                        runs_on_texts = [text_of(item) for item in runs_on.value]
                    else:
                        runs_on_texts = []
                    axes = []
                    axes_lower = set()
                    for runs_on_text in runs_on_texts:
                        if not runs_on_text.startswith("${{"):
                            continue
                        axis_match = MATRIX_AXIS_DOT.search(runs_on_text)
                        bracket_match = None if axis_match else MATRIX_AXIS_BRACKET.search(runs_on_text)
                        axis = (axis_match or bracket_match).group(1) if (axis_match or bracket_match) else None
                        if axis is not None:
                            axis_lower = axis.lower()
                            if axis_lower not in axes_lower:
                                axes_lower.add(axis_lower)
                                axes.append(axis)
                    matrix_by_lower = {name.lower(): node for name, node in matrix_fields.items()}
                    include_node = matrix_by_lower.get("include")
                    # Each include row's fields are read once per axis below,
                    # so field them once here rather than rebuilding the same
                    # dict for every axis a row is tested against.
                    include_rows = (
                        [fields(row) for row in include_node.value] if isinstance(include_node, yaml.SequenceNode) else []
                    )
                    for axis in axes:
                        axis_lower = axis.lower()
                        axis_node = matrix_by_lower.get(axis_lower)
                        if isinstance(axis_node, yaml.SequenceNode):
                            labels.extend(text_of(item) for item in axis_node.value)
                        elif isinstance(axis_node, yaml.ScalarNode):
                            labels.append(axis_node.value)
                        for row_fields in include_rows:
                            row_value = row_fields.get(axis)
                            if row_value is None:
                                row_value = next((value for key, value in row_fields.items() if key.lower() == axis_lower), None)
                            if isinstance(row_value, yaml.ScalarNode):
                                labels.append(row_value.value)
                            elif isinstance(row_value, yaml.SequenceNode):
                                labels.extend(text_of(item) for item in row_value.value)
            for label_text in labels:
                lowered = label_text.lower()
                if lowered.endswith("-latest") or lowered == "latest":
                    workflow_message(runs_on, f"job {label} may run on the floating label {label_text!r}, which GitHub retargets to a new image without a diff here: name a versioned runner (for example ubuntu-24.04 or macos-15) so the build host is a choice in this tree")
        # A job with neither `steps:` nor a job-level `uses:` runs nothing:
        # the steps pass below skips it as a reusable-workflow caller, but
        # it calls nothing either, so a job whose steps were deleted in an
        # edit gates green over zero steps -- the dropped-scenario pass
        # again, one level down. A `steps:` that is present but holds no
        # steps (a scalar, an empty list) is the same empty job spelled
        # with the key kept. A reusable-workflow caller's `uses:` is the
        # work, so it is exempt.
        if "uses" not in job and "steps" not in job:
            workflow_message(job_key, f"job {label} declares neither steps: nor a reusable-workflow uses:, so it runs no steps and this file gates a job that does nothing")
        elif "uses" not in job and not (isinstance(job.get("steps"), yaml.SequenceNode) and job["steps"].value):
            workflow_message(job_key, f"job {label} declares steps: with no steps in it, so it runs nothing and this file gates a job that does nothing")
        steps = job.get("steps")
        if not isinstance(steps, yaml.SequenceNode):
            continue
        # The step dicts `owner_steps` already fielded for this job, in the
        # same order `jobs_node.value` lists them: re-fielding each step
        # here rebuilt the same mapping a second time per step.
        for step_fields in owner_steps[job_index]:
            uses = step_fields.get("uses")
            if not isinstance(uses, yaml.ScalarNode) or not (uses.value.startswith("actions/checkout@") or uses.value.startswith("actions/checkout/")):
                continue
            options = step_fields.get("with")
            option_fields = fields(options) if isinstance(options, yaml.MappingNode) else {}
            persisted = option_fields.get("persist-credentials")
            if text_of(persisted).lower() not in ("false", "no", "off"):
                workflow_message(uses, f"job {label} checks out without persist-credentials: false, so the job's token is left in .git/config where a later build or test step can use it")

sys.exit(int(bad))
PYTHON
