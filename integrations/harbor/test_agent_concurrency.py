#!/usr/bin/env python3
"""Concurrency checks for the Harbor adapter's log/config writes.

    python3 integrations/harbor/test_agent_concurrency.py

Harbor runs trials concurrently on one event loop (`-n` jobs). The adapter's
async `setup`/`run` must not block that loop with synchronous write+fsync,
and concurrent atomic writes to one path must never splice or tear: each
writer's staging file is unique and the rename is atomic, so a reader sees
one whole text or the other, never a mixture.
"""

import asyncio
import contextlib
import importlib.util
import inspect
import logging
import sys
import tempfile
import time
import types
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent

# The adapter subclasses Harbor's BaseAgent; stub the import so this file
# runs without the Harbor venv installed.
_base = types.ModuleType("harbor.agents.base")


class _BaseAgent:
    def __init__(self, *_args: object, **kwargs: object) -> None:
        self.logs_dir = kwargs.get("logs_dir", Path())
        self.model_name = kwargs.get("model_name")
        self.logger = logging.getLogger("test-agent")


# because: ModuleType has no BaseAgent attribute; this stub installs the class Harbor subclasses
_base.BaseAgent = _BaseAgent  # type: ignore[attr-defined]
for _name in ("harbor", "harbor.agents"):
    _mod = types.ModuleType(_name)
    sys.modules.setdefault(_name, _mod)
sys.modules["harbor.agents.base"] = _base

_spec = importlib.util.spec_from_file_location("microagent_agent", HERE / "microagent_agent.py")
agent_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(agent_mod)


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


