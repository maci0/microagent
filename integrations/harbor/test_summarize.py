#!/usr/bin/env python3
"""Numeric-edge checks for summarize.py, runnable on its own.

    python3 integrations/harbor/test_summarize.py

Pins the wall-time rounding (exact microseconds, half-up, never binary
float), the count readings (a bool/float/negative/missing token count is no
count), and the task-name refusal (a trial naming no task is refused rather
than read off its directory, which would pass it as a distinct task).
"""

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("summarize", HERE / "summarize.py")
summarize = importlib.util.module_from_spec(spec)
spec.loader.exec_module(summarize)


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


def summarize_job(stats: object, rows: list[str]) -> subprocess.CompletedProcess:
    with tempfile.TemporaryDirectory() as tmp:
        job = Path(tmp) / "job"
        job.mkdir()
        (job / "result.json").write_text(json.dumps({"stats": stats}), encoding="utf-8")
        for index, row in enumerate(rows):
            trial = job / f"trial{index}"
            trial.mkdir()
            (trial / "result.json").write_text(row, encoding="utf-8")
        # because: this test runs only the repository's own summarizer over a synthetic job directory
        return subprocess.run(  # noqa: S603
            [sys.executable, str(HERE / "summarize.py"), str(job)],
            capture_output=True,
            text=True,
            check=False,
        )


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

    def test_finish_before_start_is_no_time(self) -> None:
        expect(
            summarize.seconds_between("2026-01-01T00:00:01Z", "2026-01-01T00:00:00.5Z") == "-",
            "finish before start is no time",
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
            # because: this test runs only the repository's own summarizer over a synthetic job directory
            result = subprocess.run(  # noqa: S603
                [sys.executable, str(HERE / "summarize.py"), str(job), "00000000000000000001"],
                capture_output=True,
                text=True,
                check=False,
            )
            expect(result.returncode == 0, result.stderr)
            expect("mean reward over 1 scored: 1.000" in result.stdout, result.stdout)
            # because: this test runs only the repository's own summarizer over a synthetic job directory
            refused = subprocess.run(  # noqa: S603
                [sys.executable, str(HERE / "summarize.py"), str(job), "000"],
                capture_output=True,
                text=True,
                check=False,
            )
            expect(refused.returncode == 2, refused.stderr)


if __name__ == "__main__":
    unittest.main()
