#!/usr/bin/env python3
"""Numeric-edge checks for summarize.py, runnable on its own.

    python3 integrations/harbor/test_summarize.py

Pins the wall-time rounding (exact microseconds, half-up, never binary
float), the count readings (a bool/float/negative/missing token count is no
count), and the task-name refusal (a trial naming no task is refused rather
than read off its directory, which would pass it as a distinct task).
"""

import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("summarize", HERE / "summarize.py")
summarize = importlib.util.module_from_spec(spec)
spec.loader.exec_module(summarize)


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


class Completed:
    """The slice of `subprocess.CompletedProcess` these tests read.

    `summarize.main()` returns the exit code the script raises as
    `SystemExit(main())`, and its `print`s resolve `sys.stdout`/`sys.stderr`
    at call time, so capturing those streams around an in-process call reads
    the same text and code the subprocess produced -- without a fresh
    interpreter per case (~26 ms each, most of this suite's wall time).
    One subprocess smoke test below still pins the script-as-program wiring.
    """

    def __init__(self, returncode: int, stdout: str, stderr: str) -> None:
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


# `sys.argv` and `sys.stdout`/`sys.stderr` are process-global, so two
# concurrent in-process calls would swap each other's argv and streams
# mid-call and read a result under the wrong arguments. Serializing the
# swap+call+restore makes the helper safe if a future parallel runner
# drives cases in threads; the unittest path stays sequential either way.
_run_lock = threading.Lock()


def run_summarize(*args: str) -> Completed:
    with _run_lock:
        argv = sys.argv
        sys.argv = ["summarize.py", *args]
        stdout, stderr = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                returncode = summarize.main()
        finally:
            sys.argv = argv
        return Completed(returncode, stdout.getvalue(), stderr.getvalue())


def summarize_job(stats: object, rows: list[str]) -> Completed:
    with tempfile.TemporaryDirectory() as tmp:
        job = Path(tmp) / "job"
        job.mkdir()
        (job / "result.json").write_text(json.dumps({"stats": stats}), encoding="utf-8")
        for index, row in enumerate(rows):
            trial = job / f"trial{index}"
            trial.mkdir()
            (trial / "result.json").write_text(row, encoding="utf-8")
        return run_summarize(str(job))


class WallTime(unittest.TestCase):
    def test_half_seconds_round_up_not_to_even(self) -> None:
        # Binary-float formatting read 0.5s as 0s and 2.5s as 2s (half-even).
        expect(
            summarize.seconds_between("2026-01-01T00:00:00Z", "2026-01-01T00:00:00.5Z") == "1s", "0.5s rounds up to 1s"
        )
        expect(
            summarize.seconds_between("2026-01-01T00:00:00Z", "2026-01-01T00:00:02.5Z") == "3s", "2.5s rounds up to 3s"
        )
        expect(summarize.seconds_between("2026-01-01T00:00:00Z", "2026-01-01T00:00:01.4Z") == "1s", "1.4s rounds to 1s")

    def test_far_apart_stamps_keep_their_fraction(self) -> None:
        # Past 2**53 microseconds a float delta drops the half second.
        expect(
            summarize.seconds_between("0001-01-01T00:00:00Z", "9999-12-31T23:59:59.5Z") == "315537897600s",
            "far-apart stamps keep their fraction",
        )

    def test_out_of_range_stamp_is_no_time_not_a_traceback(self) -> None:
        # `astimezone` past the datetime ceiling raises OverflowError.
        expect(
            summarize.seconds_between("9999-12-31T23:59:59+00:00", "9999-12-31T23:59:59-14:00") == "-",
            "out-of-range stamp is no time",
        )

    def test_naive_stamp_reads_as_utc_not_local(self) -> None:
        # A stamp with no offset is harbor's UTC spelling: read as local time
        # it would shift by the summarizer host's zone, so the same file
        # summarizes to a different wall time on a non-UTC host and two
        # builds are compared on durations neither machine measured.
        expect(
            summarize.seconds_between("2026-01-01T00:00:00", "2026-01-01T00:00:10") == "10s",
            "naive stamps subtract as UTC against offset stamps",
        )
        expect(
            summarize.seconds_between("2026-01-01T00:00:00", "2026-01-01T01:00:00+01:00") == "0s",
            "naive start is the same instant as +00:00",
        )

    def test_finish_before_start_is_no_time(self) -> None:
        expect(
            summarize.seconds_between("2026-01-01T00:00:01Z", "2026-01-01T00:00:00.5Z") == "-",
            "finish before start is no time",
        )

    def test_a_fractional_second_near_the_half_is_no_time_not_zero(self) -> None:
        # 0.4s of wall time still happened: half-up rounds it to "0s" only
        # after the negative check, so a sub-second-short negative delta
        # must not read as a measured zero beside genuine 0s rows.
        expect(
            summarize.seconds_between("2026-01-01T00:00:00.5Z", "2026-01-01T00:00:00.1Z") == "-",
            "finish 0.4s before start is no time",
        )
        expect(
            summarize.seconds_between("2026-01-01T00:00:00Z", "2026-01-01T00:00:00.4Z") == "0s",
            "0.4s rounds down to 0s",
        )