class WriteAtomicConcurrency(unittest.TestCase):
    def test_concurrent_writers_never_tear_or_splice(self) -> None:
        async def run() -> None:
            with tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "shared.txt"
                # Each payload is unique at every offset, not only in its
                # prefix: a prefix plus one repeated byte is spliced at
                # any offset inside the repeated run and still equals the
                # head writer's whole text byte for byte, so the check
                # below passed the torn write it exists to refuse. The
                # repeated block spells the writer index, so a splice of
                # two texts differs from both at the seam.
                texts = [f"writer-{index}-" + str(index) * 10_000 for index in range(8)]
                await asyncio.gather(*[asyncio.to_thread(agent_mod.write_atomic, path, text) for text in texts])
                landed = path.read_text(encoding="utf-8")
                expect(landed in texts, "landed text is exactly one writer's text, unspliced")
                # because: the glob runs after every writer joined, so it blocks nothing
                expect(list(Path(tmp).glob(".*.tmp")) == [], "no staging file left behind")  # noqa: ASYNC240

        asyncio.run(run())

    def test_write_log_does_not_block_the_event_loop(self) -> None:
        # Patch fsync to sleep: a synchronous write_log would stall the loop
        # for the whole sleep; offloaded via to_thread, a ticker task keeps
        # ticking while the write is in flight.
        async def run() -> tuple[int, str]:
            with tempfile.TemporaryDirectory() as tmp:
                agent = agent_mod.Microagent(logs_dir=Path(tmp))
                original = agent_mod.os.fsync

                def slow_fsync(_fd: int) -> None:
                    time.sleep(0.3)

                # because: agent_mod.os is the stdlib os module; patching its fsync is the test subject
                agent_mod.os.fsync = slow_fsync  # type: ignore[misc]
                ticks = 0
                try:

                    async def ticker() -> None:
                        nonlocal ticks
                        while True:
                            ticks += 1
                            await asyncio.sleep(0.01)

                    tick_task = asyncio.create_task(ticker())
                    await agent.write_log(Path(tmp) / "log.txt", "transcript")
                    tick_task.cancel()
                    with contextlib.suppress(asyncio.CancelledError):
                        await tick_task
                finally:
                    # because: agent_mod.os is the stdlib os module; restoring the patched fsync is the test subject
                    agent_mod.os.fsync = original  # type: ignore[misc]
                text = (Path(tmp) / "log.txt").read_text(encoding="utf-8")
                return ticks, text

        ticks, text = asyncio.run(run())
        # 0.3s of fsync sleeps (file + directory): a blocking write would
        # allow ~0 ticks; offloaded, the ticker runs dozens of times.
        expect(ticks >= 5, f"event loop kept ticking during write_log (ticks={ticks})")
        expect(text == "transcript", "log landed whole")

    def test_cancelled_write_log_does_not_clobber_newer_write(self) -> None:
        # `asyncio.to_thread` cannot cancel a thread already running: the
        # cancelled writer keeps staging in its worker. Without the same-path
        # gate it renames its stale text over the newer write that landed
        # after the cancellation, so the file ends with the cancelled
        # transcript rather than the finished run's.
        async def run() -> str:
            with tempfile.TemporaryDirectory() as tmp:
                agent = agent_mod.Microagent(logs_dir=Path(tmp))
                original = agent_mod.os.fsync
                calls = 0

                def slow_first_fsync(_fd: int) -> None:
                    nonlocal calls
                    calls += 1
                    if calls == 1:
                        time.sleep(0.3)

                # because: agent_mod.os is the stdlib os module; patching its fsync is the test subject
                agent_mod.os.fsync = slow_first_fsync  # type: ignore[misc]
                path = Path(tmp) / "log.txt"
                try:
                    task = asyncio.create_task(agent.write_log(path, "cancelled"))
                    # Cancel only once the writer is in flight in its worker:
                    # a fixed sleep race loses on a loaded machine, where the
                    # task is cancelled before the thread ever runs, no
                    # writer exists to be gated, and the assertions below
                    # pass over a case that never reached the gate -- the
                    # vacuous pass a broken gate needs. Polling for the
                    # fsync entry proves the compared work started; the
                    # deadline refuses rather than publishing a verdict
                    # over a writer that never arrived.
                    loop = asyncio.get_running_loop()
                    reached = loop.time() + 5.0
                    while calls == 0:
                        expect(loop.time() < reached, "cancelled writer never reached its fsync")
                        await asyncio.sleep(0.005)
                    task.cancel()
                    with contextlib.suppress(asyncio.CancelledError):
                        await task
                finally:
                    # because: agent_mod.os is the stdlib os module; restoring the patched fsync is the test subject
                    agent_mod.os.fsync = original  # type: ignore[misc]
                await agent.write_log(path, "finished")
                # Let the orphaned worker thread reach its gate check and
                # drop its staging file. Poll for that observable outcome
                # instead of a fixed half-second guess: the guess burned
                # 0.5s on every run yet could still pass over a worker
                # that had not yet staged (vacuous, cleared below) on a
                # loaded host. The 5s deadline refuses rather than
                # publishing a verdict over a staging file still in
                # flight, the same bound the fsync-entry poll above uses.
                staging_deadline = loop.time() + 5.0
                while True:
                    # because: a blocking glob polls the orphaned worker's staging; the loop has nothing else to run
                    staging = list(Path(tmp).glob(".*.tmp"))  # noqa: ASYNC240
                    if not staging:
                        break
                    expect(loop.time() < staging_deadline, "orphaned writer never dropped its staging file")
                    await asyncio.sleep(0.005)
                # because: the glob runs after every writer joined, so it blocks nothing
                expect(list(Path(tmp).glob(".*.tmp")) == [], "no staging file left behind")  # noqa: ASYNC240
                return path.read_text(encoding="utf-8")

        landed = asyncio.run(run())
        expect(landed == "finished", f"newer write stands, got {landed!r}")

    def test_write_log_is_async(self) -> None:
        expect(inspect.iscoroutinefunction(agent_mod.Microagent.write_log), "write_log is a coroutine function")

    def test_run_publishes_context_before_log_writes_suspend(self) -> None:
        # Harbor reads the context after run() ends, however it ends. A
        # cancellation landing while a log write is suspended in its worker
        # thread must not take the token accounting with it: run() publishes
        # the context from the finished result before the first write awaits.
        usage_line = '{"type":"usage","usage":{"prompt_tokens":10,"completion_tokens":3}}\n'

        class _Result:
            stdout = usage_line + "hello\n"
            stderr = ""
            return_code = 0

        class _Env:
            async def exec(self, **_kwargs: object) -> _Result:
                return _Result()

        class _Context:
            n_input_tokens: object = None
            n_output_tokens: object = None
            metadata: object = None

        async def run() -> _Context:
            with tempfile.TemporaryDirectory() as tmp:
                agent = agent_mod.Microagent(logs_dir=Path(tmp))
                original = agent_mod.os.fsync

                fsyncs = 0

                def slow_fsync(_fd: int) -> None:
                    nonlocal fsyncs
                    fsyncs += 1
                    time.sleep(0.4)

                # because: agent_mod.os is the stdlib os module; patching its fsync is the test subject
                agent_mod.os.fsync = slow_fsync  # type: ignore[misc]
                context = _Context()
                try:
                    # because: _Env and _Context here are the local stand-ins for
                    # Harbor's BaseEnvironment and AgentContext that `run` takes
                    task = asyncio.create_task(agent.run("instruction", _Env(), context))  # type: ignore[arg-type]
                    # Cancel only once the context is published and a log
                    # write is suspended in its worker. A fixed sleep race
                    # loses both ways on a loaded machine: cancelling before
                    # the publish fails an unchanged build for a race it did
                    # not lose, and cancelling before any write suspends
                    # passes a build whose publish sits after the write.
                    # Polling for both facts proves the compared state was
                    # reached; the deadline refuses rather than guessing.
                    loop = asyncio.get_running_loop()
                    reached = loop.time() + 5.0
                    while context.n_input_tokens is None or fsyncs == 0:
                        expect(loop.time() < reached, "context never published behind a suspended log write")
                        await asyncio.sleep(0.005)
                    task.cancel()
                    with contextlib.suppress(asyncio.CancelledError):
                        await task
                finally:
                    # because: agent_mod.os is the stdlib os module; restoring the patched fsync is the test subject
                    agent_mod.os.fsync = original  # type: ignore[misc]
                return context

        # run() reads the provider key and base URL from the host environment;
        # pin both so the check does not depend on the invoking shell.
        with unittest.mock.patch.dict(
            agent_mod.os.environ,
            {"MICROAGENT_API_KEY": "test-key", "MICROAGENT_BASE_URL": "https://example.invalid"},
        ):
            context = asyncio.run(run())
        expect(
            context.n_input_tokens == 10,
            f"input tokens published before the cancelled write (got {context.n_input_tokens!r})",
        )
        expect(
            context.n_output_tokens == 3,
            f"output tokens published before the cancelled write (got {context.n_output_tokens!r})",
        )
        expect(
            isinstance(context.metadata, dict) and context.metadata.get("return_code") == 0,
            f"metadata published before the cancelled write (got {context.metadata!r})",
        )

    def test_shipped_mode_guard(self) -> None:
        # Only a version line ending in the shipped mode passes: Debug and
        # ReleaseFast builds, an empty line and a garbled one all refuse,
        # because none proves ReleaseSmall and a scored run in another mode
        # reads as the shipped mode's figure.
        source = Path("microagent-fixture")
        agent_mod.check_shipped_mode(source, "microagent 0.41.0 (ReleaseSmall)\n")
        for line in ("microagent 0.41.0 (Debug)", "microagent 0.41.0 (ReleaseFast)", "", "garbled"):
            try:
                agent_mod.check_shipped_mode(source, line)
            except RuntimeError as exc:
                expect("not ReleaseSmall" in str(exc), f"refusal names the mode for {line!r}: {exc}")
                expect("make musl" in str(exc), f"refusal names the rebuild for {line!r}: {exc}")
            else:
                raise AssertionError(f"version line {line!r} passed the shipped-mode guard")


