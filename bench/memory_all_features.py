"""Measure ReleaseSmall peak RSS with ALL opt-in microagent features enabled simultaneously.

- Landlock/Seatbelt sandbox (sandbox.enabled = true)
- Repository instructions (AGENTS.md)
- Skills discovery & prompt injection (SKILL.md)
- Live HTTP MCP server (JSON-RPC initialize + tools/list + schema merge)
- OpenTelemetry OTLP HTTP export (loopback collector)
- Structured output (--output-schema <file>)
- Atomic answer capture (--output-file <path>)
- Session JSONL log (MICROAGENT_SESSION_DIR)
- Denied shell commands (deny_commands)

Uses the exact same bench/maxrss.py (ptrace VmHWM at exit, 5-run median) as bench/memory.py.
"""

from __future__ import annotations

import json
import os
import platform
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from threading import Thread

from stub_provider import Handler


class McpOtelHandler(BaseHTTPRequestHandler):
    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length else b""
        if self.path.startswith("/mcp"):
            try:
                msg = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                msg = {}
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                resp = {
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "protocolVersion": "2025-03-26",
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "stub-mcp", "version": "1.0"},
                    },
                }
            elif method == "tools/list":
                resp = {
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "tools": [
                            {
                                "name": "ping",
                                "description": "Ping stub tool",
                                "inputSchema": {"type": "object", "properties": {}},
                            }
                        ]
                    },
                }
            else:
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            payload = json.dumps(resp).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        # OTLP traces/logs collector endpoint
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    # because: keep the base handler signature while silencing benchmark traffic
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002, ARG002
        return


def main() -> int:
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("memory budgets require x86_64 Linux")
    binary = Path(sys.argv[1]).resolve(strict=True)
    probe = Path(__file__).with_name("maxrss.py").resolve()

    with (
        TemporaryDirectory() as work_str,
        ThreadingHTTPServer(("127.0.0.1", 0), Handler) as provider,
        ThreadingHTTPServer(("127.0.0.1", 0), McpOtelHandler) as sidecar,
    ):
        Thread(target=provider.serve_forever, daemon=True).start()
        Thread(target=sidecar.serve_forever, daemon=True).start()

        work = Path(work_str)
        (work / "AGENTS.md").write_text("# Repo instructions\nKeep answers concise.\n", encoding="utf-8")
        skill_dir = work / "skills" / "demo"
        skill_dir.mkdir(parents=True)
        (skill_dir / "SKILL.md").write_text(
            "---\nname: demo\ndescription: Demo skill for all-features benchmark\n---\nUse carefully.\n",
            encoding="utf-8",
        )
        schema_file = work / "schema.json"
        schema_file.write_text(
            json.dumps({"type": "object", "properties": {"answer": {"type": "string"}}, "required": ["answer"]}),
            encoding="utf-8",
        )
        out_file = work / "answer.txt"
        sess_dir = work / "sessions"
        sess_dir.mkdir()
        img_file = work / "pixel.png"
        img_file.write_bytes(
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
            b"\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0"
            b"\x00\x00\x03\x01\x01\x00\x18\xdd\x8d\xb0\x00\x00\x00\x00IEND\xaeB`\x82"
        )
        cfg_file = work / "config.toml"
        cfg_file.write_text(
            f'system_prompt_extra = "Be concise."\n'
            f'agents_files = ["AGENTS.md"]\n'
            f'skills = ["{work / "skills"}"]\n'
            f'deny_commands = ["sudo", "rm -rf /"]\n'
            f"fetch = true\n"
            f"subagent = true\n"
            f"bg_process = true\n"
            f"http = true\n"
            f"ask_user = true\n"
            f"\n"
            f"[hooks]\n"
            f'pre_tool = ":"\n'
            f'post_tool = ":"\n'
            f'on_edit = ":"\n'
            f"timeout_ms = 5000\n"
            f"\n"
            f"[lsp]\n"
            f'command = "zls"\n'
            f"timeout_ms = 5000\n"
            f"\n"
            f"[sandbox]\n"
            f"enabled = true\n"
            f'writable = ["{work}"]\n'
            f"\n"
            f"[[mcp]]\n"
            f'name = "stub"\n'
            f'url = "http://127.0.0.1:{sidecar.server_port}/mcp"\n',
            encoding="utf-8",
        )
        cfg_file.chmod(0o600)

        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": work_str,
            "MICROAGENT_BASE_URL": f"http://127.0.0.1:{provider.server_port}/v1",
            "MICROAGENT_API_KEY": "test",
            "MICROAGENT_CONFIG": str(cfg_file),
            "MICROAGENT_SESSION_DIR": str(sess_dir),
            "OTEL_EXPORTER_OTLP_ENDPOINT": f"http://127.0.0.1:{sidecar.server_port}",
            "OTEL_TRACES_EXPORTER": "otlp",
        }

        for frames in (1, 5000):
            Handler.frames = frames
            samples = []
            for _ in range(10):
                if out_file.exists():
                    out_file.unlink()
                # because: run the local probe with the binary as a separate argument
                res = subprocess.run(  # noqa: S603
                    [
                        sys.executable,
                        str(probe),
                        str(binary),
                        "--image",
                        str(img_file),
                        "--output-schema",
                        str(schema_file),
                        "--output-file",
                        str(out_file),
                        "say pong",
                    ],
                    env=env,
                    cwd=work_str,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    timeout=20,
                    check=False,
                )
                if res.returncode:
                    if b"no VmHWM for traced process" in res.stderr or b"[Errno 3] ptrace" in res.stderr:
                        continue
                    raise SystemExit(res.stderr.decode(errors="replace"))
                if not out_file.exists():
                    raise SystemExit("expected --output-file to be written")
                samples.append(int(res.stdout))
                if len(samples) == 5:
                    break
            peak = median(samples)
            print(f"all-features ({frames:4} frames): {peak:g} kB median ({peak / 1024:.2f} MB), samples {samples}")

        provider.shutdown()
        sidecar.shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
