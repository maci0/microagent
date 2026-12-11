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
                texts = [f"writer-{index}-" + "x" * 10_000 for index in range(8)]
                await asyncio.gather(*[asyncio.to_thread(agent_mod.write_atomic, path, text) for text in texts])
                landed = path.read_text(encoding="utf-8")
                expect(landed in texts, "landed text is exactly one writer's text, unspliced")
                # The glob runs after every writer joined, so it blocks nothing.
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

    def test_write_log_is_async(self) -> None:
        expect(inspect.iscoroutinefunction(agent_mod.Microagent.write_log), "write_log is a coroutine function")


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


if __name__ == "__main__":
    unittest.main()