class ForeignArchBinary(unittest.TestCase):
    def test_enoexec_skips_the_host_check_and_the_container_still_enforces_the_mode(self) -> None:
        # An x86_64 binary on an arm64 Mac cannot run on the host; the junk
        # bytes below fail exec the same way (ENOEXEC). The host check is
        # skipped, the file is uploaded, and the container's Debug line is
        # what refuses.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root / "microagent-foreign"
            binary.write_bytes(b"\x7fELF-not-for-this-host")
            binary.chmod(0o755)
            uploads: list[str] = []

            class _Result:
                return_code = 0
                stdout = "microagent 0.41.0 (Debug)\n"
                stderr = ""

            class _Env:
                async def upload_file(self, source_path: object, target_path: object) -> None:
                    del source_path
                    uploads.append(str(target_path))

                async def exec(self, **_kwargs: object) -> _Result:
                    return _Result()

            agent = agent_mod.Microagent(logs_dir=root, model_name="openai/default")
            env = {"MICROAGENT_API_KEY": "k", "MICROAGENT_BINARY": str(binary)}
            with unittest.mock.patch.dict(agent_mod.os.environ, env, clear=True):
                try:
                    asyncio.run(agent.setup(_Env()))
                except RuntimeError as exc:
                    expect("not ReleaseSmall" in str(exc), f"container line refuses the mode: {exc}")
                    expect("did not run on the host" not in str(exc), f"host ENOEXEC was not fatal: {exc}")
                else:
                    raise AssertionError("a Debug container binary passed setup")
            expect(agent_mod.REMOTE_PATH in uploads, f"the binary was uploaded: {uploads}")