class Counts(unittest.TestCase):
    def test_only_a_non_negative_int_is_a_count(self) -> None:
        expect(summarize.count_of(7) == 7, "7 is a count")
        for not_a_count in (True, 1.5, -5, None, "7"):
            expect(summarize.count_of(not_a_count) == 0, not_a_count)

    def test_header_and_rows_print_counts_not_raw_values(self) -> None:
        result = summarize_job(
            {"n_completed_trials": 1.5, "n_errored_trials": True, "n_input_tokens": 1e20, "n_output_tokens": -3},
            [
                (
                    '{"task_name":"a","agent_result":{"n_input_tokens":1.5,'
                    '"n_output_tokens":true},"verifier_result":{"rewards":{"reward":1}}}'
                )
            ],
        )
        expect(result.stderr == "", result.stderr)
        expect(result.returncode == 0, result.stdout)
        expect("job: 0 trials, 0 errored" in result.stdout, result.stdout)
        expect("in=0 out=0 tokens" in result.stdout, result.stdout)
        expect("0/0" in result.stdout, result.stdout)


class TaskNames(unittest.TestCase):
    def test_unnameable_task_name_is_refused_not_read_off_the_directory(self) -> None:
        # A nameless trial read off its directory name passes as a distinct
        # task from every other trial, so a duplicate merged into the job
        # would be scored as a sample of two. Refused instead.
        result = summarize_job(
            {},
            [
                '{"task_name":["x"],"verifier_result":{"rewards":{"reward":1}}}',
                '{"task_name":{"x":1},"verifier_result":{"rewards":{"reward":0}}}',
            ],
        )
        expect(result.returncode == 1, result.stderr)
        expect("names no task" in result.stderr, result.stderr)
        expect(result.stdout == "", result.stdout)

    def test_stats_count_must_describe_the_trials_present(self) -> None:
        result = summarize_job(
            {"n_completed_trials": 99, "n_errored_trials": 0},
            [
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}',
                '{"task_name":"b","verifier_result":{"rewards":{"reward":0}}}',
            ],
        )
        expect(result.returncode == 1, result.stderr)
        expect("harbor recorded 99 completed trials" in result.stderr, result.stderr)
        expect(result.stdout == "", result.stdout)
        # Harbor counts errored trials inside completed, so a job whose
        # completed count equals the trials on disk passes even with errors
        # among them; summing the two refused every such job.
        ok = summarize_job(
            {"n_completed_trials": 2, "n_errored_trials": 1},
            [
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}',
                '{"task_name":"b","verifier_result":{"rewards":{"reward":0}}}',
            ],
        )
        expect(ok.returncode == 0, ok.stderr)
        expect("mean reward over 2 scored" in ok.stdout, ok.stdout)

    def test_non_object_stats_block_is_refused(self) -> None:
        result = summarize_job(
            [1, 2],
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}'],
        )
        expect(result.returncode == 1, result.stderr)
        expect("stats block that is not an object" in result.stderr, result.stderr)


class Mean(unittest.TestCase):
    def test_tie_rounds_up_not_to_even(self) -> None:
        # `format(Fraction(1, 16), ".3f")` is `0.062`: half to even on an
        # exact tie, where the wall-time line above takes half up.
        result = summarize_job(
            {},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":0.0625}}}'],
        )
        expect(result.returncode == 0, result.stderr)
        expect("mean reward over 1 scored: 0.063" in result.stdout, result.stdout)

    def test_spelled_tie_and_wide_values_keep_their_exact_mean(self) -> None:
        # `1.0005` as a binary float sits a hair below the tie, so a mean
        # summed in float reads 1.000 where the spelled value rounds half-up
        # to 1.001; an int past 2**53 rounded the same way silently.
        spelled = summarize_job(
            {},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":1.0005}}}'],
        )
        expect(spelled.returncode == 0, spelled.stderr)
        expect("mean reward over 1 scored: 1.001" in spelled.stdout, spelled.stdout)
        wide = summarize_job(
            {},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":9007199254740993}}}'],
        )
        expect(wide.returncode == 0, wide.stderr)
        expect("mean reward over 1 scored: 9007199254740993.000" in wide.stdout, wide.stdout)
        negative = summarize_job(
            {},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":-1}}}'],
        )
        expect(negative.returncode == 0, negative.stderr)
        expect("mean reward over 1 scored: -1.000" in negative.stdout, negative.stdout)

    def test_tiny_negative_mean_is_zero_not_negative_zero(self) -> None:
        result = summarize_job(
            {},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":-0.00001}}}'],
        )
        expect(result.returncode == 0, result.stderr)
        expect("mean reward over 1 scored: 0.000" in result.stdout, result.stdout)
        expect("-0.000" not in result.stdout, result.stdout)

    def test_expected_count_reads_through_leading_zeros(self) -> None:
        # `000...01` spells one trial: bounding the spelling rather than the
        # value refused it while `1` passed the same one-trial job.
        with tempfile.TemporaryDirectory() as tmp:
            job = Path(tmp) / "job"
            job.mkdir()
            (job / "result.json").write_text('{"stats":{}}', encoding="utf-8")
            trial = job / "trial0"
            trial.mkdir()
            (trial / "result.json").write_text(
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}', encoding="utf-8"
            )
            result = run_summarize(str(job), "00000000000000000001")
            expect(result.returncode == 0, result.stderr)
            expect("mean reward over 1 scored: 1.000" in result.stdout, result.stdout)
            refused = run_summarize(str(job), "000")
            expect(refused.returncode == 2, refused.stderr)


