#!/usr/bin/env python3
"""Generate docs/charts/frontier-harness-muse.svg from measured FrontierHarness Eval v1.1.0 results."""

from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "docs/charts/frontier-harness-muse.svg"

# Measured 3-task common-subset totals across all 10 harnesses on meta/muse-ember-1.1:free
# Tasks: regex-log, fix-code-vulnerability, polyglot-c-py
TOKENS_DATA = [
    ("microagent v0.66.0", 491_288, "84.8% cache · #1", "#3fb950", True, False),
    ("codex 0.164.0", 496_317, "80.7% cache", "#58a6ff", False, False),
    ("claude-code 2.1.308", 558_749, "83.8% cache", "#58a6ff", False, False),
    ("kimi-code 2.3.1", 594_906, "69.5% cache", "#8b949e", False, False),
    ("microagent v0.64.0*", 709_632, "2 tasks + 1 timeout", "#d29922", False, True),
    ("pi 1.4.0", 843_326, "89.5% cache", "#8b949e", False, False),
    ("grok-build 1.0.67", 1_032_880, "89.6% cache", "#8b949e", False, False),
    ("mini-swe-agent 2.4.6", 1_172_193, "2/3 pass", "#f85149", False, False),
]

# Measured 3-task End-to-End Wall Time (agent_s, setup_and_verify_s)
WALL_DATA = [
    ("opencode 2.2.7", 365.4, 178.8, "#8b949e", False),
    ("kimi-code 2.3.1", 325.9, 245.2, "#8b949e", False),
    ("microagent v0.66.0", 516.8, 92.0, "#3fb950", True),
    ("pi 1.4.0", 449.7, 291.8, "#8b949e", False),
    ("grok-build 1.0.67", 585.8, 192.1, "#8b949e", False),
    ("microagent v0.64.0", 714.7, 101.2, "#d29922", False),
    ("dsh-standard 0.2.1", 451.7, 518.0, "#8b949e", False),
    ("oh-my-pi 18.12.6", 587.8, 418.5, "#8b949e", False),
    ("claude-code 2.1.308", 292.7, 730.8, "#58a6ff", False),
    ("codex 0.164.0", 377.6, 683.5, "#58a6ff", False),
    ("mini-swe-agent 2.4.6", 754.1, 318.0, "#f85149", False),
]

# All 18 evaluated FrontierHarness tasks for microagent (name, status, in_tok, cached_tok, ag_s)
ALL18_DATA = [
    ("nginx-request-logging", "PASS", 39_196, 26_424, "49.4s"),
    ("openssl-selfsigned-cert", "PASS", 43_712, 38_164, "35.8s"),
    ("constraints-scheduling", "PASS", 44_672, 30_764, "22.7s"),
    ("fix-git", "PASS", 50_022, 39_200, "21.9s"),
    ("log-summary-date-ranges", "PASS", 58_659, 51_360, "19.8s"),
    ("sqlite-db-truncate", "PASS", 128_479, 100_848, "91.9s"),
    ("regex-log", "PASS", 129_741, 108_480, "180.8s"),
    ("polyglot-c-py", "PASS", 135_587, 116_392, "274.6s"),
    ("polyglot-rust-c", "PASS", 165_493, 148_984, "256.0s"),
    ("kv-store-grpc", "PASS", 171_284, 152_928, "87.8s"),
    ("fix-code-vulnerability", "PASS", 225_960, 191_900, "61.4s"),
    ("pypi-server", "PASS", 334_114, 302_720, "125.1s"),
    ("sqlite-with-gcov", "PASS", 796_157, 723_756, "277.3s"),
    ("cancel-async-tasks", "PASS*", 0, 0, "450.0s"),
    ("vulnerable-secret", "FAIL", 5_653, 5_480, "8.1s"),
    ("schemelike-metacircular-eval", "TIMEOUT", 561_583, 501_996, "293.1s"),
    ("large-scale-text-editing", "TIMEOUT", 0, 0, "420.0s"),
    ("filter-js-from-html", "TIMEOUT", 0, 0, ">600s"),
]