class ProviderOrder(unittest.TestCase):
    def config_for(self, value: str | None) -> str:
        env = {} if value is None else {"MICROAGENT_PROVIDER_ORDER": value}
        with unittest.mock.patch.dict(agent_mod.os.environ, env, clear=True):
            return agent_mod.bench_config()

    def test_pin_is_written_ahead_of_the_tables(self) -> None:
        text = self.config_for(" BaseTen , Fireworks ")
        expect(
            text.startswith('provider_order = ["BaseTen", "Fireworks"]\nprovider_fallbacks = false\n[tools.'),
            f"pin precedes the tool tables: {text!r}",
        )
        expect(self.config_for(None) == agent_mod.BENCH_CONFIG, "unset leaves the config unpinned")

    def test_guard_off_is_written_and_bad_values_refused(self) -> None:
        env = {"MICROAGENT_GUARD_CREDENTIALS": "false", "MICROAGENT_PROVIDER_ORDER": "BaseTen"}
        with unittest.mock.patch.dict(agent_mod.os.environ, env, clear=True):
            text = agent_mod.bench_config()
        expect(text.startswith("guard_credentials = false\nprovider_order = "), f"guard line leads: {text!r}")
        with unittest.mock.patch.dict(agent_mod.os.environ, {"MICROAGENT_GUARD_CREDENTIALS": "true"}, clear=True):
            text = agent_mod.bench_config()
        expect(text == "guard_credentials = true\n" + agent_mod.BENCH_CONFIG, f"true turns it on: {text!r}")
        with unittest.mock.patch.dict(agent_mod.os.environ, {}, clear=True):
            expect(agent_mod.bench_config() == agent_mod.BENCH_CONFIG, "unset leaves the binary's default")
        with unittest.mock.patch.dict(agent_mod.os.environ, {"MICROAGENT_GUARD_CREDENTIALS": "off"}, clear=True):
            try:
                agent_mod.bench_config()
            except RuntimeError as exc:
                expect("MICROAGENT_GUARD_CREDENTIALS" in str(exc), f"refusal names the variable: {exc}")
            else:
                raise AssertionError("MICROAGENT_GUARD_CREDENTIALS=off was accepted")

    def test_unquotable_names_are_refused(self) -> None:
        for bad in ('Base"Ten', "Base\\Ten", "BaseTen,,Fireworks", "Base\tTen"):
            try:
                self.config_for(bad)
            except RuntimeError as exc:
                expect("MICROAGENT_PROVIDER_ORDER" in str(exc), f"refusal names the variable for {bad!r}: {exc}")
            else:
                raise AssertionError(f"provider name {bad!r} was accepted")


