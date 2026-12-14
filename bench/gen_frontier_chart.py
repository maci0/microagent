#!/usr/bin/env python3
"""Generate docs/charts/frontier-harness-muse.svg from measured FrontierHarness Eval v1.1.0 results."""

from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "docs/charts/frontier-harness-muse.svg"

# Measured 3-task FrontierHarness Eval v1.1.0 totals on meta/muse-ember-1.1:free
# Tasks: regex-log, fix-code-vulnerability, polyglot-c-py (isolated Docker containers, default configs)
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

# Measured 3-task End-to-End Wall Time (agent_s, setup_and_verify_s) sorted by total wall time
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


def build_svg() -> str:
    w, h = 960, 560
    parts: list[str] = []
    parts.append(
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
        'role="img" aria-label="FrontierHarness Eval v1.1.0 10-harness comparison on Muse: '
        'microagent ranks #1 in input tokens (491.3k) and beats codex and claude-code by >400s in wall time">'
    )
    parts.append(
        """
  <style>
    .bg { fill: #0d1117; stroke: #30363d; stroke-width: 1; }
    .card { fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }
    .kpi { fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 8; }
    .kpi-hi { fill: #0d1117; stroke: #238636; stroke-width: 1.2; rx: 8; }
    .title { fill: #f0f6fc; font: 700 16px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .subtitle { fill: #8b949e; font: 400 11.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .panel-title { fill: #e6edf3; font: 600 13px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .label { fill: #c9d1d9; font: 500 11px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .label-bold { fill: #3fb950; font: 700 11px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .val { fill: #e6edf3; font: 600 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; paint-order: stroke; stroke: #161b22; stroke-width: 3.5px; stroke-linejoin: round; }
    .val-green { fill: #3fb950; font: 700 10.5px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; paint-order: stroke; stroke: #161b22; stroke-width: 3.5px; stroke-linejoin: round; }
    .val-muted { fill: #8b949e; font: 400 9.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .axis-txt { fill: #8b949e; font: 500 10px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .kpi-num { fill: #3fb950; font: 700 17px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .kpi-num-blue { fill: #58a6ff; font: 700 17px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
    .kpi-lbl { fill: #e6edf3; font: 600 10.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .kpi-sub { fill: #8b949e; font: 400 9.5px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
    .grid { stroke: #21262d; stroke-width: 1; }
    .axis { stroke: #30363d; stroke-width: 1; }
  </style>"""
    )

    parts.append(f'  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>')
    parts.append(
        '  <text class="title" x="24" y="32">FrontierHarness Eval v1.1.0 — 10-Harness Evaluation (Muse, Measured)</text>'
    )
    parts.append(
        '  <text class="subtitle" x="24" y="50">Same model (meta/muse-ember-1.1:free), isolated Docker containers, default harness configs &amp; tools · 3-task core subset + 18-task sweep</text>'
    )

    # LEFT PANEL: Total Input Tokens (3 tasks, lower is better)
    lx, ly, lw, lh = 20, 66, 452, 366
    parts.append(f'  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>')
    parts.append(f'  <text class="panel-title" x="{lx + 16}" y="{ly + 24}">Total Input Tokens (3 Tasks · lower is better)</text>')
    parts.append(f'  <text class="subtitle" x="{lx + 16}" y="{ly + 40}">microagent v0.66.0 ranks #1 across all reporting harnesses (-31% vs v0.64.0)</text>')

    x0 = lx + 148
    max_tok = 1_250_000
    bar_w = 212.0
    y_top = ly + 56
    y_bot = ly + 318
    for tick in (0, 300_000, 600_000, 900_000, 1_200_000):
        tx = x0 + (tick / max_tok) * bar_w
        cls = "axis" if tick == 0 else "grid"
        parts.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="{y_top}" x2="{tx:.1f}" y2="{y_bot}"/>')
        lbl = "0" if tick == 0 else f"{tick // 1000}k"
        parts.append(f'  <text class="axis-txt" x="{tx:.1f}" y="{y_bot + 14}" text-anchor="middle">{lbl}</text>')
    parts.append(f'  <line class="axis" x1="{x0}" y1="{y_bot}" x2="{x0 + bar_w:.1f}" y2="{y_bot}"/>')

    for idx, (name, toks, note, color, is_hi, is_dashed) in enumerate(TOKENS_DATA):
        cy = y_top + 10 + idx * 31
        bw = (toks / max_tok) * bar_w
        lcls = "label-bold" if is_hi else "label"
        parts.append(f'  <text class="{lcls}" x="{x0 - 8}" y="{cy + 12}" text-anchor="end">{name}</text>')
        dash_attr = ' fill-opacity="0.35" stroke="#d29922" stroke-width="1.2" stroke-dasharray="4 2"' if is_dashed else ""
        parts.append(f'  <rect x="{x0}" y="{cy}" width="{bw:.1f}" height="16" rx="3" fill="{color}"{dash_attr}/>')
        vcls = "val-green" if is_hi else "val"
        vx = x0 + bw + 6
        val_txt = f"{toks / 1000:.1f}k"
        parts.append(f'  <text class="{vcls}" x="{vx:.1f}" y="{cy + 12}">{val_txt}</text>')
        if idx < 4:
            parts.append(f'  <text class="val-muted" x="{vx + 40:.1f}" y="{cy + 12}">{note}</text>')
        else:
            # Place note inside bar so it never approaches the right card border
            parts.append(f'  <text class="val-muted" x="{x0 + 6}" y="{cy + 11.5}" style="fill:#0d1117;font-weight:600">{note}</text>')

    parts.append(
        f'  <text class="val-muted" x="{lx + 16}" y="{ly + lh - 10}">*v0.64.0: 2 tasks (1 timeout); opencode/dsh/oh-my-pi omit token fields.</text>'
    )

    # RIGHT PANEL: End-to-End Total Wall Time (Agent + Setup/Verify stacked)
    rx, ry, rw, rh = 488, 66, 452, 366
    parts.append(f'  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>')
    parts.append(f'  <text class="panel-title" x="{rx + 16}" y="{ry + 24}">End-to-End Wall Time (3 Tasks · lower is better)</text>')
    parts.append(f'  <text class="subtitle" x="{rx + 16}" y="{ry + 40}">Solid = agent time · Translucent = container setup &amp; verify overhead</text>')

    rx0 = rx + 144
    max_s = 1150.0
    rbar_w = 240.0
    ry_top = ry + 56
    ry_bot = ry + 324
    for tick in (0, 250, 500, 750, 1000):
        tx = rx0 + (tick / max_s) * rbar_w
        cls = "axis" if tick == 0 else "grid"
        parts.append(f'  <line class="{cls}" x1="{tx:.1f}" y1="{ry_top}" x2="{tx:.1f}" y2="{ry_bot}"/>')
        parts.append(f'  <text class="axis-txt" x="{tx:.1f}" y="{ry_bot + 14}" text-anchor="middle">{tick}s</text>')
    parts.append(f'  <line class="axis" x1="{rx0}" y1="{ry_bot}" x2="{rx0 + rbar_w:.1f}" y2="{ry_bot}"/>')

    for idx, (name, ag_s, setup_s, color, is_hi) in enumerate(WALL_DATA):
        cy = ry_top + 4 + idx * 24
        tot_s = ag_s + setup_s
        aw = (ag_s / max_s) * rbar_w
        sw = (setup_s / max_s) * rbar_w
        lcls = "label-bold" if is_hi else "label"
        parts.append(f'  <text class="{lcls}" x="{rx0 - 8}" y="{cy + 11}" text-anchor="end">{name}</text>')
        parts.append(f'  <rect x="{rx0}" y="{cy}" width="{aw:.1f}" height="14" rx="2.5" fill="{color}"/>')
        parts.append(
            f'  <rect x="{rx0 + aw:.1f}" y="{cy}" width="{sw:.1f}" height="14" rx="2.5" fill="{color}" fill-opacity="0.32"/>'
        )
        vcls = "val-green" if is_hi else "val"
        parts.append(f'  <text class="{vcls}" x="{rx0 + aw + sw + 6:.1f}" y="{cy + 11}">{tot_s:.0f}s</text>')

    parts.append(
        f'  <text class="val-muted" x="{rx + 16}" y="{ry + rh - 10}">Static 1.6 MB binary saves ~600s setup vs claude-code (731s) &amp; codex (684s).</text>'
    )

    # BOTTOM KPI STRIP (4 cards)
    ky, kh = 448, 92
    cards = [
        ("#1 Input Tokens", "491.3k", "3-task core (#1 of 10 harnesses)", "541.3k on 4 tasks vs codex 604k / claude 700k", True),
        ("5-Task Top-3 Pass", "5 / 5", "100% pass (vs claude 5/5, codex 4/5)", "fix-git: 21.9s / 50.0k in (#1 every metric)", True),
        ("End-to-End Speed", "2.2x–2.3x", "faster wall time vs claude &amp; codex", "660s (4 tasks) vs claude 1,460s / codex 1,506s", False),
        ("18-Task Sweep", "14 / 15", "93.3% pass within 10-min runner cap", "polyglot-rust-c 0→1.0 after stream-retry fix", False),
    ]
    cw = 220
    gap = 13.3
    for i, (lbl, num, s1, s2, is_green) in enumerate(cards):
        cx = 20 + i * (cw + gap)
        kcls = "kpi-hi" if i == 0 else "kpi"
        ncls = "kpi-num" if is_green else "kpi-num-blue"
        parts.append(f'  <rect class="{kcls}" x="{cx:.1f}" y="{ky}" width="{cw}" height="{kh}"/>')
        parts.append(f'  <text class="kpi-lbl" x="{cx + 14:.1f}" y="{ky + 20}">{lbl}</text>')
        parts.append(f'  <text class="{ncls}" x="{cx + 14:.1f}" y="{ky + 44}">{num}</text>')
        parts.append(f'  <text class="kpi-sub" x="{cx + 14:.1f}" y="{ky + 63}">{s1}</text>')
        parts.append(f'  <text class="kpi-sub" x="{cx + 14:.1f}" y="{ky + 78}">{s2}</text>')

    parts.append("</svg>\n")
    return "\n".join(parts)


if __name__ == "__main__":
    OUT.write_text(build_svg(), encoding="utf-8")
    print(f"Wrote {OUT} ({OUT.stat().st_size} bytes)")