class SampleRefusals(unittest.TestCase):
    def test_unresulted_trial_directory_is_refused_not_dropped(self) -> None:
        # A directory with no result is a case that never reached a result:
        # scoring only the trials that landed reads as the whole sample.
        with tempfile.TemporaryDirectory() as tmp:
            job = Path(tmp) / "job"
            job.mkdir()
            (job / "result.json").write_text('{"stats":{}}', encoding="utf-8")
            landed = job / "trial0"
            landed.mkdir()
            (landed / "result.json").write_text(
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}', encoding="utf-8"
            )
            stopped = job / "trial1"
            stopped.mkdir()
            result = run_summarize(str(job))
            expect(result.returncode == 1, result.stderr)
            expect("with no result" in result.stderr, result.stderr)
            expect(result.stdout == "", result.stdout)

    def test_empty_job_and_wrong_expected_count_are_refused(self) -> None:
        result = summarize_job({}, [])
        expect(result.returncode == 1, result.stderr)
        expect("holds no trial result" in result.stderr, result.stderr)
        expect(result.stdout == "", result.stdout)
        with tempfile.TemporaryDirectory() as tmp:
            job = Path(tmp) / "job"
            job.mkdir()
            (job / "result.json").write_text('{"stats":{}}', encoding="utf-8")
            trial = job / "trial0"
            trial.mkdir()
            (trial / "result.json").write_text(
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}', encoding="utf-8"
            )
            short = run_summarize(str(job), "2")
            expect(short.returncode == 1, short.stderr)
            expect("tasks were asked" in short.stderr, short.stderr)
            expect(short.stdout == "", short.stdout)

    def test_duplicate_task_is_refused(self) -> None:
        result = summarize_job(
            {},
            [
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}',
                '{"task_name":"a","verifier_result":{"rewards":{"reward":0}}}',
            ],
        )
        expect(result.returncode == 1, result.stderr)
        expect("two trials for task a" in result.stderr, result.stderr)
        expect(result.stdout == "", result.stdout)

    def test_unscored_trial_is_refused_not_dropped_from_mean(self) -> None:
        for row in (
            '{"task_name":"a","verifier_result":{"rewards":{"reward":NaN}}}',
            '{"task_name":"a","verifier_result":{"rewards":{"reward":Infinity}}}',
            '{"task_name":"a","verifier_result":{"rewards":{"reward":true}}}',
            '{"task_name":"a","verifier_result":{"rewards":{"reward":"1"}}}',
            '{"task_name":"a"}',
        ):
            result = summarize_job({}, [row, '{"task_name":"b","verifier_result":{"rewards":{"reward":1}}}'])
            expect(result.returncode == 1, (row, result.stderr, result.stdout))
            expect("only 1 carry a" in result.stderr, result.stderr)
            expect(result.stdout == "", result.stdout)

    def test_stats_mismatch_and_malformed_result_refused(self) -> None:
        result = summarize_job(
            {"n_completed_trials": 1, "n_errored_trials": 2},
            ['{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}'],
        )
        expect(result.returncode == 1, result.stderr)
        expect("harbor recorded 2 errored trials" in result.stderr, result.stderr)
        malformed = summarize_job({}, ["not json"])
        expect(malformed.returncode == 1, malformed.stderr)
        expect("could not be read as a result" in malformed.stderr, malformed.stderr)
        non_object = summarize_job({}, ["[1,2]"])
        expect(non_object.returncode == 1, non_object.stderr)
        expect("is not a result object" in non_object.stderr, non_object.stderr)


class ScriptWiring(unittest.TestCase):
    def test_script_still_runs_as_a_program(self) -> None:
        # The cases above call `main()` in-process; this one spawn pins that
        # `python3 summarize.py JOB` still wires argv to the same exit code.
        with tempfile.TemporaryDirectory() as tmp:
            job = Path(tmp) / "job"
            job.mkdir()
            (job / "result.json").write_text('{"stats":{}}', encoding="utf-8")
            trial = job / "trial0"
            trial.mkdir()
            (trial / "result.json").write_text(
                '{"task_name":"a","verifier_result":{"rewards":{"reward":1}}}', encoding="utf-8"
            )
            # because: this test runs only the repository's own summarizer over a synthetic job directory
            result = subprocess.run(  # noqa: S603
                [sys.executable, str(HERE / "summarize.py"), str(job)],
                capture_output=True,
                text=True,
                check=False,
            )
            expect(result.returncode == 0, result.stderr)
            expect("mean reward over 1 scored: 1.000" in result.stdout, result.stdout)


if __name__ == "__main__":
    unittest.main()
