"""Generate per-tool, concurrent-all, and core-engine SVG charts and Markdown docs.

Reads the 12-scale (1 -> 100B, 10x steps) sweep logs:
  - /tmp/sweep-tool-<tool>.txt  for all 28 built-in tools
  - /tmp/res_<kernel>.txt       for the 6 core engine kernels
  - /tmp/sweep-concurrent-*.txt for the all-28-tools concurrent sweep (optional)

Outputs:
  - docs/charts/tools/<tool>.svg      (28 per-tool two-panel charts)
  - docs/charts/tools/concurrent-all.svg (all-28-tools concurrent chart)
  - docs/charts/tools/core-100b.svg   (6-kernel core engine summary chart)
  - docs/benchmarks/<tool>.md         (28 per-tool markdown subfiles)
  - docs/benchmarks/concurrent-all.md (all-28-tools concurrent markdown subfile)
  - docs/benchmarks/core.md           (6 core engine kernels markdown subfile)
  - docs/benchmarks/README.md         (index table linking all subfiles & charts)
"""

from __future__ import annotations

import argparse
import html
import math
import pathlib
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
CHARTS_DIR = REPO_ROOT / "docs" / "charts" / "tools"
DOCS_DIR = REPO_ROOT / "docs" / "benchmarks"

SCALES = [
    ("1", 1),
    ("10", 10),
    ("100", 100),
    ("1K", 1_000),
    ("10K", 10_000),
    ("100K", 100_000),
    ("1M", 1_000_000),
    ("10M", 10_000_000),
    ("100M", 100_000_000),
    ("1B", 1_000_000_000),
    ("10B", 10_000_000_000),
    ("100B", 100_000_000_000),
]
SCALE_BYTES = dict(SCALES)

TOOL_META: list[tuple[str, str, str, str]] = [
    (
        "read",
        "#58a6ff",
        "tool.benchReadScan",
        "SIMD-accelerated newline and line-offset scanning across chunked 1 MiB source buffers.",
    ),
    (
        "write",
        "#3fb950",
        "tool.benchWriteCheck + streaming write",
        "Credential/path-safety validation paired with 1 MiB chunked streaming writes to /dev/null.",
    ),
    (
        "edit",
        "#d2a8ff",
        "tool.benchEdit",
        "Single-hunk exact substring search-and-replace over 1 MiB chunks with arena reuse.",
    ),
    (
        "multi_edit",
        "#a371f7",
        "tool.benchEdit (4-hunk batch)",
        "Four sequential hunk replacements per 1 MiB chunk matching multi_edit batch semantics.",
    ),
    (
        "todo",
        "#d29922",
        "tool.benchTodo",
        "JSON todo-list parsing, status validation, and formatted rendering across ~4 KiB payloads.",
    ),
    (
        "search",
        "#39c5cf",
        "tool.benchWriteCheck + tool.benchFirstLines",
        "Credential path guard plus 200-line output capping across 1 MiB search result chunks.",
    ),
    (
        "ast",
        "#79c0ff",
        "tool.benchWriteCheck + tool.benchCaptureResult",
        "Credential path guard plus bounded AST capture-result truncation across 1 MiB chunks.",
    ),
    (
        "git",
        "#f78166",
        "tool.benchGitBlame",
        "Git blame output redaction and 200-line capping across 1 MiB blame chunks.",
    ),
    (
        "bash",
        "#ff7b72",
        "tool.benchBashScan",
        "Shell command-safety scanner (credential + deny-list matcher) across 4 KiB command buffers.",
    ),
    (
        "outline",
        "#56d364",
        "outline.extractOutline",
        (
            "SIMD-accelerated single-pass Zig symbol outline extraction (cap 60 symbols/chunk) across "
            "16 KiB source buffers."
        ),
    ),
    (
        "fetch",
        "#ffa657",
        "fetch.isBlockedHost + fetch.stripHtmlToText",
        (
            "SSRF host guard paired with SIMD single-pass HTML-to-text tag/script/entity stripping "
            "across 64 KiB HTML chunks."
        ),
    ),
    (
        "image",
        "#f778ba",
        "image.sniffMime + image.encodeDataUri",
        "Magic-byte MIME sniffing paired with base64 data-URI encoding across 64 KiB PNG chunks.",
    ),
    (
        "subagent",
        "#a5d6ff",
        "subagent.parseDepth + subagent.formatSubagentResult",
        "Recursion depth-guard parsing paired with UTF-8-safe bounded subagent result formatting across 32 KiB chunks.",
    ),
    (
        "lsp",
        "#e3b341",
        "lsp.parseFrameHeader + lsp.formatPublishDiagnostics",
        "LSP Content-Length framing parser paired with SIMD publishDiagnostics JSON formatting across ~4 KiB frames.",
    ),
    (
        "glob",
        "#7ee787",
        "glob.matchGlob",
        "Optimized fast-path recursive ** glob pattern matching across 64 KiB workspace path lists.",
    ),
    (
        "tree",
        "#79c0ff",
        "tree.formatTreeEntry",
        "Zero-intermediate-allocation ASCII directory tree entry formatting across 64 KiB output chunks.",
    ),
    (
        "read_many",
        "#58a6ff",
        "read_many.sliceLines",
        "SIMD-accelerated single-pass 1-based line-range slicing across 1 MiB source buffers.",
    ),
    (
        "diff",
        "#d2a8ff",
        "diff.unifiedDiff",
        "Byte-level prefix/suffix trimming paired with Myers shortest-edit-script unified diff across ~14 KiB files.",
    ),
    (
        "apply_patch",
        "#a371f7",
        "patch.parseUnifiedDiff + patch.applyFilePatch",
        "Unified diff hunk parser paired with in-memory file patch application across ~14 KiB files.",
    ),
    (
        "json_edit",
        "#ffa657",
        "json_edit.editJson",
        "RFC 6901 JSON Pointer parse, mutation, and serialization across ~2.5 KiB notebook payloads.",
    ),
    (
        "memory",
        "#3fb950",
        "memory.isValidKey + memory.looksLikeSecret",
        "Memory key validation paired with SIMD secret-pattern scanning across 16 KiB note buffers.",
    ),
    (
        "bg_process",
        "#39c5cf",
        "bg_process.RingBuf (append + readTail)",
        "Bounded 32 KiB circular RingBuf append with wraparound paired with 4 KiB tail reads.",
    ),
    (
        "file_ops",
        "#7ee787",
        "file_ops.validatePath",
        (
            "Zero-allocation path safety validation (rejecting root, NUL, and traversal) across 64 "
            "KiB workspace path lists."
        ),
    ),
    (
        "stat",
        "#58a6ff",
        "stat.countLines (16B SIMD) + stat.formatStat",
        "16-byte SIMD newline counting paired with compact metadata formatting across 1 MiB source buffers.",
    ),
    (
        "find_symbol",
        "#56d364",
        "find_symbol.findInContent",
        "Single-pass symbol outline extraction and query matching across 16 KiB Zig source buffers.",
    ),
    (
        "think",
        "#d2a8ff",
        "think.validateThought",
        "Zero-allocation UTF-8 and bounded-length thought validation across 16 KiB reasoning buffers.",
    ),
    (
        "http",
        "#ffa657",
        "http_tool.isAllowedUrl + validateHeader + formatResponse",
        "SSRF URL guard, header validation, and HTTP response formatting across 32 KiB payloads.",
    ),
    (
        "ask_user",
        "#f778ba",
        "ask_user.formatPrompt + ask_user.resolveAnswer",
        "Interactive choice-list prompt rendering paired with 1-based answer resolution across 4 KiB prompts.",
    ),
]

CORE_META: list[tuple[str, str, str, str]] = [
    (
        "compact",
        "#3fb950",
        "conversation.ToolIndex.compact",
        "Conversation history tool-result compaction across 1 -> 100B bytes.",
    ),
    (
        "terminal_safe",
        "#58a6ff",
        "chat.terminalSafe",
        "SIMD terminal-escape sanitization for raw output streams.",
    ),
    (
        "write_json_content",
        "#39c5cf",
        "chat.writeJsonContent",
        "SIMD JSON string escaping and chunked writer for LLM request payloads.",
    ),
    (
        "terminal_safe_answer",
        "#d2a8ff",
        "chat.terminalSafeAnswer",
        "SIMD terminal-escape sanitization for streaming assistant answers.",
    ),
    (
        "sse_content",
        "#d29922",
        "stream.applyFrame (49 B content frame)",
        "SSE JSON delta frame parser for streaming text content tokens.",
    ),
    (
        "sse_tool_args",
        "#f78166",
        "stream.applyFrame (120 B tool-arg frame)",
        "SSE JSON delta frame parser for streaming tool-call argument chunks.",
    ),
]