class CleartextBaseUrl(unittest.TestCase):
    LAN = "http://192.168.10.112/v1"

    def base_url_with(self, allow: str | None) -> str:
        env = {"MICROAGENT_BASE_URL": self.LAN}
        if allow is not None:
            env["MICROAGENT_ALLOW_CLEARTEXT_BASE_URL"] = allow
        with unittest.mock.patch.dict(agent_mod.os.environ, env, clear=True):
            return agent_mod.base_url()

    def test_plaintext_lan_url_is_refused_unless_opted_in_with_exactly_one(self) -> None:
        for allow in (None, "", "0", "true", "yes"):
            try:
                self.base_url_with(allow)
            except RuntimeError as exc:
                expect("in the clear" in str(exc), f"refusal says why for {allow!r}: {exc}")
                expect("MICROAGENT_ALLOW_CLEARTEXT_BASE_URL=1" in str(exc), f"refusal names the opt-in: {exc}")
            else:
                raise AssertionError(f"plaintext LAN url accepted with opt-in {allow!r}")
        expect(self.base_url_with("1") == self.LAN, "=1 lets the LAN url through")
        expect(self.base_url_with(" 1\n") == self.LAN, "the opt-in is trimmed like every host variable")

    def test_opt_in_does_not_loosen_the_other_checks(self) -> None:
        env = {"MICROAGENT_BASE_URL": "ftp://192.168.10.112/v1", "MICROAGENT_ALLOW_CLEARTEXT_BASE_URL": "1"}
        with unittest.mock.patch.dict(agent_mod.os.environ, env, clear=True):
            try:
                agent_mod.base_url()
            except RuntimeError as exc:
                expect("http or https" in str(exc), f"scheme still checked: {exc}")
            else:
                raise AssertionError("ftp url accepted under the cleartext opt-in")


class TrialTimeout(unittest.TestCase):
    """The run takes harbor's deadline for the task, not a fixed default."""

    def run_with(self, task_toml: str | None, trial: dict[str, object], env: dict[str, str]) -> dict[str, object]:
        class _Result:
            stdout = ""
            stderr = ""
            return_code = 0

        class _Context:
            n_input_tokens: object = None
            n_cache_tokens: object = None
            n_output_tokens: object = None
            metadata: object = None

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "environment").mkdir()
            if task_toml is not None:
                (root / "task.toml").write_text(task_toml)
            (root / "config.json").write_text(agent_mod.json.dumps(trial))
            seen: dict[str, object] = {}

            class _Env:
                environment_dir = root / "environment"
                trial_paths = types.SimpleNamespace(config_path=root / "config.json")

                async def exec(self, **kwargs: object) -> _Result:
                    seen.update(kwargs)
                    return _Result()

            agent = agent_mod.Microagent(logs_dir=root, model_name="m")
            base = {"MICROAGENT_API_KEY": "k", "MICROAGENT_BASE_URL": "https://example.invalid"}
            with unittest.mock.patch.dict(agent_mod.os.environ, {**base, **env}, clear=True):
                # because: _Env and _Context are the local stand-ins for Harbor's BaseEnvironment and AgentContext
                asyncio.run(agent.run("instruction", _Env(), _Context()))  # type: ignore[arg-type]
            return seen

    def budget(self, seen: dict[str, object]) -> str:
        words = str(seen["command"]).split()
        return words[words.index("--budget") + 1]

    def test_task_timeout_sets_budget_and_exec_timeout(self) -> None:
        seen = self.run_with("[agent]\ntimeout_sec = 3600.0\n", {"agent": {}, "timeout_multiplier": 1.0}, {})
        expect(
            seen["timeout_sec"] == 3600 - agent_mod.EXEC_EARLY_S,
            f"exec timeout is the task's (got {seen['timeout_sec']!r})",
        )
        expect(self.budget(seen) == str(3600 - agent_mod.TEARDOWN_ROOM_S), f"budget fills the room: {seen}")

    def test_short_task_keeps_all_but_a_minute(self) -> None:
        # A 900 s task ran a 540 s budget when the final-push grace was reserved.
        seen = self.run_with("[agent]\ntimeout_sec = 900.0\n", {"agent": {}, "timeout_multiplier": 1.0}, {})
        expect(self.budget(seen) == "840", f"900 s task runs an 840 s budget: {seen}")

    def test_override_cap_and_multiplier_follow_harbor(self) -> None:
        trial = {"agent": {"override_timeout_sec": 2000, "max_timeout_sec": 1800}, "timeout_multiplier": 0.5}
        seen = self.run_with("[agent]\ntimeout_sec = 28800.0\n", trial, {})
        expect(
            seen["timeout_sec"] == 900 - agent_mod.EXEC_EARLY_S,
            f"min(override, max) x multiplier (got {seen['timeout_sec']!r})",
        )
        trial = {"agent": {}, "timeout_multiplier": 4.0, "agent_timeout_multiplier": 2.0}
        seen = self.run_with("[agent]\ntimeout_sec = 900.0\n", trial, {})
        expect(
            seen["timeout_sec"] == 1800 - agent_mod.EXEC_EARLY_S,
            f"the agent multiplier wins (got {seen['timeout_sec']!r})",
        )

    def test_operator_values_win_and_missing_task_falls_back(self) -> None:
        task = "[agent]\ntimeout_sec = 3600.0\n"
        seen = self.run_with(task, {"agent": {}}, {"MICROAGENT_AGENT_TIMEOUT_SEC": "1000"})
        expect(
            seen["timeout_sec"] == 1000 - agent_mod.EXEC_EARLY_S, f"operator timeout wins (got {seen['timeout_sec']!r})"
        )
        seen = self.run_with(task, {"agent": {}}, {"MICROAGENT_BUDGET_SECONDS": "600"})
        expect(self.budget(seen) == "600", f"operator budget wins under a larger room: {seen}")
        seen = self.run_with(None, {"agent": {}}, {})
        default = int(agent_mod.DEFAULT_AGENT_TIMEOUT_SEC)
        expect(
            seen["timeout_sec"] == default - agent_mod.EXEC_EARLY_S,
            f"no task.toml falls back to the default (got {seen['timeout_sec']!r})",
        )
        expect(self.budget(seen) == str(default - agent_mod.TEARDOWN_ROOM_S), f"budget fills the room: {seen}")


