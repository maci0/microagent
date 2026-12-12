"""Check ReleaseSmall peak RSS against x86_64 Linux loopback budgets."""

import platform
import subprocess
import sys
from http.server import ThreadingHTTPServer
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from threading import Thread

from stub_provider import Handler


def main() -> int:
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("memory budgets require x86_64 Linux")
    binary = Path(sys.argv[1]).resolve(strict=True)
    probe = Path(__file__).with_name("maxrss.py").resolve()
    failed = False
    with TemporaryDirectory() as work, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        env = {
            "MICROAGENT_BASE_URL": f"http://127.0.0.1:{server.server_port}/v1",
            "MICROAGENT_API_KEY": "test",
            "MICROAGENT_CONFIG": "",
            "MICROAGENT_SKILLS": "",
            "MICROAGENT_SESSION_DIR": work,
        }
        for frames, limit in ((1, 1050), (5000, 1200), (50000, 1600)):
            Handler.frames = frames
            samples = []
            for _ in range(10):
                # because: the interpreter and probe are local and the binary is a separate argument
                result = subprocess.run(  # noqa: S603
                    [sys.executable, probe, binary, "say pong"],
                    env=env,
                    cwd=work,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    timeout=15,
                    check=False,
                )
                if result.returncode:
                    if b"no VmHWM for traced process" in result.stderr or b"[Errno 3] ptrace" in result.stderr:
                        continue
                    raise SystemExit(result.stderr.decode(errors="replace"))
                samples.append(int(result.stdout))
                if len(samples) == 5:
                    break
            if len(samples) < 3:
                raise SystemExit("fewer than three valid RSS samples")
            peak = median(samples)
            print(f"{frames:5} frames: {peak:g} kB median, limit {limit} kB, samples {samples}")
            failed |= peak > limit
        server.shutdown()
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