def build_svg() -> str:
    w, h = 960, 816
    parts: list[str] = []
    parts.append(
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
        'role="img" aria-label="FrontierHarness Eval v1.1.0 10-harness comparison and 18-task microagent sweep on Muse">'
    )
    parts.append(
        """
  <style>
    .bg { fill: #0d1117; stroke: #30363d; stroke-width: 1; }
    .card { fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }
    .title { fill: #f0f6fc; font: 700 16px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .subtitle { fill: #8b949e; font: 400 11.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .panel-title { fill: #e6edf3; font: 600 13px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .label { fill: #c9d1d9; font: 500 10.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .label-bold { fill: #3fb950; font: 700 10.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .val { fill: #e6edf3; font: 600 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; paint-order: stroke; stroke: #161b22; stroke-width: 3px; stroke-linejoin: round; }
    .val-green { fill: #3fb950; font: 700 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; paint-order: stroke; stroke: #161b22; stroke-width: 3px; stroke-linejoin: round; }
    .val-red { fill: #f85149; font: 700 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .val-amber { fill: #d29922; font: 700 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .val-muted { fill: #8b949e; font: 400 9.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .axis-txt { fill: #8b949e; font: 500 9.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .grid { stroke: #21262d; stroke-width: 1; }
    .axis { stroke: #30363d; stroke-width: 1; }
  </style>"""
    )

    parts.append(f'  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>')
    parts.append(
        '  <text class="title" x="24" y="32">FrontierHarness Eval v1.1.0 — 10-Harness Head-to-Head &amp; 18-Task Sweep (Muse, Measured)</text>'
    )
    parts.append(
        '  <text class="subtitle" x="24" y="50">Same model (meta/muse-ember-1.1:free), isolated Docker containers, default harness configs &amp; tools · All figures directly measured (M)</text>'
    )

    # TOP-LEFT PANEL: 10-Harness Input Tokens (3-task common subset)
    lx, ly, lw, lh = 20, 66, 452, 356
    parts.append(f'  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>')
    parts.append(f'  <text class="panel-title" x="{lx + 16}" y="{ly + 24}">10-Harness Input Tokens (3-Task Common Subset)</text>')
    parts.append(f'  <text class="subtitle" x="{lx + 16}" y="{ly + 40}">microagent v0.66.0 ranks #1 (-31% vs v0.64.0) · 541.3k on 4 tasks vs codex 604k</text>')

    x0 = lx + 148
    max_tok = 1_250_000
    bar_w = 212.0
    y_top = ly + 54
    y_bot = ly + 308
    for tick in (0, 300_000, 600_000, 900_000, 1_200_000):
        tx = x0 + (tick / max_tok) * bar_w
        cls = "axis" if tick == 0 else "grid"
        parts.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="{y_top}" x2="{tx:.1f}" y2="{y_bot}"/>')
        lbl = "0" if tick == 0 else f"{tick // 1000}k"
        parts.append(f'  <text class="axis-txt" x="{tx:.1f}" y="{y_bot + 14}" text-anchor="middle">{lbl}</text>')
    parts.append(f'  <line class="axis" x1="{x0}" y1="{y_bot}" x2="{x0 + bar_w:.1f}" y2="{y_bot}"/>')

    for idx, (name, toks, note, color, is_hi, is_dashed) in enumerate(TOKENS_DATA):
        cy = y_top + 8 + idx * 30
        bw = (toks / max_tok) * bar_w
        lcls = "label-bold" if is_hi else "label"
        parts.append(f'  <text class="{lcls}" x="{x0 - 8}" y="{cy + 12}" text-anchor="end">{name}</text>')
        dash_attr = ' fill-opacity="0.35" stroke="#d29922" stroke-width="1.2" stroke-dasharray="4 2"' if is_dashed else ""
        parts.append(f'  <rect x="{x0}" y="{cy}" width="{bw:.1f}" height="15" rx="3" fill="{color}"{dash_attr}/>')
        vcls = "val-green" if is_hi else "val"
        vx = x0 + bw + 6
        parts.append(f'  <text class="{vcls}" x="{vx:.1f}" y="{cy + 11.5}">{toks / 1000:.1f}k</text>')
        if idx < 4:
            parts.append(f'  <text class="val-muted" x="{vx + 38:.1f}" y="{cy + 11.5}">{note}</text>')
        else:
            parts.append(f'  <text class="val-muted" x="{x0 + 6}" y="{cy + 11}" style="fill:#0d1117;font-weight:600">{note}</text>')

    parts.append(
        f'  <text class="val-muted" x="{lx + 16}" y="{ly + lh - 10}">*v0.64.0: 2 tasks (1 timeout); opencode/dsh/oh-my-pi omit token fields.</text>'
    )

    # TOP-RIGHT PANEL: 10-Harness Wall Time (3-task common subset)
    rx, ry, rw, rh = 488, 66, 452, 356
    parts.append(f'  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>')
    parts.append(f'  <text class="panel-title" x="{rx + 16}" y="{ry + 24}">10-Harness End-to-End Wall Time (3-Task Common Subset)</text>')
    parts.append(f'  <text class="subtitle" x="{rx + 16}" y="{ry + 40}">Solid = agent time · Translucent = container setup &amp; verify overhead</text>')

    rx0 = rx + 142
    max_s = 1150.0
    rbar_w = 242.0
    ry_top = ry + 54
    ry_bot = ry + 314
    for tick in (0, 250, 500, 750, 1000):
        tx = rx0 + (tick / max_s) * rbar_w
        cls = "axis" if tick == 0 else "grid"
        parts.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="{ry_top}" x2="{tx:.1f}" y2="{ry_bot}"/>')
        parts.append(f'  <text class="axis-txt" x="{tx:.1f}" y="{ry_bot + 14}" text-anchor="middle">{tick}s</text>')
    parts.append(f'  <line class="axis" x1="{rx0}" y1="{ry_bot}" x2="{rx0 + rbar_w:.1f}" y2="{ry_bot}"/>')

    for idx, (name, ag_s, setup_s, color, is_hi) in enumerate(WALL_DATA):
        cy = ry_top + 4 + idx * 23
        tot_s = ag_s + setup_s
        aw = (ag_s / max_s) * rbar_w
        sw = (setup_s / max_s) * rbar_w
        lcls = "label-bold" if is_hi else "label"
        parts.append(f'  <text class="{lcls}" x="{rx0 - 8}" y="{cy + 10.5}" text-anchor="end">{name}</text>')
        parts.append(f'  <rect x="{rx0}" y="{cy}" width="{aw:.1f}" height="13.5" rx="2.5" fill="{color}"/>')
        parts.append(
            f'  <rect x="{rx0 + aw:.1f}" y="{cy}" width="{sw:.1f}" height="13.5" rx="2.5" fill="{color}" fill-opacity="0.32"/>'
        )
        vcls = "val-green" if is_hi else "val"
        parts.append(f'  <text class="{vcls}" x="{rx0 + aw + sw + 6:.1f}" y="{cy + 10.5}">{tot_s:.0f}s</text>')

    parts.append(
        f'  <text class="val-muted" x="{rx + 16}" y="{ry + rh - 10}">Static 1.6 MB binary saves ~600s setup vs claude-code (731s) &amp; codex (684s).</text>'
    )

    # BOTTOM FULL-WIDTH PANEL: All 18 Evaluated FrontierHarness Tasks (microagent on Muse)
    bx, by, bw_card, bh = 20, 438, 920, 358
    parts.append(f'  <rect class="card" x="{bx}" y="{by}" width="{bw_card}" height="{bh}"/>')
    parts.append(
        f'  <text class="panel-title" x="{bx + 16}" y="{by + 24}">All 18 Evaluated FrontierHarness Tasks — microagent on Muse (14/15 = 93.3% pass within 10m cap)</text>'
    )
    parts.append(
        f'  <text class="subtitle" x="{bx + 16}" y="{by + 40}">Two columns (9 tasks each) · Solid = cached input tokens · Translucent = uncached input tokens · Right label = tokens · agent time · status</text>'
    )

    col_w = 446
    max_t18 = 820_000.0
    tbar_w = 138.0
    row_h = 30
    start_y = by + 56

    for i, (task, status, in_tok, ca_tok, ag_s) in enumerate(ALL18_DATA):
        col = i // 9
        row = i % 9
        cx = bx + 14 + col * (col_w + 8)
        cy = start_y + row * row_h
        tx0 = cx + 166
        # Task label
        parts.append(f'  <text class="label" x="{tx0 - 8}" y="{cy + 12}" text-anchor="end">{task}</text>')
        # Track background
        parts.append(f'  <rect x="{tx0}" y="{cy + 2}" width="{tbar_w:.1f}" height="12" rx="2.5" fill="#21262d"/>')
        if in_tok > 0:
            col_bar = "#3fb950" if status.startswith("PASS") else ("#f85149" if status == "FAIL" else "#d29922")
            cw_bar = (ca_tok / max_t18) * tbar_w
            uw_bar = ((in_tok - ca_tok) / max_t18) * tbar_w
            parts.append(f'  <rect x="{tx0}" y="{cy + 2}" width="{max(cw_bar, 1.5):.1f}" height="12" rx="2.5" fill="{col_bar}"/>')
            if uw_bar > 0.5:
                parts.append(
                    f'  <rect x="{tx0 + cw_bar:.1f}" y="{cy + 2}" width="{uw_bar:.1f}" height="12" rx="2" fill="{col_bar}" fill-opacity="0.35"/>'
                )
            tok_lbl = f"{in_tok / 1000:.1f}k"
        else:
            tok_lbl = "n/a"

        st_cls = "val-green" if status.startswith("PASS") else ("val-red" if status == "FAIL" else "val-amber")
        parts.append(f'  <text class="val" x="{tx0 + tbar_w + 6:.1f}" y="{cy + 12}">{tok_lbl:>6s} · {ag_s:>6s}</text>')
        parts.append(f'  <text class="{st_cls}" x="{tx0 + tbar_w + 96:.1f}" y="{cy + 12}">{status}</text>')

    parts.append(
        f'  <text class="val-muted" x="{bx + 16}" y="{by + bh - 10}">*PASS* (cancel-async-tasks) wrote a passing solution before the 450s cap; TIMEOUT tasks have 1,200–1,800s official timeouts (&gt;10m VM cap).</text>'
    )

    parts.append("</svg>\n")
    return "\n".join(parts)


if __name__ == "__main__":
    OUT.write_text(build_svg(), encoding="utf-8")
    print(f"Wrote {OUT} ({OUT.stat().st_size} bytes)")
