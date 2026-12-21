"""Harbor agent adapter: run microagent inside a Terminal-Bench / Harbor task.

microagent is a static binary with its own bash/file tools, so it runs *inside*
the task container, where the task's files already are. This adapter uploads the
binary, then runs one non-interactive turn with the task instruction.

    PYTHONPATH=integrations/harbor harbor run -d terminal-bench@2.0 \\
      -i log-summary-date-ranges -a microagent_agent:Microagent \\
      -m deepseek/deepseek-v4-flash

The binary is found at $MICROAGENT_BINARY, else next to this file as
`microagent-<host arch>-linux-musl` (build with `make musl`, which is
`zig build -Dtarget=<host arch>-linux-musl -Doptimize=ReleaseSmall` followed by
the copy). The architecture is the host's, because Harbor runs the task
container on the host's architecture: an arm64 host needs the aarch64 binary,
and the x86_64 one does not execute there.

The model provider key comes from the host environment ($MICROAGENT_API_KEY) and is passed to
the container process only, never baked into the image.
"""

from __future__ import annotations

import asyncio
import errno
import ipaddress
import json
import math
import os
import platform
import re
import shlex
import shutil
import subprocess
import tempfile
import threading
import tomllib
from contextlib import contextmanager, suppress
from pathlib import Path
from typing import TYPE_CHECKING
from urllib.parse import urlsplit

from harbor.agents.base import BaseAgent

if TYPE_CHECKING:
    from collections.abc import Iterator

    from harbor.environments.base import BaseEnvironment
    from harbor.models.agent.context import AgentContext

# The musl asset for the host's own architecture, under the name the release
# publishes. Harbor runs the task container on the host's architecture, so the
# binary has to be the one the host can execute, and a name spelled for the other
# architecture is a file an arm64 container refuses to run. `uname -m` answers
# x86_64 and aarch64 already; the two aliases are what Darwin and some Linux
# images use for the same two.
_ARCH_ALIASES = {"amd64": "x86_64", "arm64": "aarch64"}
HOST_ARCH = _ARCH_ALIASES.get(_machine := platform.machine().lower(), _machine)
BINARY_NAME = f"microagent-{HOST_ARCH}-linux-musl"
REMOTE_PATH = "/usr/local/bin/microagent"
# Bare images (ubuntu, distroless) ship no CA store, and microagent's TLS then
# fails before its first request. The host's bundle is uploaded and named
# explicitly rather than relying on the image being kind.
REMOTE_CA_PATH = "/usr/local/bin/microagent-ca.crt"
REMOTE_CONFIG_PATH = "/usr/local/bin/microagent-config.toml"
# harbor's exec returns no output from a command it times out, so the run's
# streams also go to files in the container, read back when the run is stopped.
REMOTE_STDOUT_PATH = "/usr/local/bin/microagent-stdout.txt"
REMOTE_STDERR_PATH = "/usr/local/bin/microagent-stderr.txt"
# The adapter stops the run this long before the agent timeout, so harbor's own
# deadline, which cancels the agent and records nothing, does not land first.
EXEC_EARLY_S = 30
# How long reading the stopped run's output back may take.
READBACK_TIMEOUT_S = 20
# The remote tool presets are on by default, and a benchmark run is scored on the task alone, so
# the run gets no web search and no repository wikis.
BENCH_CONFIG = "".join(
    f"[tools.{name}]\nenabled = false\n" for name in ("web_search", "context7", "grep_app", "deepwiki")
)
# Probed, not selected by OS name: a host that ships its trust store somewhere
# else is found by asking the filesystem. Debian/Ubuntu, RHEL/Fedora, macOS 12+
# (which has no /etc/ssl/certs at all) and the two Homebrew prefixes, since a
# Homebrew install is where a macOS host most often keeps one.
HOST_CA_CANDIDATES = (
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/cert.pem",
    "/opt/homebrew/etc/ca-certificates/cert.pem",
    "/usr/local/etc/ca-certificates/cert.pem",
)
DEFAULT_BASE_URL = "https://openrouter.ai/api/v1"
# The turn ceiling, above the binary's `max_turns_default` (a src/main.zig test
# guards that). Spelled once: setup checks it and run passes it, so a default one
# of the two missed is a run checked for one ceiling and given another.
DEFAULT_MAX_TURNS = "1200"
# The hard cap on the in-container process when neither the operator nor the
# trial names one, and the ceiling the budget is derived from. Spelled once for
# the same reason as the turn ceiling.
DEFAULT_AGENT_TIMEOUT_SEC = "1500"
# The time the budget leaves before the caller's timeout, for the binary to
# exit and report its usage. The binary's 300 s final-push grace
# (`final_push_grace_s` in src/main.zig) is not reserved: a run killed at the
# timeout is still graded (harbor's AgentTimeoutError has should_grade) and
# file writes are atomic renames, so reserving it only cut every trial's
# working time, a 900 s task to 540 s, while other harnesses run to the timeout.
TEARDOWN_ROOM_S = 60
# The status microagent exits with when a run stopped at a ceiling rather than
# finishing: a budget, a turn limit, or an empty provider response. The work it
# did is still on disk, so the verifier scores it rather than reading an
# exception.
INCOMPLETE_EXIT_CODE = 3
# The levels the binary accepts for reasoning.effort, kept beside the defaults
# so a mistyped one is refused before a container is started rather than inside
# one.
REASONING_EFFORTS = ("minimal", "low", "medium", "high", "xhigh", "none")


def binary_path() -> Path:
    override = trimmed_env("MICROAGENT_BINARY")
    if override:
        return Path(override).expanduser().resolve()
    return Path(__file__).resolve().parent / BINARY_NAME


# The shipped CPU level on x86_64 is Zig's baseline (SSE2 only): release
# builds name `-Dtarget=` with no `-Dcpu=`, so `build.zig`'s
# `standardTargetOptions` defaults them to baseline, and baseline emits no
# VEX-encoded instruction at all. Any VEX mnemonic (`vmovaps`,
# `vzeroupper`, ...), BMI/BMI2 mnemonic (`bzhi`, `mulx`, ...) or YMM/ZMM
# register in the disassembly is therefore a wider level than the one
# whose figures a trial reads as. This is the pattern `bench/run.sh`,
# `bench/harbor.sh` and `bench/gauntlet.sh` scan with before scoring; the
# adapter checked only the mode badge, which names no CPU level, so a
# `-Dcpu=native` ReleaseSmall binary badged identically, scored on its
# wider lanes, and faulted only where the trial container's CPU lacked
# the feature.
_WIDE_RE = re.compile(
    r"[ \t]vzeroupper\b|[ \t]v[a-z][a-z0-9]*[ \t]"
    r"|[ \t](?:bzhi|mulx|rorx|sarx|shlx|shrx|pdep|pext|bextr|adcx|adox)[ \t]"
    r"|%(?:ymm|zmm)\b"
)