@dataclass
class SweepRow:
    name: str
    scale: str
    bytes_count: int
    elapsed_ms: float
    gbps: float
    vmhwm_kb: int
    frames_per_sec: str = "-"


def parse_tool_log(path: pathlib.Path) -> list[SweepRow]:
    rows: list[SweepRow] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or "|" not in line or line.startswith(("tool ", "-")):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) != 5:
            continue
        name, scale, ms_s, gbps_s, kb_s = parts
        rows.append(
            SweepRow(
                name=name,
                scale=scale,
                bytes_count=SCALE_BYTES[scale],
                elapsed_ms=float(ms_s),
                gbps=float(gbps_s),
                vmhwm_kb=int(kb_s),
            )
        )
    if len(rows) < 10:
        raise ValueError(f"{path}: expected at least 10 rows, got {len(rows)}")
    return rows


def parse_core_log(path: pathlib.Path) -> list[SweepRow]:
    rows: list[SweepRow] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or "|" not in line or line.startswith(("kernel ", "-")):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) != 6:
            continue
        name, scale, ms_s, gbps_s, fps_s, kb_s = parts
        rows.append(
            SweepRow(
                name=name,
                scale=scale,
                bytes_count=SCALE_BYTES[scale],
                elapsed_ms=float(ms_s),
                gbps=float(gbps_s),
                vmhwm_kb=int(kb_s),
                frames_per_sec=fps_s,
            )
        )
    if len(rows) != 12:
        raise ValueError(f"{path}: expected 12 rows, got {len(rows)}")
    return rows


def fmt_elapsed(ms: float) -> str:
    if ms >= 1000.0:
        return f"{ms / 1000.0:.2f} s"
    if ms >= 10.0:
        return f"{ms:.1f} ms"
    if ms >= 1.0:
        return f"{ms:.2f} ms"
    if ms >= 0.01:
        return f"{ms:.3f} ms"
    return f"{ms * 1000.0:.1f} us"


def fmt_gbps(val: float) -> str:
    if val >= 100.0:
        return f"{val:.1f} GB/s"
    return f"{val:.2f} GB/s"


def fmt_gbps_short(val: float) -> str:
    if val >= 100.0:
        return f"{val:.0f}"
    if val >= 10.0:
        return f"{val:.1f}"
    return f"{val:.2f}"


def fmt_mb(kb: int) -> str:
    return f"{kb / 1000.0:.2f} MB"


def nice_axis_max(value: float, ticks: int = 4) -> tuple[float, list[float]]:
    if value <= 0:
        return 1.0, [0.0, 0.25, 0.5, 0.75, 1.0]
    raw_step = value / ticks
    exp = math.floor(math.log10(raw_step))
    mag = 10.0**exp
    norm = raw_step / mag
    if norm <= 1.0:
        step = 1.0 * mag
    elif norm <= 1.5:
        step = 1.5 * mag
    elif norm <= 2.0:
        step = 2.0 * mag
    elif norm <= 2.5:
        step = 2.5 * mag
    elif norm <= 5.0:
        step = 5.0 * mag
    else:
        step = 10.0 * mag
    top = step * ticks
    while top < value * 1.08:
        top += step
        ticks += 1
    if ticks > 5:
        # Step up to keep 4-5 clean ticks
        return nice_axis_max(value * 1.12, 4)
    return top, [step * i for i in range(ticks + 1)]


def fmt_tick(val: float) -> str:
    if val == 0:
        return "0"
    if val >= 10 and abs(val - round(val)) < 1e-6:
        return f"{round(val)}"
    if abs(val - round(val)) < 1e-6:
        return f"{round(val)}"
    if val >= 1:
        return f"{val:.1f}"
    return f"{val:.2f}"