class StoppedRun(unittest.TestCase):
    def test_stopped_run_keeps_its_transcript_and_tokens(self) -> None:
        # harbor's exec returns nothing from a command it times out, and a run
        # killed by harbor's own deadline recorded neither transcript nor tokens.
        usage_line = '{"type":"usage","usage":{"prompt_tokens":40,"cached_tokens":30,"completion_tokens":5}}\n'
        calls: list[dict[str, object]] = []

        class _Result:
            stdout = usage_line + "partial work\n"
            stderr = "microagent: budget of 840s reached after 9 turn(s); one final turn\n"
            return_code = 0

        class _Context:
            n_input_tokens: object = None
            n_cache_tokens: object = None
            n_output_tokens: object = None
            metadata: object = None

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "environment").mkdir()
            (root / "task.toml").write_text("[agent]\ntimeout_sec = 900.0\n")
            (root / "config.json").write_text(agent_mod.json.dumps({"agent": {}}))

            class _Env:
                environment_dir = root / "environment"
                trial_paths = types.SimpleNamespace(config_path=root / "config.json")

                async def exec(self, **kwargs: object) -> _Result:
                    calls.append(kwargs)
                    if len(calls) == 1:
                        raise RuntimeError("Command timed out after 870 seconds")
                    return _Result()

            agent = agent_mod.Microagent(logs_dir=root / "logs", model_name="m")
            context = _Context()
            base = {"MICROAGENT_API_KEY": "k", "MICROAGENT_BASE_URL": "https://example.invalid"}
            with unittest.mock.patch.dict(agent_mod.os.environ, base, clear=True):
                # because: _Env and _Context are the local stand-ins for Harbor's BaseEnvironment and AgentContext
                asyncio.run(agent.run("instruction", _Env(), context))  # type: ignore[arg-type]
            readback = f"cat {agent_mod.REMOTE_STDOUT_PATH}; cat {agent_mod.REMOTE_STDERR_PATH} >&2"
            expect(calls[1]["command"] == readback, calls)
            expect(f">{agent_mod.REMOTE_STDOUT_PATH}" in str(calls[0]["command"]), calls[0])
            expect(
                (context.n_input_tokens, context.n_cache_tokens, context.n_output_tokens) == (40, 30, 5), vars(context)
            )
            log = (root / "logs" / "microagent-stdout.txt").read_text(encoding="utf-8")
            expect(log.endswith("partial work\n"), log)
            expect((root / "logs" / "microagent-timeout.txt").exists(), "timeout recorded")
            err = (root / "logs" / "microagent-stderr.txt").read_text(encoding="utf-8")
            expect("one final turn" in err, err)


if __name__ == "__main__":
    unittest.main()