_BINARY_MAGICS = (b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


# because: objdump comes from shutil.which and argv is fixed, over the operator's own binary
def _scan_for_wide(objdump: str, source: Path) -> tuple[bool, int]:
    """Stream objdump line by line, stopping at the first wide line.

    Searched as it arrives rather than captured whole: a shipped binary
    disassembly is tens of megabytes, held only to search for one wide
    mnemonic. A refused binary costs no more than the refusing line; a
    clean one pays the whole scan a line at a time. An undecodable line
    kills the scan and lets the exit code decide. Returns (wide, rc)."""
    # because: objdump comes from shutil.which and argv is fixed, over the operator's own binary
    with subprocess.Popen(  # noqa: S603
        [objdump, "-d", str(source)],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
    ) as scan:
        if scan.stdout is None:
            return False, scan.wait(timeout=120)
        wide_found = False
        try:
            for line in scan.stdout:
                if _WIDE_RE.search(line):
                    wide_found = True
                    break
        except UnicodeDecodeError:
            scan.kill()
        if wide_found:
            scan.kill()
            scan.wait()
        else:
            scan.wait(timeout=120)
        rc = scan.returncode
        return wide_found, rc if rc is not None else -1


def check_shipped_mode(source: Path, version_line: str) -> None:
    """Refuse a scored run in a mode (or level) nothing ships.

    The binary's `--version` line ends with its build mode in parentheses
    (`microagent 0.41.0 (ReleaseSmall)`). Only that exact suffix passes: a
    Debug, ReleaseFast or ReleaseSafe build, an empty line and a garbled one
    all refuse, because none of them proves the shipped mode and a trial
    scored in another mode reads as the shipped mode's score. Checked on
    the host, before any upload, where the reason is printed at the command
    line rather than in a container log nobody is watching.

    The badge names no CPU level, so an x86_64 source that is a real
    binary is disassembled here as the bench scripts disassemble theirs:
    a wide instruction past the shipped baseline refuses, and a scan
    that cannot run (no `objdump`, a failed disassembly, an unreadable
    source) refuses too rather than passing on the badge alone. A
    non-binary stand-in (a text script the tests point
    `MICROAGENT_BINARY` at) never claimed a level, so a failed scan
    over it stands alone and the badge decides, as `bench/harbor.sh`
    spells it; a completed scan over one that finds a wide mnemonic
    still refuses. Another arch has no YMM/ZMM spelling to scan for, so
    the badge stands alone there.
    """
    if not version_line.rstrip().endswith(" (ReleaseSmall)"):
        raise RuntimeError(
            f"microagent binary at {source} built {version_line.strip()!r}, not ReleaseSmall; "
            "rebuild with `make musl` (zig build -Doptimize=ReleaseSmall) for a shipped-mode figure"
        )
    if HOST_ARCH != "x86_64":
        return
    try:
        with source.open("rb") as handle:
            magic = handle.read(4)
    except OSError:
        magic = b""
    is_binary = magic[:4] in _BINARY_MAGICS
    objdump = shutil.which("objdump")
    if objdump is None:
        if is_binary:
            raise RuntimeError(
                f"microagent binary at {source} built {version_line.strip()!r} with no CPU level checked: "
                "no objdump on PATH, so its shipped baseline level was not verified; "
                "install objdump or rebuild with `make musl` "
                "(zig build -Doptimize=ReleaseSmall -Dcpu=baseline) for a shipped-level figure"
            )
        return
    _refuse_scan(source, version_line, is_binary=is_binary, objdump=objdump)


# because: is_binary is classified from magic in the caller, not a literal here
def _refuse_scan(source: Path, version_line: str, is_binary: bool, objdump: str) -> None:  # noqa: FBT001
    """Refuse on the streamed scan's verdict: a failed scan over a real
    binary, or a wide instruction in a completed one. A failed scan over
    a stand-in stands alone and the badge decides."""
    try:
        wide_found, returncode = _scan_for_wide(objdump, source)
    except (OSError, subprocess.TimeoutExpired) as exc:
        if is_binary:
            raise RuntimeError(
                f"microagent binary at {source} built {version_line.strip()!r} with no CPU level checked: "
                f"objdump could not disassemble it ({exc}); "
                "rebuild with `make musl` (zig build -Doptimize=ReleaseSmall -Dcpu=baseline) "
                "for a shipped-level figure"
            ) from exc
        return
    if returncode != 0:
        if is_binary:
            raise RuntimeError(
                f"microagent binary at {source} built {version_line.strip()!r} with no CPU level checked: "
                f"objdump exited {returncode} disassembling it; "
                "rebuild with `make musl` (zig build -Doptimize=ReleaseSmall -Dcpu=baseline) "
                "for a shipped-level figure"
            )
        return
    if wide_found:
        raise RuntimeError(
            f"microagent binary at {source} built {version_line.strip()!r} with YMM/ZMM registers "
            "past the baseline CPU level; rebuild with `make musl` "
            "(zig build -Doptimize=ReleaseSmall -Dcpu=baseline) for a shipped-level figure"
        )


def trimmed_env(name: str) -> str | None:
    """A host variable with surrounding whitespace removed, or None when it is
    unset or holds nothing but whitespace. A wrapper that populates the
    environment from a file exports the newline that file ended with, and a path
    carrying one names a file nothing holds: the adapter would report a binary
    or a bundle that is not there rather than the value it was given."""
    raw = os.environ.get(name)
    if raw is None:
        return None
    value = raw.strip()
    return value or None


def host_ca_bundle() -> Path | None:
    # The binary's own order (net.caBundlePath): the project's variable first,
    # then the one the system trust store tooling uses, and only then the probed
    # system store. An operator who set MICROAGENT_CA_BUNDLE for the run on this
    # host means the same bundle for the run in the container, and reading only
    # SSL_CERT_FILE would upload the system store instead and trust the wrong
    # root for a benchmark. SSL_CERT_FILE comes before the probed paths for the
    # same reason: it is a variable the operator set, and the probe is a
    # fallback. A host that set it, a CI runner carrying a private CA among
    # them, would otherwise upload the system store and fail the first request
    # against a root it could have reached.
    candidates = (
        c for c in (trimmed_env("MICROAGENT_CA_BUNDLE"), trimmed_env("SSL_CERT_FILE"), *HOST_CA_CANDIDATES) if c
    )
    for candidate in candidates:
        path = Path(candidate)
        if path.is_file():
            # Resolve first: on most distributions this path is a symlink into
            # ca-certificates/extracted, and docker cp copies the link, leaving
            # the container with a dangling symlink where a PEM should be.
            return path.resolve()
    return None


def api_key() -> str:
    # The one variable the binary reads for its key (`key_var` in src/main.zig), pinned against it
    # by a test there.
    value = trimmed_env("MICROAGENT_API_KEY")
    if value:
        reject_controls("MICROAGENT_API_KEY", value)
        return value
    raise RuntimeError("no model provider key in the host environment: set MICROAGENT_API_KEY before running harbor")


def reject_controls(name: str, value: str) -> None:
    if any(ord(char) < 0x20 or ord(char) == 0x7F for char in value):
        raise RuntimeError(f"{name} contains a control character")


def checked_int(name: str, raw: str) -> int:
    """One whole-number value, refused here for the reason `int_env` gives. The
    value and its name are passed in, so a knob with no default of its own is
    checked by the same rules as one that has.

    Only ASCII decimal digits count: `int()` also takes underscores (`1_0`),
    a leading `+`, and non-ASCII digits, none of which the binary's parser
    (`std.fmt.parseInt`) reads, so a value accepted here on those spellings
    would be refused inside the container after an upload."""
    if not raw or not raw.isascii() or not raw.isdigit():
        raise RuntimeError(f"{name} must be a whole number, got {raw!r}")
    # Length before `int()`: a value with more digits than Python's conversion
    # limit (4300 by default) makes `int()` raise ValueError with no variable
    # named, and every knob but the agent timeout is capped far below it at
    # 20 digits. The timeout has no cap of its own, so it keeps its 20-digit
    # bound: no harbor timeout names more seconds than that, and past it the
    # refusal is this one's rather than a traceback's. Leading zeros are
    # stripped first, so `000...01` still reads as the one it spells.
    digits = raw.lstrip("0") or "0"
    if len(digits) > 20:
        raise RuntimeError(f"{name} must be a whole number, got {raw!r}")
    value = int(digits)
    if value < 1:
        raise RuntimeError(f"{name} must be at least 1, got {raw!r}")
    # All published binaries have 64-bit turns/budget/spend counts; the
    # generation ceiling is u32. Harbor's own timeout is not a binary argument.
    # The stall timeout is narrower still: the binary caps it at 600 s, since
    # each read re-arms it and a longer value lets a silent provider hold a
    # read open for the run's whole life. Refusing past 600 here keeps the
    # refusal on the host, before a container start, as the u32 bound does.
    bits = 32 if name == "MICROAGENT_MAX_TOKENS" else 64
    if name != "MICROAGENT_AGENT_TIMEOUT_SEC" and value >= 1 << bits:
        raise RuntimeError(f"{name} must be at most {(1 << bits) - 1}, got {raw!r}")
    if name == "MICROAGENT_STALL_TIMEOUT" and value > 600:
        raise RuntimeError(f"{name} must be at most 600, got {raw!r}")
    return value


def int_env(name: str, default: str) -> int:
    """A whole-number knob read from the host environment. An empty value is
    not a value, and a bad one names the variable instead of surfacing as a
    ValueError from int() with no indication of which knob it was. A knob the
    binary reads as a ceiling is refused here too, so a mistyped value stops
    the run before a container is started rather than inside one."""
    return checked_int(name, trimmed_env(name) or default)


def optional_ceiling(name: str) -> str | None:
    """A ceiling the binary reads as a number, as the string the container is
    handed, or None when the operator set none and the binary's own default
    stands.

    Checked for the reason the numeric knobs are, and by the same reader: the
    binary refuses anything that is not a whole number of at least 1, and
    refusing it there costs a container start and a binary upload before the
    reason is printed. Return decimal digits, so every spelling Python accepts
    also reaches the binary as a number it can read."""
    value = trimmed_env(name)
    if not value:
        return None
    return str(checked_int(name, value))


def max_tokens() -> str | None:
    """The generation ceiling the container is handed. Forwarded because a
    provider can refuse a request whose max_tokens exceeds what the account can
    still afford: with a low balance the default 65536 is answered with
    `402 ... you can only afford N`, and the only lever the caller has is to ask
    for less."""
    return optional_ceiling("MICROAGENT_MAX_TOKENS")


def spend_ceiling() -> str | None:
    """The token-spend ceiling the container is handed.

    Checked by the same reader the other ceilings are, so a mistyped value
    stops the run at the command line rather than after a container start and a
    binary upload. Forwarded rather than passed as a flag because the binary
    reads this one from the environment.

    A benchmark run is where this is worth setting. `--max-turns` and
    `--budget` both bound a run, but they bound it in the model's favour: a
    model that answers slowly and briefly can stay inside either one for hours
    of provider time, and a trial set is many such runs against one account.
    This is the only ceiling here counted in what the provider bills. Each
    trial gets it separately; a sweep's total is not capped."""
    return optional_ceiling("MICROAGENT_MAX_SPEND_TOKENS")


def reasoning_effort() -> str | None:
    """The provider's reasoning.effort, checked here for the reason the numeric
    knobs are: the binary refuses a level it does not have, and refusing it
    there costs a container start and an upload before the reason is printed.
    A level that is not one is named here, while the operator is looking at the
    command line rather than at a container's stderr."""
    value = trimmed_env("MICROAGENT_REASONING_EFFORT")
    if not value:
        return None
    if value not in REASONING_EFFORTS:
        raise RuntimeError(f"MICROAGENT_REASONING_EFFORT must be one of {', '.join(REASONING_EFFORTS)}, got {value!r}")
    return value


def provider_order() -> list[str] | None:
    """OpenRouter upstream providers to pin, from a comma-separated
    `MICROAGENT_PROVIDER_ORDER`. They go into the uploaded config as
    `provider_order` with `provider_fallbacks = false`, so every request is
    served by one of them rather than by whichever endpoint OpenRouter picks. A
    name holding a quote, a backslash or a control character is refused, since
    it is written inside a TOML string."""
    value = trimmed_env("MICROAGENT_PROVIDER_ORDER")
    if not value:
        return None
    names = [name.strip() for name in value.split(",")]
    for name in names:
        reject_controls("MICROAGENT_PROVIDER_ORDER", name)
        if not name or '"' in name or "\\" in name:
            raise RuntimeError(f"MICROAGENT_PROVIDER_ORDER has an empty or unquotable provider name: {value!r}")
    return names


def guard_credentials() -> bool | None:
    """`MICROAGENT_GUARD_CREDENTIALS`, `true` or `false`, written into the
    container's config as `guard_credentials`; None when unset, leaving the
    binary's default (off, as other harnesses run with their permission checks
    bypassed). Any other value stops the run here."""
    value = trimmed_env("MICROAGENT_GUARD_CREDENTIALS")
    if not value:
        return None
    if value in ("true", "false"):
        return value == "true"
    raise RuntimeError(f"MICROAGENT_GUARD_CREDENTIALS must be true or false, got {value!r}")


def bench_config() -> str:
    """The config the container runs under: the remote tool presets off, and
    the credential guard and provider pin when set. Top-level keys precede
    the tables."""
    guard = guard_credentials()
    head = "" if guard is None else f"guard_credentials = {str(guard).lower()}\n"
    names = provider_order()
    if names is not None:
        order = ", ".join(json.dumps(name) for name in names)
        head += f"provider_order = [{order}]\nprovider_fallbacks = false\n"
    return head + BENCH_CONFIG


def is_loopback(host: str) -> bool:
    """Whether a host is the local machine, as the binary decides it
    (`isLoopbackHost` in src/net.zig): a name of `localhost` or under it, or an
    address the ipaddress module calls a loopback one, so 127.0.0.0/8 and ::1
    answer the same way here as they do there.

    The `*.localhost` leg mirrors the binary's label-boundary suffix check
    (`asciiLabelSuffix`): DNS folds only ASCII letters, so a label holding a
    byte above ASCII (`Å.localhost`) is a different name from `x.localhost`
    and must not be read as loopback here either, or this adapter would pass
    a plaintext url the binary then refuses inside the container."""
    # Case-insensitive as the binary's eqlIgnoreCase reads it: `LOCALHOST`
    # and `A.LOCALHOST` are loopback there, so they are here.
    lowered = host.lower()
    if lowered == "localhost":
        return True
    if lowered.endswith(".localhost"):
        return host[: -len(".localhost")].isascii() and len(host) > len(".localhost")
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def base_url() -> str:
    """The endpoint the container is given, checked for the reason the numeric
    knobs are. The binary refuses a url it cannot parse, and a plaintext one
    that is not loopback, because the key rides in a header that host reads; a
    host that set MICROAGENT_BASE_URL to `openrouter.ai/api/v1` (no scheme) or
    to an http endpoint therefore learns about it from the container's stderr,
    after a container start and a binary upload, which is the most expensive
    place to learn it. Checked here, it stops the run at the command line."""
    value = trimmed_env("MICROAGENT_BASE_URL") or DEFAULT_BASE_URL
    reject_controls("MICROAGENT_BASE_URL", value)
    try:
        parts = urlsplit(value)
        host = parts.hostname
        # Accessing the property validates port syntax and the u16 range.
        _ = parts.port
    except ValueError:
        raise RuntimeError("MICROAGENT_BASE_URL must have a valid host and port (0 to 65535)") from None
    if not host or parts.netloc.endswith(":"):
        raise RuntimeError("MICROAGENT_BASE_URL must have a host and a valid port")
    if parts.scheme not in ("http", "https"):
        raise RuntimeError("MICROAGENT_BASE_URL must be an http or https url")
    if parts.scheme == "http" and not is_loopback((parts.hostname or "").lower()) and not cleartext_allowed():
        raise RuntimeError(
            "MICROAGENT_BASE_URL would send the api key in the clear, so it must be https, or http on loopback"
            f" (or set {CLEARTEXT_VAR}=1 for a trusted LAN endpoint)"
        )
    return value


CLEARTEXT_VAR = "MICROAGENT_ALLOW_CLEARTEXT_BASE_URL"


def cleartext_allowed() -> bool:
    """The operator's explicit opt-in to a plaintext, non-loopback base url, as
    the binary reads it: exactly `1`, so a stray export or a guessed `true`
    keeps the refusal on both sides of the container wall."""
    return trimmed_env(CLEARTEXT_VAR) == "1"


def working_budget(agent_timeout: int) -> int:
    """The agent's working time for a given hard timeout: the operator's budget
    if one is set and fits, else the timeout less the teardown room.

    One derivation, read by `validate_env` and by `run`, so the budget a run is
    checked for is the one it is given; the room itself is spelled once above.

    The room is floored at one second: a floor larger than the timeout is a
    budget the caller's timeout expires in the middle of, which is the fault
    the room exists to prevent. A timeout that leaves no room at all is refused
    by `validate_env` rather than answered with a budget of zero, so the two
    cannot disagree about which timeouts are workable.
    """
    room = max(1, agent_timeout - TEARDOWN_ROOM_S)
    asked = asked_budget()
    return room if asked is None else min(asked, room)


def asked_budget() -> int | None:
    """The budget the operator asked for, or None when none is set and the run
    gets all the working time its timeout leaves."""
    value = optional_ceiling("MICROAGENT_BUDGET_SECONDS")
    return None if value is None else int(value)


def harbor_agent_timeout(environment: BaseEnvironment) -> int | None:
    """Harbor's own deadline for this trial's agent phase, derived the way
    harbor 0.28's `Trial._compute_agent_timeout_sec` does: the agent's
    `override_timeout_sec`, else the task's `[agent] timeout_sec`, capped at
    `max_timeout_sec`, times the agent multiplier, else the job's. Harbor hands
    the agent neither number, so they are read from the trial's `config.json`
    and the `task.toml` beside the environment directory. None when either file
    or the task's timeout is missing."""
    try:
        trial = json.loads(Path(environment.trial_paths.config_path).read_text(encoding="utf-8"))
        with (Path(environment.environment_dir).parent / "task.toml").open("rb") as f:
            task = tomllib.load(f)
    except (AttributeError, OSError, ValueError):
        return None
    agent = trial.get("agent") or {}
    base = agent.get("override_timeout_sec") or (task.get("agent") or {}).get("timeout_sec")
    if not base:
        return None
    multiplier = trial.get("agent_timeout_multiplier")
    if multiplier is None:
        multiplier = trial.get("timeout_multiplier", 1.0)
    return int(min(base, agent.get("max_timeout_sec") or math.inf) * multiplier)


def validate_env() -> None:
    """Every knob the binary is handed, read once so a bad one stops the run
    before anything is uploaded or started.

    `run` reads these again, so this is not a second source of truth: it is the
    same readers, called where the failure is cheap. The adapter's own README
    promises a mistyped ceiling or reasoning level stops the run "before the
    container starts", and `setup` is what brings the container up and uploads
    the binary into it, so a value checked only in `run` has already paid for a
    container start and an upload before the reason is printed.

    The provider key is read here too, and it is the one knob `run` alone used
    to ask for: a host with no key in the environment at all brought the
    container up, uploaded the binary, and then raised out of the `env` dict it
    was building, so the one value with no default of its own was reported in
    the one place where every other unusable value is not.
    """
    api_key()
    int_env("MICROAGENT_MAX_TURNS", DEFAULT_MAX_TURNS)
    asked_budget()
    agent_timeout = int_env("MICROAGENT_AGENT_TIMEOUT_SEC", DEFAULT_AGENT_TIMEOUT_SEC)
    # A timeout that does not exceed the room has no working time to give: the
    # run would start, be killed inside its first turn, and be recorded as an
    # exception rather than scored on the tree it left. Refused here, where the
    # reason is printed at the command line rather than from a job log nobody is
    # watching.
    if agent_timeout <= TEARDOWN_ROOM_S:
        raise RuntimeError(
            f"MICROAGENT_AGENT_TIMEOUT_SEC={agent_timeout} leaves no working time inside it: the "
            f"binary needs {TEARDOWN_ROOM_S}s after the budget to exit, so the timeout must be more "
            f"than {TEARDOWN_ROOM_S}"
        )
    reasoning_effort()
    provider_order()
    guard_credentials()
    max_tokens()
    spend_ceiling()
    base_url()
    stall_timeout()


def stall_timeout() -> str | None:
    """The response-socket stall timeout, in whole seconds, the container is
    handed. A provider that is merely slow hits the 120 s default (NVIDIA NIM
    took over two minutes to a first token on a large prompt), and the timeout
    is the caller's to raise, so it has to reach the container.
    """
    return optional_ceiling("MICROAGENT_STALL_TIMEOUT")


def normalize_model(model_name: str | None) -> str:
    """harbor model names carry a provider prefix ('openrouter/x/y'); microagent
    speaks to whatever base URL it is given, so the prefix is dropped.

    A bare prefix (`openrouter/`) strips to an empty model, which the binary
    would only refuse inside the container after an upload and a container
    start, so it is refused here instead: no model was named. The prefix is
    matched case-insensitively, as harbor writes provider names lowercased
    but a hand-passed `-m OpenRouter/x` should not reach the provider as a
    literal model id either."""
    if not model_name:
        return "deepseek/deepseek-v4-flash"
    lowered = model_name.lower()
    for prefix in ("openrouter/", "openai/"):
        if lowered.startswith(prefix):
            stripped = model_name[len(prefix) :]
            if not stripped:
                raise RuntimeError(f"model name {model_name!r} names no model after its provider prefix")
            return stripped
    return model_name


def write_atomic(path: Path, text: str, mode: int = 0o600, aborted: threading.Event | None = None) -> None:
    """`text` at `path`, via a unique sibling staging file renamed into place.

    Never an in-place O_TRUNC write: two concurrent writers each keep their
    own offset, so a later truncate cannot splice one writer's tail onto
    the other's head, and a reader (the upload awaited after the config
    write in `setup`) never sees a torn file. The rename is atomic.
    Blocking (write + fsync), so async callers run it via
    `asyncio.to_thread`; `write_log` does that for its own writes.

    The staging file is synced before the rename and its directory after
    it, the order `net.writeFileAtomic` uses in the Zig writer this mirrors:
    without the first, a power loss after the rename leaves the name in
    place over bytes the disk never took, and without the second it can
    lose the name itself. A directory that cannot be opened or synced
    (Windows has no fsyncable directory handle) is skipped rather than
    failing a write whose bytes are already durable.
    """
    fd, staging = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.fchmod(handle.fileno(), mode)
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        # Cancelled while staging: drop the staging file rather than renaming
        # stale text over a newer write.
        if aborted is not None and aborted.is_set():
            with suppress(OSError):
                Path(staging).unlink()
            return
        Path(staging).replace(path)
        try:
            dir_fd = os.open(path.parent, os.O_RDONLY)
        except OSError:
            pass
        else:
            try:
                os.fsync(dir_fd)
            except OSError:
                pass
            finally:
                os.close(dir_fd)
    except BaseException:
        with suppress(OSError):
            Path(staging).unlink()
        raise


# One lock per destination path, so concurrent `write_log` calls to the same
# file serialize their atomic renames in call order, while writes to different
# files (other trials, other logs) still run in parallel on the worker pool.
# `asyncio.to_thread` cannot cancel a thread already running: a cancelled
# write would otherwise keep going past its cancelled awaiter and rename its
# stale text over a newer write that landed after the cancellation, so the
# cancelled transcript silently replaced the one the run actually finished
# with. Serializing on the destination closes that: the stale thread blocks
# until the newer write has renamed, and `_write_log_sync` then sees its abort
# event set and drops its staging file instead of renaming. The registry is
# itself locked; an entry is dropped when its last holder releases, so the
# map does not grow with every path a long job ever wrote. Bounded by the
# number of paths with a write in flight, never by history.
_LOG_WRITE_LOCKS: dict[Path, threading.Lock] = {}
_LOG_WRITE_REFS: dict[Path, int] = {}
_LOG_WRITE_LOCKS_GUARD = threading.Lock()


@contextmanager
def _log_write_gate(path: Path) -> Iterator[threading.Lock]:
    # Resolved unconditionally, not only when absolute: a relative spelling
    # (`logs/x`, `./logs/x`, through a symlinked directory) and the absolute
    # spelling of that same file are one destination, and keying the lock on
    # the spelling gave them two locks -- the cancelled thread on one
    # spelling renamed its stale text over the newer write on the other,
    # which is the clobber this gate exists to prevent.
    key = path.resolve()
    # One shared lock per path, claimed under the guard and held until the
    # refcount drops to zero. A fresh lock per writer (the shape this
    # replaced) excluded nobody: each writer acquired its own lock, so two
    # same-path writers staged and renamed concurrently and a cancelled
    # thread could land its stale text after the newer write. The refcount
    # is taken before acquiring, so an entry is never deleted (and its lock
    # never replaced) while a writer is queued on it.
    with _LOG_WRITE_LOCKS_GUARD:
        lock = _LOG_WRITE_LOCKS.get(key)
        if lock is None:
            lock = threading.Lock()
            _LOG_WRITE_LOCKS[key] = lock
            _LOG_WRITE_REFS[key] = 0
        _LOG_WRITE_REFS[key] += 1
    lock.acquire()
    try:
        yield lock
    finally:
        lock.release()
        with _LOG_WRITE_LOCKS_GUARD:
            _LOG_WRITE_REFS[key] -= 1
            if _LOG_WRITE_REFS[key] == 0:
                del _LOG_WRITE_REFS[key]
                del _LOG_WRITE_LOCKS[key]


def _write_log_sync(path: Path, text: str, aborted: threading.Event | None = None) -> None:
    with _log_write_gate(path):
        if aborted is not None and aborted.is_set():
            return
        path.parent.mkdir(parents=True, exist_ok=True)
        # A cancellation that landed while this thread waited for the gate (or
        # while it was staging) sets `aborted`; refusing to rename then is what
        # stops a stale write clobbering the newer one that superseded it.
        write_atomic(path, text, aborted=aborted)


class Microagent(BaseAgent):
    """microagent as a harbor agent: uploaded, run once, output kept."""

    # Set by setup, read by run. Declared here so the attribute has one type and
    # run does not reach for it through getattr, which returns the default and
    # reports no bundle when setup has not run instead of when none was found.
    _ca_uploaded: bool = False

    @staticmethod
    def name() -> str:
        return "microagent"

    def version(self) -> str | None:
        return trimmed_env("MICROAGENT_VERSION")

    async def _check_host_binary_mode(self, source: Path) -> None:
        try:
            host_version = await asyncio.to_thread(
                subprocess.run,
                [str(source), "--version"],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
        except OSError as exc:
            if exc.errno != errno.ENOEXEC:
                raise RuntimeError(f"microagent binary at {source} did not run on the host: {exc}") from exc
            self.logger.info(
                "microagent binary at %s is for another architecture; mode checked in the container", source
            )
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError(f"microagent binary at {source} did not run on the host: {exc}") from exc
        else:
            check_shipped_mode(source, host_version.stdout)

    async def setup(self, environment: BaseEnvironment) -> None:
        # The knobs are checked before the binary is looked for, so a mistyped
        # one is reported as the mistyped one rather than as a missing binary on
        # a host that has both problems.
        validate_env()
        source = binary_path()
        if not source.is_file():
            # `make musl` first, and the raw `zig build` second: the build alone
            # leaves the binary at zig-out/bin/microagent, not at the name
            # binary_path() looks for, so naming it first sent whoever read the
            # message back to the same error they had already been given.
            raise RuntimeError(
                f"microagent binary not found at {source}; build it with `make musl` "
                f"(which runs `zig build -Dtarget={HOST_ARCH}-linux-musl "
                "-Doptimize=ReleaseSmall` and copies it here), "
                "or set MICROAGENT_BINARY"
            )
        # The mode is checked on the host, before the upload, and again on
        # the container's own --version line below: a binary that runs on
        # the host in ReleaseSmall is the file uploaded, but only the
        # container line proves the file that scored ran in that mode;
        # logging it without checking scored a Debug binary that merely
        # ran there as the shipped mode's figure.
        # A binary for another architecture (an x86_64 one uploaded from an
        # arm64 Mac into amd64 task images) cannot run here at all: ENOEXEC
        # skips the host check, and the container line below still refuses
        # anything but the shipped mode.
        await self._check_host_binary_mode(source)
        await environment.upload_file(source_path=source, target_path=REMOTE_PATH)
        config = self.logs_dir / "microagent-config.toml"
        # Off the event loop: Harbor runs trials concurrently (`-n`), and a
        # synchronous fsync here would stall every other trial's task.
        await asyncio.to_thread(write_atomic, config, bench_config())
        await environment.upload_file(source_path=config, target_path=REMOTE_CONFIG_PATH)
        bundle = host_ca_bundle()
        self._ca_uploaded = False
        # One container exec: the CA-bundle check and the binary chmod/--version
        # used to be two sequential `environment.exec` round trips (each a
        # docker exec + container process spawn) per trial, although the
        # chmod/version could only run once the bundle verdict was known in
        # the no-bundle branch. The bundle check is folded into that same
        # shell command, after the version line, and reported here from its
        # output: `test -s` then `wc -c` prints the byte count on success.
        # The failure the bundle leg met is carried separately so a missing
        # bundle still logs its warning and the run continues on the
        # container's own trust store, exactly as the two-exec form did.
        ca_check = ""
        if bundle is not None:
            # A verified copy rather than a link: docker cp would land the host
            # symlink itself, and the container would have a dangling path where
            # a PEM should be. The upload lands under /usr/local/bin, which a
            # minimal image has, so no directory has to be created first.
            await environment.upload_file(source_path=bundle, target_path=REMOTE_CA_PATH)
            ca_check = f"test -s {REMOTE_CA_PATH} && wc -c < {REMOTE_CA_PATH}"
        else:
            # Named, because the failure it leads to is a TLS error inside a
            # container nobody can reach the filesystem of: a host whose trust
            # store is not at any of the probed paths uploads nothing, and a
            # bare image has none of its own, so the first request dies as
            # TlsInitializationFailed with nothing in the log to connect it to
            # the host that had no bundle to give.
            self.logger.warning(
                "no ca bundle on the host (%s); the container keeps its own trust store, "
                "and a bare image has none. Set MICROAGENT_CA_BUNDLE to the PEM to upload.",
                ", ".join(HOST_CA_CANDIDATES),
            )
        bundle_probe = f" && {{ {ca_check} || echo CA_BUNDLE_MISSING; }}" if ca_check else ""
        result = await environment.exec(
            command=f"chmod +x {REMOTE_PATH} && {REMOTE_PATH} --version{bundle_probe}",
            timeout_sec=120,
        )
        if result.return_code != 0:
            raise RuntimeError(f"microagent did not run in the container: {result.stdout or ''}{result.stderr or ''}")
        version_line = (result.stdout or "").strip().splitlines()
        self.logger.info("microagent ready: %s", version_line[0] if version_line else "")
        # Checked, not only logged: the first line is the container binary's
        # own --version (the CA probe's count, when present, follows it),
        # so a Debug or garbled line refuses here exactly as the host line
        # refuses above, before any trial runs against a build whose
        # figures must not read as ReleaseSmall.
        check_shipped_mode(Path(REMOTE_PATH), version_line[0] if version_line else "")
        if bundle is not None:
            # The probe ran after `&& --version`, so its line follows the
            # version line in stdout. A missing bundle is not the same as no
            # bundle: the run continues on the container's own trust store,
            # and a bare image has none, so the first request dies as
            # TlsInitializationFailed with nothing in the log to connect it
            # to this. The message says what was dropped and why, and is a
            # warning because the one branch that could be made loud by
            # raising would cost the trial the work the tree already holds.
            probe_line = version_line[-1].strip() if version_line else ""
            if probe_line == "CA_BUNDLE_MISSING":
                self.logger.warning(
                    "ca bundle %s did not land at %s (%s); the container keeps its own "
                    "trust store, and a bare image has none. Set MICROAGENT_CA_BUNDLE to "
                    "a PEM this host can read.",
                    bundle,
                    REMOTE_CA_PATH,
                    (result.stderr or "").strip() or f"exit {result.return_code}",
                )
            else:
                self._ca_uploaded = True
                self.logger.info(
                    "ca bundle %s -> %s (%s bytes reported)",
                    bundle,
                    REMOTE_CA_PATH,
                    probe_line,
                )

    def add_optional_env(self, env: dict[str, str]) -> None:
        """The knobs the operator set, added to the container's environment.

        A knob nobody set is left out rather than exported empty, because an
        empty value is not a value to the binary and a variable it reads as a
        ceiling refuses rather than falling back to its own default. Each is
        read through the same reader `validate_env` checked, so the value
        refused at the command line is the one this run is given.

        Its own method because `run` reads five of these and the branches
        belong to the environment rather than to the run: past the complexity
        ceiling the checker applies, the last one added here would have had to
        be left out to keep the run readable, and the knob it left out is a
        ceiling on what the provider bills."""
        if self._ca_uploaded:
            env["MICROAGENT_CA_BUNDLE"] = REMOTE_CA_PATH
        if reasoning := reasoning_effort():
            env["MICROAGENT_REASONING_EFFORT"] = reasoning
        if token_ceiling := max_tokens():
            env["MICROAGENT_MAX_TOKENS"] = token_ceiling
        if spend := spend_ceiling():
            env["MICROAGENT_MAX_SPEND_TOKENS"] = spend
        if stall := stall_timeout():
            env["MICROAGENT_STALL_TIMEOUT"] = stall

    async def read_back(self, environment: BaseEnvironment) -> tuple[str, str]:
        """The stdout and stderr a stopped run wrote so far, from their files in
        the container, in one exec; both empty when they cannot be read in time."""
        try:
            result = await environment.exec(
                command=f"cat {REMOTE_STDOUT_PATH}; cat {REMOTE_STDERR_PATH} >&2", timeout_sec=READBACK_TIMEOUT_S
            )
        except RuntimeError as error:
            self.logger.warning("the stopped run's output could not be read back: %s", error)
            return "", ""
        return result.stdout or "", result.stderr or ""

    async def write_log(self, path: Path, text: str) -> None:
        """One of the run's own logs, written without letting the write end a run.

        The transcript is a record of what happened, and the tree it describes is
        what the verifier scores. A `write_text` that raised took that second
        thing with it: a full disk, a quota, or a logs directory harbor had not
        yet created turned a run whose work was on disk into a recorded exception
        and a zero, which is the one outcome both the timeout branch and the
        exit-3 branch below exist to avoid. So the failure is said on the host,
        where an operator is looking, and the run carries on to be scored.

        The parent is created here rather than left to exist, because a logs
        directory that is not there is the ordinary way this fails on a fresh
        harbor version, and the run that would have recorded it is the one that
        has to keep going.

        The mode is 0o600 because the transcript is the run's whole account of
        the tree it was pointed at: the model's answer, every tool result, and
        whatever the task's files happened to hold. `write_text` opens with
        0o666 less the umask, so on the 0o022 a host carries the logs land
        readable by every account on a shared benchmark machine, and harbor
        collects logs per trial for whoever reads the job directory afterwards.
        """
        # Both the mkdir and the write+fsync block; run them in a worker
        # thread so a full transcript does not stall the event loop shared
        # by the other concurrent trials. Same-path writes serialize on a
        # per-path gate inside the worker, so a cancellation here (which
        # cannot stop a thread already running) sets `aborted` and the
        # orphaned thread drops its staging file instead of renaming stale
        # text over the newer write that follows it.
        aborted = threading.Event()
        try:
            await asyncio.to_thread(_write_log_sync, path, text, aborted)
        except asyncio.CancelledError:
            aborted.set()
            raise
        except OSError as error:
            self.logger.warning("could not write %s (%s)", path, error)

    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        model = normalize_model(self.model_name)
        # The budget and the level are both read by the binary, so both are
        # checked here rather than handed over as strings the container refuses
        # after an upload and a container start. The budget is the agent's
        # working time, so it is as large as the caller's timeout allows, less
        # room for the binary to exit: a budget equal to the timeout is a run
        # killed mid-turn, and one far below it is working time thrown away.
        # `working_budget` is the derivation `validate_env` checked, so the
        # budget refused at the command line is the one this run is given.
        # Refused here too, not clamped: a timeout at or under the teardown
        # room leaves no working time to clamp to, and `max(1, ...)` would
        # hand the binary a one-second budget inside a run nobody chose
        # rather than naming the timeout that cannot hold one.
        # Without an operator timeout the run takes harbor's own deadline for
        # the task, the one every other harness runs under: a fixed default
        # cut 15 minute to 8 hour tasks to a 600 s budget.
        trial_timeout = None if trimmed_env("MICROAGENT_AGENT_TIMEOUT_SEC") else harbor_agent_timeout(environment)
        if trial_timeout is None:
            agent_timeout = int_env("MICROAGENT_AGENT_TIMEOUT_SEC", DEFAULT_AGENT_TIMEOUT_SEC)
        else:
            agent_timeout = trial_timeout
            self.logger.info("agent timeout %ss from the trial's task timeout", agent_timeout)
        if agent_timeout <= TEARDOWN_ROOM_S:
            raise RuntimeError(
                f"MICROAGENT_AGENT_TIMEOUT_SEC={agent_timeout} leaves no working time after the "
                f"{TEARDOWN_ROOM_S}s teardown room: raise the timeout above {TEARDOWN_ROOM_S}s"
            )
        working = working_budget(agent_timeout)
        asked_for = asked_budget()
        budget = str(working)
        # The cap is in this directory's README, but a benchmark is read from
        # the job log and a budget the operator set and did not get is a run
        # scored under working time nobody chose. Named here, once, with both
        # numbers, so the log says which knob was cut and to what.
        if asked_for is not None and working < asked_for:
            self.logger.warning(
                "MICROAGENT_BUDGET_SECONDS=%d exceeds the working time the %ds agent timeout "
                "leaves after the %ds teardown room: running with %ss",
                asked_for,
                agent_timeout,
                TEARDOWN_ROOM_S,
                budget,
            )
        binary_command = " ".join(
            shlex.quote(part)
            for part in (
                REMOTE_PATH,
                "--model",
                model,
                "--budget",
                budget,
                "--max-turns",
                str(int_env("MICROAGENT_MAX_TURNS", DEFAULT_MAX_TURNS)),
                "--",
                instruction,
            )
        )
        command = (
            f"{binary_command} >{REMOTE_STDOUT_PATH} 2>{REMOTE_STDERR_PATH}; rc=$?; "
            f"cat {REMOTE_STDOUT_PATH}; cat {REMOTE_STDERR_PATH} >&2; exit $rc"
        )
        env = {
            "MICROAGENT_API_KEY": api_key(),
            "MICROAGENT_BASE_URL": base_url(),
            "MICROAGENT_CONFIG": REMOTE_CONFIG_PATH,
        }
        if cleartext_allowed():
            env[CLEARTEXT_VAR] = "1"
        self.add_optional_env(env)

        started = self.logs_dir / "microagent-stdout.txt"
        try:
            result = await environment.exec(
                command=command,
                env=env,
                timeout_sec=agent_timeout - EXEC_EARLY_S,
            )
        except RuntimeError as error:
            # A timeout is the caller's budget ending, not a broken agent: the
            # tree the agent already changed is what the verifier scores, and
            # raising here records the trial as an exception and scores the
            # work as nothing. Hand over to verification with the tree as it
            # stands.
            if "timed out" not in str(error).lower():
                raise
            self.logger.warning("microagent hit the %ss agent timeout; scoring the tree as it stands", agent_timeout)
            # The timeout still spent tokens, so they are reported rather
            # than left unset: harbor records no tokens for a context that
            # never got them, and the job summary then reads a run that
            # burned its whole budget as a free one. harbor's exec drops the
            # output of a command it timed out, so the partial stdout and stderr
            # are read back from their files, inside the EXEC_EARLY_S before harbor's own
            # deadline; one that cannot be read leaves the counters absent as
            # the record that none were recovered. Published before the log
            # writes below suspend: a cancellation landing in them (harbor
            # ending the trial on its own deadline) must not take the counters
            # with it, since harbor reads the context after the task unwinds.
            partial, partial_err = await self.read_back(environment)
            usage = last_usage(partial)
            context.n_input_tokens = usage.get("prompt_tokens")
            context.n_cache_tokens = usage.get("cached_tokens")
            context.n_output_tokens = usage.get("completion_tokens")
            context.metadata = {"agent": "microagent", "model": model, "return_code": "timeout"}
            await self.write_log(self.logs_dir / "microagent-timeout.txt", str(error))
            await self.write_log(started, partial)
            await self.write_log(self.logs_dir / "microagent-stderr.txt", partial_err)
            return
        # The counters are published before either log write suspends, for
        # the same reason as the timeout branch: the values come from the
        # finished result already in hand, and harbor reads them after this
        # task ends however it ends. A cancellation in a log write then
        # loses the log, never the accounting.
        usage = last_usage(result.stdout or "")
        context.n_input_tokens = usage.get("prompt_tokens")
        context.n_cache_tokens = usage.get("cached_tokens")
        context.n_output_tokens = usage.get("completion_tokens")
        context.metadata = {"agent": "microagent", "model": model, "return_code": result.return_code}
        # UTF-8 named rather than left to the locale: a host running under
        # LANG=C or a legacy code page raises on a non-ASCII byte, and the run's
        # own transcript is the one log that must always land.
        await self.write_log(started, result.stdout or "")
        await self.write_log(self.logs_dir / "microagent-stderr.txt", result.stderr or "")
        self.logger.info(
            "microagent exit=%s tokens in/out=%s/%s log=%s",
            result.return_code,
            context.n_input_tokens,
            context.n_output_tokens,
            started,
        )
        # Exit 3 is the agent saying "I stopped at a ceiling with the answer
        # unfinished" — a budget, a turn limit, or a provider response that
        # carried no text and no tool call. The tree it changed is still there
        # and is exactly what the verifier scores, so raising here would turn a
        # partial fix into a recorded exception and a zero. Exit 1 and 2 mean
        # the run failed or was invoked wrongly, which the verifier cannot fix.
        if result.return_code == INCOMPLETE_EXIT_CODE:
            self.logger.warning(
                "microagent stopped incomplete (exit %s); scoring the tree as it stands",
                result.return_code,
            )
            return
        if result.return_code != 0:
            raise RuntimeError(f"microagent exited {result.return_code}: {(result.stderr or '')[-2000:]}")


def last_usage(stdout: str) -> dict[str, int]:
    """microagent prints one cumulative usage JSON line per model response.

    Walked backwards from the end with `rfind` rather than split into a list
    of every line first: `stdout` is the whole transcript of a run (the
    model's words and every tool result), and the usage line sought is the
    last one the binary printed, so splitting the transcript copies every
    line to find the one at its end. A usage line is one line; the scan
    still walks line by line from the end, so an earlier usage line is
    found exactly as before when the last line is not one."""
    end = len(stdout)
    while end > 0:
        start = stdout.rfind("\n", 0, end)
        raw = stdout[start + 1 : end] if start >= 0 else stdout[:end]
        end = max(start, 0)
        line = raw.strip()
        if line.startswith('{"type":"usage"'):
            try:
                usage = json.loads(line).get("usage")
            except json.JSONDecodeError:
                # A torn final line, or model text that merely starts with
                # the marker, ends nothing: stdout carries the model's own
                # words too, so an earlier response's counters still stand.
                # Only a usage record that parsed decides the walk.
                continue
            # A JSON value narrowed here rather than at the call site: `usage` is
            # a count map the binary prints, but it is parsed, so it is a list or
            # a string as far as the type system knows, and the caller's
            # `.get` would raise on either. One check at the boundary beats two
            # call sites guessing. A record without a usage object is passed
            # over for the same reason a malformed line is.
            if not isinstance(usage, dict):
                continue
            # A count is a non-negative integer: `bool` is an `int` to
            # `isinstance`, so `true` read as one token, and a negative value
            # read as a count below nothing. Both are dropped, as a float
            # already was, rather than handed to harbor as token totals. A
            # usage object holding no valid count. The binary prints one
            # cumulative usage line per response and never an empty one, so
            # a parsed usage object is the last line, not a gap to walk past:
            # returning an earlier response's larger counters would credit
            # this run with tokens it did not spend. Only an absent usage
            # object or a torn line continues the walk.
            return {
                key: value
                for key, value in usage.items()
                if isinstance(value, int) and not isinstance(value, bool) and value >= 0
            }
    return {}