# because: the chart layers share one coordinate system and draw in order
def render_tool_svg(  # noqa: C901, PLR0912, PLR0915
    tool: str,
    color: str,
    kernel_name: str,
    rows: list[SweepRow],
) -> str:
    w, h = 960, 472
    peak_row = max(rows, key=lambda r: r.gbps)
    end_row = rows[-1]
    min_kb = min(r.vmhwm_kb for r in rows)
    max_kb = max(r.vmhwm_kb for r in rows)
    flat_mem = min_kb == max_kb

    # Left panel: Throughput (GB/s) across 1 -> 100B
    lx, ly, lw, lh = 20, 70, 475, 382
    plot_l = 76.0
    plot_r = 478.0
    plot_t = 138.0
    plot_b = 382.0
    plot_w = plot_r - plot_l
    plot_h = plot_b - plot_t

    y_max, y_ticks = nice_axis_max(peak_row.gbps, ticks=4)

    # Bar positions for 12 scales
    n = len(rows)
    slot_w = plot_w / n
    bar_w = min(22.0, slot_w * 0.62)

    left_grid_lines: list[str] = []
    for tick in y_ticks:
        ty = plot_b - (tick / y_max) * plot_h
        cls = "axis" if tick == 0 else "grid"
        left_grid_lines.append(
            f'  <line class="{cls}" x1="{plot_l:.1f}" y1="{ty:.1f}" x2="{plot_r:.1f}" y2="{ty:.1f}"/>'
        )
        left_grid_lines.append(
            f'  <text class="axis-txt" x="{plot_l - 8:.1f}" y="{ty + 3.5:.1f}" '
            f'text-anchor="end">{fmt_tick(tick)}</text>'
        )

    bar_elems: list[str] = []
    x_labels: list[str] = []
    poly_pts: list[str] = []
    peak_idx = rows.index(peak_row)

    for i, r in enumerate(rows):
        cx = plot_l + slot_w * (i + 0.5)
        bh = max(1.5, (r.gbps / y_max) * plot_h) if r.gbps > 0 else 1.5
        by = plot_b - bh
        bx = cx - bar_w / 2.0
        fill = color
        opacity = "0.95" if (i == n - 1 or i == peak_idx) else "0.52"
        bar_elems.append(
            f'  <rect x="{bx:.1f}" y="{by:.1f}" width="{bar_w:.1f}" height="{bh:.1f}" rx="3" '
            f'fill="{fill}" fill-opacity="{opacity}"/>'
        )
        poly_pts.append(f"{cx:.1f},{by:.1f}")
        x_labels.append(
            f'  <text class="axis-txt-sm" x="{cx:.1f}" y="{plot_b + 16:.1f}" text-anchor="middle">{r.scale}</text>'
        )

    # Callout annotations on left panel (peak and 100B steady-state) without overlap
    annot_elems: list[str] = []
    peak_cx = plot_l + slot_w * (peak_idx + 0.5)
    peak_y = plot_b - (peak_row.gbps / y_max) * plot_h
    end_cx = plot_l + slot_w * (n - 0.5)
    end_y = plot_b - (end_row.gbps / y_max) * plot_h

    annot_elems.append(
        f'  <circle cx="{peak_cx:.1f}" cy="{peak_y:.1f}" r="3.5" fill="{color}" stroke="#0d1117" stroke-width="1.5"/>'
    )
    if peak_idx != n - 1:
        annot_elems.append(
            f'  <circle cx="{end_cx:.1f}" cy="{end_y:.1f}" r="3.5" fill="#f0f6fc" stroke="{color}" stroke-width="1.5"/>'
        )

    # Position peak label cleanly above peak dot (clamped within plot)
    peak_lbl_x = max(plot_l + 42.0, min(plot_r - 42.0, peak_cx))
    peak_lbl_y = max(plot_t - 4.0, peak_y - 10.0)
    if peak_idx == n - 1:
        annot_elems.append(
            f'  <text class="val-accent" x="{plot_r:.1f}" y="{peak_lbl_y:.1f}" text-anchor="end">Peak '
            f"&amp; {end_row.scale}: {fmt_gbps(end_row.gbps)}</text>"
        )
    else:
        anchor = "middle"
        if peak_idx >= n - 3:
            anchor = "end"
            peak_lbl_x = min(plot_r, peak_cx + 12.0)
        elif peak_idx <= 2:
            anchor = "start"
            peak_lbl_x = max(plot_l, peak_cx - 12.0)
        annot_elems.append(
            f'  <text class="val-accent" x="{peak_lbl_x:.1f}" y="{peak_lbl_y:.1f}" '
            f'text-anchor="{anchor}">Peak {fmt_gbps(peak_row.gbps)} ({peak_row.scale})</text>'
        )
        # Place end-scale label safely away from peak label
        end_lbl_y = end_y - 10.0
        if abs(end_cx - peak_lbl_x) < 110 and abs(end_lbl_y - peak_lbl_y) < 16:
            end_lbl_y = min(plot_b - 10.0, end_y + 18.0)
        else:
            end_lbl_y = max(plot_t + 12.0, end_lbl_y)
        annot_elems.append(
            f'  <text class="val" x="{plot_r:.1f}" y="{end_lbl_y:.1f}" '
            f'text-anchor="end">{end_row.scale}: {fmt_gbps(end_row.gbps)}</text>'
        )

    # Right panel: Peak Resident Memory (VmHWM) + summary stats card
    rx, ry, rw, rh = 510, 70, 430, 382
    m_l = 566.0
    m_r = 922.0
    m_t = 138.0
    m_b = 252.0
    m_w = m_r - m_l
    m_h = m_b - m_t

    max_mb = max_kb / 1000.0
    mem_y_max = math.ceil(max_mb + 1.2)
    mem_y_max = max(mem_y_max, 5)
    mem_ticks = [0, mem_y_max / 2.0, float(mem_y_max)]

    mem_grid: list[str] = []
    for mt in mem_ticks:
        ty = m_b - (mt / mem_y_max) * m_h
        cls = "axis" if mt == 0 else "grid"
        mem_grid.append(f'  <line class="{cls}" x1="{m_l:.1f}" y1="{ty:.1f}" x2="{m_r:.1f}" y2="{ty:.1f}"/>')
        lbl = "0" if mt == 0 else f"{mt:g} MB"
        mem_grid.append(f'  <text class="axis-txt" x="{m_l - 8:.1f}" y="{ty + 3.5:.1f}" text-anchor="end">{lbl}</text>')

    m_slot = m_w / (n - 1)
    mem_pts: list[str] = []
    mem_dots: list[str] = []
    mem_x_labels: list[str] = []
    show_x_idx = {0, 3, 6, 9, 11} if n == 12 else {0, 3, 6, 8, n - 1}
    for i, r in enumerate(rows):
        mx = m_l + m_slot * i
        my = m_b - ((r.vmhwm_kb / 1000.0) / mem_y_max) * m_h
        mem_pts.append(f"{mx:.1f},{my:.1f}")
        mem_dots.append(
            f'  <circle cx="{mx:.1f}" cy="{my:.1f}" r="2.8" fill="#3fb950" stroke="#161b22" stroke-width="1"/>'
        )
        if i in show_x_idx:
            mem_x_labels.append(
                f'  <text class="axis-txt-sm" x="{mx:.1f}" y="{m_b + 15:.1f}" text-anchor="middle">{r.scale}</text>'
            )

    area_pts = f"{m_l:.1f},{m_b:.1f} " + " ".join(mem_pts) + f" {m_r:.1f},{m_b:.1f}"
    mem_end_y = m_b - ((end_row.vmhwm_kb / 1000.0) / mem_y_max) * m_h
    mem_badge_txt = (
        f"Flat {fmt_mb(max_kb)} ({max_kb} kB)" if flat_mem else f"{fmt_mb(min_kb)} → {fmt_mb(max_kb)} (O(1) cap)"
    )

    mem_sub = (
        f"Flat O(1) VmHWM at {fmt_mb(max_kb)} ({max_kb} kB) across {n} orders of magnitude"
        if flat_mem
        else f"Bounded O(1) VmHWM: {fmt_mb(min_kb)} → {fmt_mb(max_kb)} up to {end_row.scale} bytes"
    )

    escaped_kernel = html.escape(kernel_name)
    aria = html.escape(
        f"microagent {tool} tool 1 to {end_row.scale} scaling benchmark: "
        f"{fmt_gbps(end_row.gbps)} at {end_row.scale} bytes in {fmt_elapsed(end_row.elapsed_ms)}, "
        f"peak {fmt_gbps(peak_row.gbps)}, peak RSS {fmt_mb(max_kb)}"
    )

    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img"
    aria-label="{aria}">

  <style>
    .bg {{ fill: #0d1117; stroke: #30363d; stroke-width: 1; }}
    .card {{ fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }}
    .inset {{ fill: #0d1117; stroke: #238636; stroke-width: 1; rx: 8; }}
    .title {{ fill: #f0f6fc; font: 700 16px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .subtitle {{ fill: #8b949e; font: 400 12px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .panel-title {{ fill: #e6edf3; font: 600 13.5px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .val {{ fill: #e6edf3; font: 600 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-accent {{ fill: {color}; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas,
      monospace; paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-green {{ fill: #3fb950; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas,
      monospace; paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .inset-title {{ fill: #3fb950; font: 700 11.5px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .inset-lbl {{ fill: #8b949e; font: 500 11px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .inset-val {{ fill: #f0f6fc; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-green {{ fill: #3fb950; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-accent {{ fill: {color}; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-cmd {{ fill: #8b949e; font: 500 9.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .axis-txt {{ fill: #8b949e; font: 500 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .axis-txt-sm {{ fill: #8b949e; font: 500 9.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .grid {{ stroke: #21262d; stroke-width: 1; }}
    .axis {{ stroke: #30363d; stroke-width: 1; }}
    .trend {{ fill: none; stroke: {color}; stroke-width: 1.75; stroke-linejoin: round; stroke-linecap:
      round; opacity: 0.9; }}
    .mem-line {{ fill: none; stroke: #3fb950; stroke-width: 2; stroke-linejoin: round; }}
  </style>

  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>
  <text class="title" x="24" y="34">Tool Benchmark: {tool} — 1 → {end_row.scale} Bytes ({n} Orders of Magnitude)</text>
  <text class="subtitle" x="24" y="54">Kernel: {escaped_kernel} · Zig 0.17.1, ReleaseFast, x86_64 Linux (10x
    sweep)</text>

  <!-- Left panel: Throughput (GB/s) across 1 -> {end_row.scale} -->
  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>
  <text class="panel-title" x="{lx + 16}" y="{ly + 26}">Throughput: 1 → {end_row.scale} Bytes (linear GB/s)</text>
  <text class="subtitle" x="{lx + 16}" y="{ly + 44}">0 → {fmt_tick(y_max)} GB/s linear Y-axis · cache-tier ramp to
    steady-state</text>

  <line class="axis" x1="{plot_l:.1f}" y1="{plot_t:.1f}" x2="{plot_l:.1f}" y2="{plot_b:.1f}"/>
{chr(10).join(left_grid_lines)}
{chr(10).join(bar_elems)}
  <polyline class="trend" points="{" ".join(poly_pts)}"/>
{chr(10).join(annot_elems)}
{chr(10).join(x_labels)}
  <text class="axis-txt" x="{lx + 16}" y="434">Input scale (bytes, 10x steps) · Y-axis: GB/s (true linear from 0)</text>

  <!-- Right panel: Peak Resident Memory (VmHWM) + Summary Card -->
  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>
  <text class="panel-title" x="{rx + 16}" y="{ry + 26}">Peak Resident Memory (VmHWM): 1 → {end_row.scale}</text>
  <text class="subtitle" x="{rx + 16}" y="{ry + 44}">{html.escape(mem_sub)}</text>

  <line class="axis" x1="{m_l:.1f}" y1="{m_t:.1f}" x2="{m_l:.1f}" y2="{m_b:.1f}"/>
{chr(10).join(mem_grid)}
  <polygon points="{area_pts}" fill="#3fb950" fill-opacity="0.14"/>
  <polyline class="mem-line" points="{" ".join(mem_pts)}"/>
{chr(10).join(mem_dots)}
  <text class="val-green" x="{m_r:.1f}" y="{max(m_t + 12.0, mem_end_y - 10.0):.1f}"
    text-anchor="end">{html.escape(mem_badge_txt)}</text>
{chr(10).join(mem_x_labels)}

  <!-- Summary stats card -->
  <rect class="inset" x="526" y="282" width="398" height="154"/>
  <text class="inset-title" x="540" y="302">{end_row.scale} Sweep Summary ({tool})</text>
  <line class="axis" x1="540" y1="311" x2="910" y2="311"/>

  <text class="inset-lbl" x="540" y="331">{end_row.scale} Elapsed Time</text>
  <text class="inset-val" x="910" y="331" text-anchor="end">{fmt_elapsed(end_row.elapsed_ms)}
    ({end_row.elapsed_ms:.3f} ms)</text>

  <text class="inset-lbl" x="540" y="352">{end_row.scale} Steady-State</text>
  <text class="inset-accent" x="910" y="352" text-anchor="end">{fmt_gbps(end_row.gbps)}</text>

  <text class="inset-lbl" x="540" y="373">Peak Throughput</text>
  <text class="inset-val" x="910" y="373" text-anchor="end">{fmt_gbps(peak_row.gbps)} @ {peak_row.scale}</text>

  <text class="inset-lbl" x="540" y="394">Peak RSS (VmHWM)</text>
  <text class="inset-green" x="910" y="394" text-anchor="end">{fmt_mb(max_kb)} ({max_kb} kB)</text>

  <line class="axis" x1="540" y1="406" x2="910" y2="406"/>
  <text class="inset-cmd" x="540" y="424">$ zig build bench-tools-sweep -Doptimize=ReleaseFast</text>
</svg>
"""


def render_core_svg(core_data: dict[str, list[SweepRow]]) -> str:
    w, h = 960, 472
    ordered = []
    for kname, color, sym, _ in CORE_META:
        rows = core_data[kname]
        ordered.append((kname, color, sym, rows[-1], max(r.vmhwm_kb for r in rows)))

    # Left panel: 100B steady-state throughput (GB/s), linear 0 -> 45 GB/s
    lx, ly, lw, lh = 20, 70, 475, 382
    x0 = 188.0
    max_x = 408.0
    max_gbps = 45.0
    scale_x = (max_x - x0) / max_gbps

    l_grid: list[str] = []
    for tick in [0, 15, 30, 45]:
        tx = x0 + tick * scale_x
        cls = "axis" if tick == 0 else "grid"
        l_grid.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="134" x2="{tx:.1f}" y2="394"/>')
        l_grid.append(f'  <text class="axis-txt" x="{tx:.1f}" y="410" text-anchor="middle">{tick} GB/s</text>')

    l_bars: list[str] = []
    y_start = 152.0
    row_step = 42.0
    for i, (kname, color, _, end_row, _) in enumerate(ordered):
        cy = y_start + i * row_step
        bw = max(2.5, end_row.gbps * scale_x)
        l_bars.append(f'  <text class="label-bold" x="{x0 - 8:.1f}" y="{cy + 4:.1f}" text-anchor="end">{kname}</text>')
        l_bars.append(f'  <rect x="{x0:.1f}" y="{cy - 9:.1f}" width="{bw:.1f}" height="18" rx="3" fill="{color}"/>')
        val_txt = f"{fmt_gbps(end_row.gbps)} ({fmt_elapsed(end_row.elapsed_ms)})"
        val_x = x0 + bw + 7.0
        if val_x + 120 > lx + lw - 8:
            # Put inside or just right with shorter format
            l_bars.append(
                f'  <text class="val" x="{lx + lw - 12:.1f}" y="{cy + 4:.1f}" '
                f'text-anchor="end">{fmt_gbps(end_row.gbps)}</text>'
            )
            l_bars.append(
                f'  <text class="val-muted" x="{x0 + bw - 6:.1f}" y="{cy + 4:.1f}" '
                f'text-anchor="end">{fmt_elapsed(end_row.elapsed_ms)}</text>'
            )
        else:
            l_bars.append(f'  <text class="val" x="{val_x:.1f}" y="{cy + 4:.1f}">{val_txt}</text>')

    # Right panel: Peak RSS (VmHWM) at 100B (MB), linear 0 -> 12 MB
    rx, ry, rw, rh = 510, 70, 430, 382
    mx0 = 678.0
    m_max_x = 858.0
    m_max_mb = 12.0
    m_scale = (m_max_x - mx0) / m_max_mb

    r_grid: list[str] = []
    for tick in [0, 4, 8, 12]:
        tx = mx0 + tick * m_scale
        cls = "axis" if tick == 0 else "grid"
        r_grid.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="134" x2="{tx:.1f}" y2="394"/>')
        r_grid.append(f'  <text class="axis-txt" x="{tx:.1f}" y="410" text-anchor="middle">{tick} MB</text>')

    r_bars: list[str] = []
    for i, (kname, _, _, _, max_kb) in enumerate(ordered):
        cy = y_start + i * row_step
        mb = max_kb / 1000.0
        bw = max(3.0, mb * m_scale)
        r_bars.append(f'  <text class="label-bold" x="{mx0 - 8:.1f}" y="{cy + 4:.1f}" text-anchor="end">{kname}</text>')
        r_bars.append(
            f'  <rect x="{mx0:.1f}" y="{cy - 9:.1f}" width="{bw:.1f}" height="18" rx="3" '
            'fill="#3fb950" fill-opacity="0.85"/>'
        )
        r_bars.append(f'  <text class="val-green" x="{mx0 + bw + 7:.1f}" y="{cy + 4:.1f}">{fmt_mb(max_kb)}</text>')

    aria_parts = [f"{kname} {fmt_gbps(end_row.gbps)}" for kname, _, _, end_row, _ in ordered]
    max_core_kb = max(max_kb for _, _, _, _, max_kb in ordered)
    sse_content_fps = core_data["sse_content"][-1].frames_per_sec
    sse_tool_args_fps = core_data["sse_tool_args"][-1].frames_per_sec
    aria = html.escape(
        f"microagent core engine 100B scaling benchmarks across 6 kernels: "
        f"{', '.join(aria_parts)}; "
        f"all with O(1) bounded peak RSS under {fmt_mb(max_core_kb)}"
    )

    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img"
    aria-label="{aria}">

  <style>
    .bg {{ fill: #0d1117; stroke: #30363d; stroke-width: 1; }}
    .card {{ fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }}
    .title {{ fill: #f0f6fc; font: 700 16px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .subtitle {{ fill: #8b949e; font: 400 12px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .panel-title {{ fill: #e6edf3; font: 600 13.5px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .label-bold {{ fill: #f0f6fc; font: 600 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .val {{ fill: #e6edf3; font: 600 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-green {{ fill: #3fb950; font: 700 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas,
      monospace; paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-muted {{ fill: #0d1117; font: 700 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .axis-txt {{ fill: #8b949e; font: 500 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .grid {{ stroke: #21262d; stroke-width: 1; }}
    .axis {{ stroke: #30363d; stroke-width: 1; }}
  </style>

  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>
  <text class="title" x="24" y="34">Core Engine Hotpaths — 1 → 100B Bytes (6 Kernels, ReleaseFast)</text>
  <text class="subtitle" x="24" y="54">100 billion bytes processed per kernel via bench/scale.zig · x86_64 Linux,
    true linear axes</text>

  <!-- Left panel: 100B Throughput -->
  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>
  <text class="panel-title" x="{lx + 16}" y="{ly + 26}">100B Steady-State Throughput (linear GB/s)</text>
  <text class="subtitle" x="{lx + 16}" y="{ly + 44}">0 → 45 GB/s linear scale · measured at 100,000,000,000 bytes</text>

{chr(10).join(l_grid)}
  <line class="axis" x1="{x0:.1f}" y1="394" x2="{max_x:.1f}" y2="394"/>
{chr(10).join(l_bars)}
  <text class="axis-txt" x="{lx + 16}" y="436">SSE frames: sse_content {html.escape(sse_content_fps)} · sse_tool_args
    {html.escape(sse_tool_args_fps)}</text>

  <!-- Right panel: Peak RSS at 100B -->
  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>
  <text class="panel-title" x="{rx + 16}" y="{ry + 26}">Peak Resident Memory at 100B (VmHWM)</text>
  <text class="subtitle" x="{rx + 16}" y="{ry + 44}">0 → 12 MB linear scale · O(1) bounded memory at 100 GB input</text>

{chr(10).join(r_grid)}
  <line class="axis" x1="{mx0:.1f}" y1="394" x2="{m_max_x:.1f}" y2="394"/>
{chr(10).join(r_bars)}
  <text class="axis-txt" x="{rx + 16}" y="436">All 6 kernels stay ≤ {fmt_mb(max_core_kb)} RSS across 1 → 100B
    bytes</text>
</svg>
"""


def render_tool_md(
    tool: str,
    kernel_name: str,
    description: str,
    rows: list[SweepRow],
) -> str:
    peak_row = max(rows, key=lambda r: r.gbps)
    end_row = rows[-1]
    min_kb = min(r.vmhwm_kb for r in rows)
    max_kb = max(r.vmhwm_kb for r in rows)
    mem_desc = (
        f"flat `{fmt_mb(max_kb)}` (`{max_kb} kB`)"
        if min_kb == max_kb
        else f"`{fmt_mb(min_kb)}` → `{fmt_mb(max_kb)}` (`{min_kb}` → `{max_kb} kB`, O(1) bounded)"
    )

    lines = [
        f"# `{tool}` Tool — 1 → {end_row.scale} Scaling Benchmark",
        "",
        f"![{tool} 1 to {end_row.scale} benchmark](../charts/tools/{tool}.svg)",
        "",
        f"- **Benchmarked kernel:** `{kernel_name}` — {description}",
        f"- **{end_row.scale} elapsed time:** `{fmt_elapsed(end_row.elapsed_ms)}` (`{end_row.elapsed_ms:.3f} ms`)",
        f"- **{end_row.scale} steady-state throughput:** `{fmt_gbps(end_row.gbps)}`",
        f"- **Peak throughput:** `{fmt_gbps(peak_row.gbps)}` at `{peak_row.scale}` bytes",
        f"- **Peak resident memory (`VmHWM`):** {mem_desc}",
        "",
        f"## Full 1 → {end_row.scale} Sweep Table",
        "",
        "| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    lines.extend(
        (
            f"| `{r.scale}` | {r.bytes_count:,} | {r.elapsed_ms:.3f} | {r.gbps:.2f} | {r.vmhwm_kb:,} "
            f"kB ({fmt_mb(r.vmhwm_kb)}) |"
        )
        for r in rows
    )
    repro_tool_cmd = (
        f"zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool {tool} --max {end_row.bytes_count}"
        if end_row.bytes_count < 100_000_000_000
        else f"zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool {tool}"
    )
    lines.extend(
        [
            "",
            "## Reproduce",
            "",
            "```sh",
            repro_tool_cmd,
            f"# Or sweep all {len(TOOL_META)} built-in tools:",
            "zig build bench-tools-sweep -Doptimize=ReleaseFast",
            "```",
            "",
            "[All tool benchmarks](README.md)",
            "",
        ]
    )
    return "\n".join(lines)


@dataclass
class ConcurrentRow:
    scale: str
    agg_label: str
    bytes_per_tool: int
    agg_bytes: int
    wall_ms: float
    agg_gbps: float
    fastest_tool: str
    fastest_ms: float
    slowest_tool: str
    slowest_ms: float
    vmhwm_kb: int


@dataclass
class ConcurrentBreakdownRow:
    tool: str
    elapsed_ms: float
    gbps: float
    pct_wall: str


@dataclass
class ConcurrentSweep:
    num_tools: int
    rows: list[ConcurrentRow]
    breakdown: list[ConcurrentBreakdownRow]


def parse_concurrent_log(path: pathlib.Path) -> ConcurrentSweep:
    rows: list[ConcurrentRow] = []
    breakdown: list[ConcurrentBreakdownRow] = []
    in_breakdown = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        if line.startswith("Per-tool concurrent breakdown"):
            in_breakdown = True
            continue
        if "|" not in line or line.startswith("-"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if not in_breakdown:
            if parts[0] == "scale" or len(parts) != 7:
                continue
            scale, agg_lbl, wall_s, gbps_s, fast_s, slow_s, kb_s = parts
            fast_tool, fast_ms_s = fast_s.split()
            slow_tool, slow_ms_s = slow_s.split()
            per_tool_b = SCALE_BYTES[scale]
            rows.append(
                ConcurrentRow(
                    scale=scale,
                    agg_label=agg_lbl,
                    bytes_per_tool=per_tool_b,
                    agg_bytes=per_tool_b * len(TOOL_META),
                    wall_ms=float(wall_s),
                    agg_gbps=float(gbps_s),
                    fastest_tool=fast_tool,
                    fastest_ms=float(fast_ms_s),
                    slowest_tool=slow_tool,
                    slowest_ms=float(slow_ms_s),
                    vmhwm_kb=int(kb_s),
                )
            )
        else:
            if parts[0] == "tool" or len(parts) != 4:
                continue
            tname, ms_s, gbps_s, pct_s = parts
            breakdown.append(
                ConcurrentBreakdownRow(
                    tool=tname,
                    elapsed_ms=float(ms_s),
                    gbps=float(gbps_s),
                    pct_wall=pct_s,
                )
            )
    if not rows or not breakdown:
        raise ValueError(f"{path}: incomplete concurrent sweep log ({len(rows)} rows, {len(breakdown)} breakdown)")
    num_tools = len(breakdown)
    for r in rows:
        r.agg_bytes = r.bytes_per_tool * num_tools
    return ConcurrentSweep(num_tools=num_tools, rows=rows, breakdown=breakdown)


# because: the chart layers share one coordinate system and draw in order
def render_concurrent_svg(data: ConcurrentSweep) -> str:  # noqa: C901, PLR0912, PLR0915
    w, h = 960, 472
    color = "#58a6ff"
    rows = data.rows
    n_tools = data.num_tools
    peak_row = max(rows, key=lambda r: r.agg_gbps)
    end_row = rows[-1]
    min_kb = min(r.vmhwm_kb for r in rows)
    max_kb = max(r.vmhwm_kb for r in rows)

    lx, ly, lw, lh = 20, 70, 475, 382
    plot_l = 76.0
    plot_r = 478.0
    plot_t = 138.0
    plot_b = 382.0
    plot_w = plot_r - plot_l
    plot_h = plot_b - plot_t

    y_max, y_ticks = nice_axis_max(peak_row.agg_gbps, ticks=4)
    n = len(rows)
    slot_w = plot_w / n
    bar_w = min(22.0, slot_w * 0.62)

    left_grid_lines: list[str] = []
    for tick in y_ticks:
        ty = plot_b - (tick / y_max) * plot_h
        cls = "axis" if tick == 0 else "grid"
        left_grid_lines.append(
            f'  <line class="{cls}" x1="{plot_l:.1f}" y1="{ty:.1f}" x2="{plot_r:.1f}" y2="{ty:.1f}"/>'
        )
        left_grid_lines.append(
            f'  <text class="axis-txt" x="{plot_l - 8:.1f}" y="{ty + 3.5:.1f}" '
            f'text-anchor="end">{fmt_tick(tick)}</text>'
        )

    bar_elems: list[str] = []
    x_labels: list[str] = []
    poly_pts: list[str] = []
    peak_idx = rows.index(peak_row)

    for i, r in enumerate(rows):
        cx = plot_l + slot_w * (i + 0.5)
        bh = max(1.5, (r.agg_gbps / y_max) * plot_h) if r.agg_gbps > 0 else 1.5
        by = plot_b - bh
        bx = cx - bar_w / 2.0
        opacity = "0.95" if (i == n - 1 or i == peak_idx) else "0.52"
        bar_elems.append(
            f'  <rect x="{bx:.1f}" y="{by:.1f}" width="{bar_w:.1f}" height="{bh:.1f}" rx="3" '
            f'fill="{color}" fill-opacity="{opacity}"/>'
        )
        poly_pts.append(f"{cx:.1f},{by:.1f}")
        x_labels.append(
            f'  <text class="axis-txt-sm" x="{cx:.1f}" y="{plot_b + 16:.1f}" text-anchor="middle">{r.scale}</text>'
        )

    annot_elems: list[str] = []
    peak_cx = plot_l + slot_w * (peak_idx + 0.5)
    peak_y = plot_b - (peak_row.agg_gbps / y_max) * plot_h
    end_cx = plot_l + slot_w * (n - 0.5)
    end_y = plot_b - (end_row.agg_gbps / y_max) * plot_h

    annot_elems.append(
        f'  <circle cx="{peak_cx:.1f}" cy="{peak_y:.1f}" r="3.5" fill="{color}" stroke="#0d1117" stroke-width="1.5"/>'
    )
    if peak_idx != n - 1:
        annot_elems.append(
            f'  <circle cx="{end_cx:.1f}" cy="{end_y:.1f}" r="3.5" fill="#f0f6fc" stroke="{color}" stroke-width="1.5"/>'
        )

    peak_lbl_x = max(plot_l + 42.0, min(plot_r - 42.0, peak_cx))
    peak_lbl_y = max(plot_t - 4.0, peak_y - 10.0)
    if peak_idx == n - 1:
        annot_elems.append(
            f'  <text class="val-accent" x="{plot_r:.1f}" y="{peak_lbl_y:.1f}" text-anchor="end">Peak '
            f"&amp; {end_row.agg_label}: {fmt_gbps(end_row.agg_gbps)}</text>"
        )
    else:
        anchor = "middle"
        if peak_idx >= n - 3:
            anchor = "end"
            peak_lbl_x = min(plot_r, peak_cx + 12.0)
        elif peak_idx <= 2:
            anchor = "start"
            peak_lbl_x = max(plot_l, peak_cx - 12.0)
        annot_elems.append(
            f'  <text class="val-accent" x="{peak_lbl_x:.1f}" y="{peak_lbl_y:.1f}" '
            f'text-anchor="{anchor}">Peak {fmt_gbps(peak_row.agg_gbps)} ({peak_row.scale})</text>'
        )
        end_lbl_y = end_y - 10.0
        if abs(end_cx - peak_lbl_x) < 120 and abs(end_lbl_y - peak_lbl_y) < 18:
            end_lbl_y = min(plot_b - 10.0, end_y + 18.0)
        else:
            end_lbl_y = max(plot_t + 12.0, end_lbl_y)
        annot_elems.append(
            f'  <text class="val" x="{plot_r:.1f}" y="{end_lbl_y:.1f}" '
            f'text-anchor="end">{end_row.agg_label}: {fmt_gbps(end_row.agg_gbps)}</text>'
        )

    # Right panel: Combined Peak RSS (VmHWM) + Summary Card
    rx, ry, rw, rh = 510, 70, 430, 382
    m_l = 566.0
    m_r = 922.0
    m_t = 138.0
    m_b = 252.0
    m_w = m_r - m_l
    m_h = m_b - m_t

    max_mb = max_kb / 1000.0
    mem_y_max = int(math.ceil((max_mb + 1.5) / 2.0) * 2)
    mem_y_max = max(mem_y_max, 10)
    mem_ticks = [0, mem_y_max / 2.0, float(mem_y_max)]

    mem_grid: list[str] = []
    for mt in mem_ticks:
        ty = m_b - (mt / mem_y_max) * m_h
        cls = "axis" if mt == 0 else "grid"
        mem_grid.append(f'  <line class="{cls}" x1="{m_l:.1f}" y1="{ty:.1f}" x2="{m_r:.1f}" y2="{ty:.1f}"/>')
        lbl = "0" if mt == 0 else f"{mt:g} MB"
        mem_grid.append(f'  <text class="axis-txt" x="{m_l - 8:.1f}" y="{ty + 3.5:.1f}" text-anchor="end">{lbl}</text>')

    m_slot = m_w / (n - 1)
    mem_pts: list[str] = []
    mem_dots: list[str] = []
    mem_x_labels: list[str] = []
    show_x_idx = {0, 3, 6, 9, 11} if n == 12 else {0, 3, 6, 8, n - 1}
    for i, r in enumerate(rows):
        mx = m_l + m_slot * i
        my = m_b - ((r.vmhwm_kb / 1000.0) / mem_y_max) * m_h
        mem_pts.append(f"{mx:.1f},{my:.1f}")
        mem_dots.append(
            f'  <circle cx="{mx:.1f}" cy="{my:.1f}" r="2.8" fill="#3fb950" stroke="#161b22" stroke-width="1"/>'
        )
        if i in show_x_idx:
            mem_x_labels.append(
                f'  <text class="axis-txt-sm" x="{mx:.1f}" y="{m_b + 15:.1f}" text-anchor="middle">{r.scale}</text>'
            )

    area_pts = f"{m_l:.1f},{m_b:.1f} " + " ".join(mem_pts) + f" {m_r:.1f},{m_b:.1f}"
    mem_end_y = m_b - ((end_row.vmhwm_kb / 1000.0) / mem_y_max) * m_h

    aria = html.escape(
        f"microagent all {n_tools} built-in tools concurrent 1 to {end_row.scale} scaling benchmark "
        f"({end_row.agg_label} aggregate): {fmt_gbps(end_row.agg_gbps)} aggregate at {end_row.agg_label} bytes "
        f"in {fmt_elapsed(end_row.wall_ms)}, peak {fmt_gbps(peak_row.agg_gbps)}, "
        f"combined {n_tools}-thread peak RSS {fmt_mb(max_kb)}"
    )

    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img"
    aria-label="{aria}">

  <style>
    .bg {{ fill: #0d1117; stroke: #30363d; stroke-width: 1; }}
    .card {{ fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }}
    .inset {{ fill: #0d1117; stroke: #238636; stroke-width: 1; rx: 8; }}
    .title {{ fill: #f0f6fc; font: 700 16px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .subtitle {{ fill: #8b949e; font: 400 12px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica,
      Arial, sans-serif; }}
    .panel-title {{ fill: #e6edf3; font: 600 13.5px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .val {{ fill: #e6edf3; font: 600 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-accent {{ fill: {color}; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas,
      monospace; paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .val-green {{ fill: #3fb950; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas,
      monospace; paint-order: stroke; stroke: #161b22; stroke-width: 4px; stroke-linejoin: round; }}
    .inset-title {{ fill: #3fb950; font: 700 11.5px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .inset-lbl {{ fill: #8b949e; font: 500 11px -apple-system, BlinkMacSystemFont, "Segoe UI",
      Helvetica, Arial, sans-serif; }}
    .inset-val {{ fill: #f0f6fc; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-green {{ fill: #3fb950; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-accent {{ fill: {color}; font: 700 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .inset-cmd {{ fill: #8b949e; font: 500 9.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .axis-txt {{ fill: #8b949e; font: 500 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .axis-txt-sm {{ fill: #8b949e; font: 500 9.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
    .grid {{ stroke: #21262d; stroke-width: 1; }}
    .axis {{ stroke: #30363d; stroke-width: 1; }}
    .trend {{ fill: none; stroke: {color}; stroke-width: 1.75; stroke-linejoin: round; stroke-linecap:
      round; opacity: 0.9; }}
    .mem-line {{ fill: none; stroke: #3fb950; stroke-width: 2; stroke-linejoin: round; }}
  </style>

  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>
  <text class="title" x="24" y="34">All {n_tools} Built-In Tools Concurrent — 1 → {end_row.scale} / Tool
    ({end_row.agg_label} Aggregate)</text>
  <text class="subtitle" x="24" y="54">{n_tools} OS threads synchronized at futex start barrier (all {n_tools}
    built-in tools) · Zig 0.17.1, ReleaseFast</text>

  <!-- Left panel: Aggregate Throughput (GB/s) -->
  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>
  <text class="panel-title" x="{lx + 16}" y="{ly + 26}">Aggregate Throughput: {rows[0].agg_label} →
    {end_row.agg_label} Bytes (GB/s)</text>
  <text class="subtitle" x="{lx + 16}" y="{ly + 44}">0 → {fmt_tick(y_max)} GB/s linear Y-axis · {n_tools} \u00d7
    scale / wall-clock time</text>

  <line class="axis" x1="{plot_l:.1f}" y1="{plot_t:.1f}" x2="{plot_l:.1f}" y2="{plot_b:.1f}"/>
{chr(10).join(left_grid_lines)}
{chr(10).join(bar_elems)}
  <polyline class="trend" points="{" ".join(poly_pts)}"/>
{chr(10).join(annot_elems)}
{chr(10).join(x_labels)}
  <text class="axis-txt" x="{lx + 16}" y="434">Per-tool scale (bytes, 10x steps; {n_tools}\u00d7 aggregate) · Y-axis:
    GB/s</text>

  <!-- Right panel: Combined Peak Resident Memory (VmHWM) + Summary Card -->
  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>
  <text class="panel-title" x="{rx + 16}" y="{ry + 26}">Combined {n_tools}-Thread Peak RSS (VmHWM): 1 →
    {end_row.scale}</text>
  <text class="subtitle" x="{rx + 16}" y="{ry + 44}">Bounded O(1) VmHWM: {fmt_mb(min_kb)} → {fmt_mb(max_kb)} across
    {n_tools} concurrent threads</text>

  <line class="axis" x1="{m_l:.1f}" y1="{m_t:.1f}" x2="{m_l:.1f}" y2="{m_b:.1f}"/>
{chr(10).join(mem_grid)}
  <polygon points="{area_pts}" fill="#3fb950" fill-opacity="0.14"/>
  <polyline class="mem-line" points="{" ".join(mem_pts)}"/>
{chr(10).join(mem_dots)}
  <text class="val-green" x="{m_r:.1f}" y="{max(m_t + 12.0, mem_end_y - 10.0):.1f}"
    text-anchor="end">{fmt_mb(min_kb)} → {fmt_mb(max_kb)} ({n_tools} threads, O(1) cap)</text>
{chr(10).join(mem_x_labels)}

  <!-- Summary stats card -->
  <rect class="inset" x="526" y="282" width="398" height="154"/>
  <text class="inset-title" x="540" y="302">{end_row.agg_label} Concurrent Summary (All {n_tools} Tools Active)</text>
  <line class="axis" x1="540" y1="311" x2="910" y2="311"/>

  <text class="inset-lbl" x="540" y="331">{end_row.agg_label} Wall-Clock Time</text>
  <text class="inset-val" x="910" y="331" text-anchor="end">{fmt_elapsed(end_row.wall_ms)} ({end_row.wall_ms:.1f}
    ms)</text>

  <text class="inset-lbl" x="540" y="352">{end_row.agg_label} Aggregate Throughput</text>
  <text class="inset-accent" x="910" y="352" text-anchor="end">{fmt_gbps(end_row.agg_gbps)} (peak
    {fmt_gbps(peak_row.agg_gbps)})</text>

  <text class="inset-lbl" x="540" y="373">Fastest / Slowest ({end_row.scale})</text>
  <text class="inset-val" x="910" y="373" text-anchor="end">{end_row.fastest_tool} {fmt_elapsed(end_row.fastest_ms)}
    / {end_row.slowest_tool} {fmt_elapsed(end_row.slowest_ms)}</text>

  <text class="inset-lbl" x="540" y="394">Combined Peak RSS ({n_tools} threads)</text>
  <text class="inset-green" x="910" y="394" text-anchor="end">{fmt_mb(max_kb)} ({max_kb:,} kB)</text>

  <line class="axis" x1="540" y1="406" x2="910" y2="406"/>
  <text class="inset-cmd" x="540" y="424">$ bench/concurrent_all.zig ({n_tools} threads \u00d7 1 →
    {end_row.scale})</text>
</svg>
"""


def render_concurrent_md(data: ConcurrentSweep) -> str:
    rows = data.rows
    end_row = rows[-1]
    peak_row = max(rows, key=lambda r: r.agg_gbps)
    min_kb = min(r.vmhwm_kb for r in rows)
    max_kb = max(r.vmhwm_kb for r in rows)
    n_tools = data.num_tools
    tool_list = ", ".join(f"`{b.tool}`" for b in data.breakdown)
    repro_cmd = (
        # because: this is a reproduction command printed in Markdown
        f"/tmp/bench-concurrent-all --max {end_row.bytes_per_tool}"  # noqa: S108
        if end_row.bytes_per_tool < 100_000_000_000
        # because: this is a reproduction command printed in Markdown
        else "/tmp/bench-concurrent-all"  # noqa: S108
    )

    lines = [
        (
            f"# All {n_tools} Built-In Tools Concurrent — 1 → {end_row.scale} Scaling Benchmark "
            f"({end_row.agg_label} Aggregate)"
        ),
        "",
        (
            f"![All {n_tools} built-in tools concurrent 1 to {end_row.scale} "
            "benchmark](../charts/tools/concurrent-all.svg)"
        ),
        "",
        (
            f"- **Workload:** All {n_tools} built-in tools ({tool_list}) running simultaneously on "
            f"{n_tools} OS threads, synchronized at a futex start barrier per scale step (`Zig "
            "0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU)."
        ),
        (
            f"- **{end_row.agg_label} wall-clock time (`{end_row.scale}` per tool \u00d7 {n_tools}):** "
            f"`{fmt_elapsed(end_row.wall_ms)}` (`{end_row.wall_ms:.3f} ms`)"
        ),
        (
            f"- **{end_row.agg_label} aggregate throughput:** `{fmt_gbps(end_row.agg_gbps)}` (peak "
            f"`{fmt_gbps(peak_row.agg_gbps)}` at `{peak_row.scale}` / `{peak_row.agg_label}` aggregate)"
        ),
        (
            f"- **Fastest / slowest tool at `{end_row.scale}`:** `{end_row.fastest_tool}` "
            f"(`{fmt_elapsed(end_row.fastest_ms)}`) / `{end_row.slowest_tool}` "
            f"(`{fmt_elapsed(end_row.slowest_ms)}`)"
        ),
        (
            f"- **Combined {n_tools}-thread Peak RSS (`VmHWM`):** `{fmt_mb(min_kb)}` → "
            f"`{fmt_mb(max_kb)}` (`{max_kb:,} kB`, bounded `O(1)` across {len(rows)} orders of magnitude)"
        ),
        "",
        f"## Full 1 → {end_row.scale} Sweep Table ({rows[0].agg_label} → {end_row.agg_label} Aggregate)",
        "",
        (
            "| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool "
            "(ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |"
        ),
        "| --- | ---: | ---: | ---: | --- | --- | ---: |",
    ]
    lines.extend(
        (
            f"| `{r.scale}` | {r.agg_bytes:,} (`{r.agg_label}`) | {r.wall_ms:.3f} | {r.agg_gbps:.2f} | "
            f"`{r.fastest_tool}` ({r.fastest_ms:.3f}) | `{r.slowest_tool}` ({r.slowest_ms:.3f}) | "
            f"{r.vmhwm_kb:,} kB ({fmt_mb(r.vmhwm_kb)}) |"
        )
        for r in rows
    )

    lines.extend(
        [
            "",
            f"## Per-Tool Concurrent Breakdown at `{end_row.scale}` (`{end_row.agg_label}` Aggregate)",
            "",
            "| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |",
            "| --- | ---: | ---: | ---: |",
        ]
    )
    lines.extend(f"| `{b.tool}` | {b.elapsed_ms:.3f} | {b.gbps:.2f} | {b.pct_wall} |" for b in data.breakdown)

    lines.extend(
        [
            "",
            "## Reproduce",
            "",
            "```sh",
            "zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \\",
            "  --dep tool -Mroot=bench/concurrent_all.zig \\",
            "  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \\",
            "  -femit-bin=/tmp/bench-concurrent-all",
            repro_cmd,
            "```",
            "",
            "[All tool benchmarks](README.md)",
            "",
        ]
    )
    return "\n".join(lines)


def render_core_md(core_data: dict[str, list[SweepRow]]) -> str:
    lines = [
        "# Core Engine — 1 → 100B Scaling Benchmarks",
        "",
        "![Core engine 1 to 100B benchmarks](../charts/tools/core-100b.svg)",
        "",
        (
            "All 6 core engine hotpaths swept across 12 orders of magnitude (`1` → `100B` bytes, 10x "
            "steps) on `x86_64` Linux (`ReleaseFast`) via [`bench/scale.zig`](../../bench/scale.zig)."
        ),
        "",
        "## 100B Summary",
        "",
        "| Kernel | Symbol | 100B Elapsed | 100B Throughput | Peak Throughput | Peak RSS (`VmHWM`) |",
        "| --- | --- | ---: | ---: | ---: | ---: |",
    ]
    for kname, _, sym, _ in CORE_META:
        rows = core_data[kname]
        end_row = rows[-1]
        peak_row = max(rows, key=lambda r: r.gbps)
        max_kb = max(r.vmhwm_kb for r in rows)
        lines.append(
            f"| `{kname}` | `{sym}` | {fmt_elapsed(end_row.elapsed_ms)} | {fmt_gbps(end_row.gbps)} | "
            f"{fmt_gbps(peak_row.gbps)} ({peak_row.scale}) | {max_kb:,} kB ({fmt_mb(max_kb)}) |"
        )

    for kname, _, sym, desc in CORE_META:
        rows = core_data[kname]
        has_frames = any(r.frames_per_sec != "-" for r in rows)
        lines.extend(
            [
                "",
                f"## `{kname}` (`{sym}`)",
                "",
                desc,
                "",
            ]
        )
        if has_frames:
            lines.append("| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Frames/s | Peak RSS (`VmHWM`) |")
            lines.append("| --- | ---: | ---: | ---: | ---: | ---: |")
            lines.extend(
                (
                    f"| `{r.scale}` | {r.bytes_count:,} | {r.elapsed_ms:.4f} | {r.gbps:.2f} | "
                    f"{r.frames_per_sec} | {r.vmhwm_kb:,} kB ({fmt_mb(r.vmhwm_kb)}) |"
                )
                for r in rows
            )
        else:
            lines.append("| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |")
            lines.append("| --- | ---: | ---: | ---: | ---: |")
            lines.extend(
                (
                    f"| `{r.scale}` | {r.bytes_count:,} | {r.elapsed_ms:.4f} | {r.gbps:.2f} | {r.vmhwm_kb:,} "
                    f"kB ({fmt_mb(r.vmhwm_kb)}) |"
                )
                for r in rows
            )

    lines.extend(
        [
            "",
            "## Reproduce",
            "",
            "```sh",
            "zig build-exe -OReleaseFast \\",
            "  --dep chat --dep stream --dep conversation \\",
            "  -Mroot=bench/scale.zig \\",
            "  -Mchat=src/chat.zig \\",
            "  --dep chat.zig=chat -Mnet=src/net.zig \\",
            "  --dep chat.zig=chat --dep net.zig=net -Mskill=src/skill.zig \\",
            "  --dep chat.zig=chat -Mstream=src/stream.zig \\",
            "  --dep chat.zig=chat --dep net.zig=net --dep skill.zig=skill -Mconversation=src/conversation.zig \\",
            "  -femit-bin=/tmp/bench-core-100b",
            # because: this is a reproduction command printed in Markdown
            "/tmp/bench-core-100b",  # noqa: S108
            "```",
            "",
            "[All tool benchmarks](README.md)",
            "",
        ]
    )
    return "\n".join(lines)


def render_index_md(
    tool_data: dict[str, list[SweepRow]],
    core_data: dict[str, list[SweepRow]],
    concurrent_data: ConcurrentSweep | None = None,
) -> str:
    n_tools = len(TOOL_META)
    lines = [
        "# Per-Tool & Core Engine 1 → 100B Benchmarks",
        "",
        (
            "Complete 12-order-of-magnitude (`1` → `100B` bytes, 10x steps) sweep results and charts "
            "for every built-in tool and core engine hotpath (`Zig 0.17.1`, `ReleaseFast`, `x86_64` "
            "Linux)."
        ),
        "",
        f"## Built-In Tools ({n_tools} Tools)",
        "",
        "| Tool | 100B Elapsed | 100B Steady-State | Peak Throughput | Flat / Peak `VmHWM` | Chart |",
        "| --- | ---: | ---: | ---: | ---: | --- |",
    ]
    for tname, _, _, _ in TOOL_META:
        rows = tool_data[tname]
        end_row = rows[-1]
        peak_row = max(rows, key=lambda r: r.gbps)
        min_kb = min(r.vmhwm_kb for r in rows)
        max_kb = max(r.vmhwm_kb for r in rows)
        mem_s = f"{fmt_mb(max_kb)} ({max_kb:,} kB)" if min_kb == max_kb else f"{fmt_mb(min_kb)} → {fmt_mb(max_kb)}"
        elapsed_s = (
            fmt_elapsed(end_row.elapsed_ms)
            if end_row.scale == "100B"
            else f"{fmt_elapsed(end_row.elapsed_ms)} ({end_row.scale})"
        )
        lines.append(
            f"| [`{tname}`]({tname}.md) | {elapsed_s} | {fmt_gbps(end_row.gbps)} | "
            f"{fmt_gbps(peak_row.gbps)} ({peak_row.scale}) | {mem_s} | "
            f"[`{tname}.svg`](../charts/tools/{tname}.svg) |"
        )

    if concurrent_data is not None:
        c_end = concurrent_data.rows[-1]
        c_peak = max(concurrent_data.rows, key=lambda r: r.agg_gbps)
        c_min_kb = min(r.vmhwm_kb for r in concurrent_data.rows)
        c_max_kb = max(r.vmhwm_kb for r in concurrent_data.rows)
        c_n = concurrent_data.num_tools
        lines.append(
            f"| [**All {c_n} concurrent** ({c_end.agg_label} agg)](concurrent-all.md) | "
            f"{fmt_elapsed(c_end.wall_ms)} | {fmt_gbps(c_end.agg_gbps)} (agg) | "
            f"{fmt_gbps(c_peak.agg_gbps)} ({c_peak.scale} / {c_peak.agg_label} agg) | "
            f"{fmt_mb(c_min_kb)} → {fmt_mb(c_max_kb)} ({c_n}t) | "
            "[`concurrent-all.svg`](../charts/tools/concurrent-all.svg) |"
        )

    lines.extend(
        [
            "",
            "## Core Engine Hotpaths (6 Kernels)",
            "",
            "See [Core Engine 1 → 100B Benchmarks](core.md) and [`core-100b.svg`](../charts/tools/core-100b.svg).",
            "",
            "| Kernel | 100B Elapsed | 100B Steady-State | Peak Throughput | Peak `VmHWM` |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
    )
    for kname, _, _, _ in CORE_META:
        rows = core_data[kname]
        end_row = rows[-1]
        peak_row = max(rows, key=lambda r: r.gbps)
        max_kb = max(r.vmhwm_kb for r in rows)
        lines.append(
            f"| [`{kname}`](core.md) | {fmt_elapsed(end_row.elapsed_ms)} | {fmt_gbps(end_row.gbps)} | "
            f"{fmt_gbps(peak_row.gbps)} ({peak_row.scale}) | {fmt_mb(max_kb)} ({max_kb:,} kB) |"
        )

    lines.extend(
        [
            "",
            "## Peak Resident Memory (`ReleaseSmall`, v0.62.0)",
            "",
            (
                "Measured via `make memory` and `bench/memory_all_features.py` (`x86_64` Linux, `Zig "
                "0.17.1`, `ReleaseSmall`):"
            ),
            "",
            "| Workload | v0.61.0 Peak RSS | v0.62.0 Peak RSS | Delta |",
            "| --- | ---: | ---: | ---: |",
            "| Default (1 frame) | 448 kB (0.44 MB) | **392 kB** (0.38 MB) | -12.5% |",
            "| Default (5,000 frames) | 576 kB (0.56 MB) | **520 kB** (0.51 MB) | -9.7% |",
            "| Default (50,000 frames) | 960 kB (0.94 MB) | **904 kB** (0.88 MB) | -5.8% |",
            "| All features enabled (1 frame) | 1,856 kB (1.81 MB) | **1,652 kB** (1.61 MB) | -11.0% |",
            "| All features enabled (5,000 frames) | 1,948 kB (1.90 MB) | **1,672 kB** (1.63 MB) | -14.2% |",
            "",
            "## Reproduce",
            "",
            "```sh",
            f"# Sweep all {n_tools} built-in tools (1 -> 100B, 10x steps)",
            "zig build bench-tools-sweep -Doptimize=ReleaseFast",
            "",
            "# Sweep a single tool",
            "zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit",
            "",
            "# Regenerate all charts and markdown subfiles from sweep logs",
            "python3 bench/gen_tool_docs.py",
            "```",
            "",
        ]
    )
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate per-tool benchmark SVGs and Markdown docs.")
    parser.add_argument("--tool-dir", type=pathlib.Path, default=pathlib.Path(tempfile.gettempdir()))
    parser.add_argument("--core-dir", type=pathlib.Path, default=pathlib.Path(tempfile.gettempdir()))
    parser.add_argument(
        "--concurrent-log",
        type=pathlib.Path,
        default=pathlib.Path(tempfile.gettempdir()) / "sweep-concurrent-10b.txt",
    )
    args = parser.parse_args()

    CHARTS_DIR.mkdir(parents=True, exist_ok=True)
    DOCS_DIR.mkdir(parents=True, exist_ok=True)

    tool_data: dict[str, list[SweepRow]] = {}
    for tname, color, kernel_name, desc in TOOL_META:
        log_path = args.tool_dir / f"sweep-tool-{tname}.txt"
        rows = parse_tool_log(log_path)
        tool_data[tname] = rows

        svg_path = CHARTS_DIR / f"{tname}.svg"
        svg_text = render_tool_svg(tname, color, kernel_name, rows)
        # because: validate only the SVG generated in memory by this renderer
        ET.fromstring(svg_text)  # noqa: S314
        svg_path.write_text(svg_text, encoding="utf-8")

        md_path = DOCS_DIR / f"{tname}.md"
        md_path.write_text(render_tool_md(tname, kernel_name, desc, rows), encoding="utf-8")

    concurrent_data: ConcurrentSweep | None = None
    svg_count = len(tool_data) + 1
    md_count = len(tool_data) + 2
    if args.concurrent_log and args.concurrent_log.exists():
        concurrent_data = parse_concurrent_log(args.concurrent_log)
        conc_svg_path = CHARTS_DIR / "concurrent-all.svg"
        conc_svg = render_concurrent_svg(concurrent_data)
        # because: validate only the SVG generated in memory by this renderer
        ET.fromstring(conc_svg)  # noqa: S314
        conc_svg_path.write_text(conc_svg, encoding="utf-8")
        (DOCS_DIR / "concurrent-all.md").write_text(render_concurrent_md(concurrent_data), encoding="utf-8")
        svg_count += 1
        md_count += 1

    core_data: dict[str, list[SweepRow]] = {}
    for kname, _, _, _ in CORE_META:
        log_path = args.core_dir / f"res_{kname}.txt"
        core_data[kname] = parse_core_log(log_path)

    core_svg_path = CHARTS_DIR / "core-100b.svg"
    core_svg = render_core_svg(core_data)
    # because: validate only the SVG generated in memory by this renderer
    ET.fromstring(core_svg)  # noqa: S314
    core_svg_path.write_text(core_svg, encoding="utf-8")

    (DOCS_DIR / "core.md").write_text(render_core_md(core_data), encoding="utf-8")
    (DOCS_DIR / "README.md").write_text(render_index_md(tool_data, core_data, concurrent_data), encoding="utf-8")

    print(f"Generated {svg_count} SVGs in {CHARTS_DIR}")
    print(f"Generated {md_count} Markdown files in {DOCS_DIR}")


if __name__ == "__main__":
    main()
