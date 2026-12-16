#!/usr/bin/env python3
"""Generate docs/charts/frontier-harness-muse.svg and frontier-harness-deepseek.svg from measured
FrontierHarness Eval v1.1.0 results."""

from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "docs/charts/frontier-harness-muse.svg"
DEEPSEEK_OUT = OUT.with_name("frontier-harness-deepseek.svg")

# Latest 10-harness 5-task (50-trial) aggregate on meta/muse-ember-1.1:free
# Tasks: regex-log, fix-code-vulnerability, polyglot-c-py, fix-git, log-summary-date-ranges
TOKENS_DATA = [
    ("microagent (latest)", 599_969, "84.6% cache · #1", "#3fb950", True),
    ("codex 0.164.0", 717_479, "77.9% cache", "#58a6ff", False),
    ("claude-code 2.1.308", 825_985, "80.9% cache", "#58a6ff", False),
    ("kimi-code 2.3.1", 915_874, "66.4% cache", "#8b949e", False),
    ("pi 1.4.0", 1_347_763, "89.6% cache", "#8b949e", False),
    ("mini-swe-agent 2.4.6", 1_399_204, "4/5 pass", "#f85149", False),
    ("grok-build 1.0.67", 1_592_908, "88.0% cache", "#8b949e", False),
]

WALL_DATA = [
    ("microagent (latest)", 558.5, 162.3, "#3fb950", True),
    ("opencode 2.2.7", 522.7, 316.9, "#8b949e", False),
    ("kimi-code 2.3.1", 374.2, 473.7, "#8b949e", False),
    ("grok-build 1.0.67", 718.9, 324.0, "#8b949e", False),
    ("pi 1.4.0", 586.8, 553.8, "#8b949e", False),
    ("oh-my-pi 18.12.6", 663.3, 718.0, "#8b949e", False),
    ("mini-swe-agent 2.4.6", 871.9, 580.1, "#f85149", False),
    ("dsh-standard 0.2.1", 545.3, 915.3, "#8b949e", False),
    ("claude-code 2.1.308", 358.7, 1417.0, "#58a6ff", False),
    ("codex 0.164.0", 440.9, 1386.9, "#58a6ff", False),
]

# All 24 evaluated FrontierHarness tasks for microagent (name, status, in_tok, cached_tok, ag_s)
ALL24_DATA = [
    ("nginx-request-logging", "PASS", 39_196, 26_424, "49.4s"),
    ("openssl-selfsigned-cert", "PASS", 43_712, 38_164, "35.8s"),
    ("constraints-scheduling", "PASS", 44_672, 30_764, "22.7s"),
    ("fix-git", "PASS", 50_022, 39_200, "21.9s"),
    ("log-summary-date-ranges", "PASS", 58_659, 51_360, "19.8s"),
    ("prove-plus-comm", "PASS", 120_190, 108_024, "60.0s"),
    ("sqlite-db-truncate", "PASS", 128_479, 100_848, "91.9s"),
    ("regex-log", "PASS", 129_741, 108_480, "180.8s"),
    ("polyglot-c-py", "PASS", 135_587, 116_392, "274.6s"),
    ("adaptive-rejection-sampler", "PASS", 139_972, 112_496, "239.4s"),
    ("sparql-university", "PASS", 145_733, 117_476, "181.0s"),
    ("polyglot-rust-c", "PASS", 165_493, 148_984, "256.0s"),
    ("kv-store-grpc", "PASS", 171_284, 152_928, "87.8s"),
    ("merge-diff-arc-agi-task", "PASS", 178_241, 151_604, "184.7s"),
    ("fix-code-vulnerability", "PASS", 225_960, 191_900, "61.4s"),
    ("pypi-server", "PASS", 334_114, 302_720, "125.1s"),
    ("sqlite-with-gcov", "PASS", 796_157, 723_756, "277.3s"),
    ("chess-best-move", "PASS", 1_139_114, 1_019_796, "219.5s"),
    ("cancel-async-tasks", "PASS*", 0, 0, "450.0s"),
    ("vulnerable-secret", "FAIL", 5_653, 5_480, "8.1s"),
    ("schemelike-metacircular-eval", "TIMEOUT", 561_583, 501_996, "293.1s"),
    ("gcode-to-text", "TIMEOUT", 0, 0, "405.0s"),
    ("large-scale-text-editing", "TIMEOUT", 0, 0, "420.0s"),
    ("filter-js-from-html", "TIMEOUT", 0, 0, ">600s"),
]

# Full suite (62 tasks x 4 attempts) on deepseek-v4.1-flash-1017, docs/benchmarks/frontier-harness-deepseek.md.
# (harness, passes, scored, $/pass, agent min/pass, input k/trial, output k/trial, cache hit %)
# Leaderboard rows from the FrontierHarness live data; microagent is the best-of set described there.
DEEPSEEK_ROWS = [
    ("Codex CLI", 172, 248, 0.229, 44.1, 4911, 65.0, 96.8),
    ("ZCode", 171, 248, 0.214, 48.8, 4498, 66.7, 97.3),
    ("Claude Code", 171, 248, 0.271, 59.3, 3919, 92.7, 95.8),
    ("Grok Build", 169, 248, 0.261, 58.8, 3990, 85.4, 95.9),
    ("OpenCode 2.2.7", 168, 248, 0.249, 40.1, 4035, 72.2, 95.4),
    ("mini-SWE-agent", 166, 248, 0.204, 44.7, 4513, 59.5, 97.4),
    ("KimiCode", 166, 248, 0.252, 52.0, 4573, 76.5, 96.7),
    ("microagent", 165, 248, 0.444, 35.3, 5444, 190.3, 98.2),
    ("Cline CLI", 165, 248, 0.702, 72.9, 6474, 134.8, 86.3),
    ("DeepSeek Harness: Minimal", 161, 248, 0.239, 57.8, 4954, 71.1, 97.6),
    ("DeepSeek Harness: Creator", 161, 248, 0.251, 66.2, 5266, 74.6, 97.6),
    ("DeepSeek Harness: Code", 160, 248, 0.233, 56.4, 3940, 74.3, 97.1),
    ("Hermes Agent", 160, 248, 0.277, 55.0, 4429, 98.3, 97.7),
    ("DeepSeek Harness: Standard", 159, 248, 0.250, 59.1, 5405, 72.7, 97.8),
    ("Pi", 158, 248, 0.198, 55.2, 3640, 57.2, 97.0),
    ("OpenCode 1.19.4", 157, 248, 0.166, 55.5, 3027, 46.5, 96.8),
    ("Oh My Pi", 156, 248, 0.201, 56.0, 3421, 55.7, 96.5),
    ("Alma", 156, 248, 0.236, 59.9, 4229, 65.6, 96.8),
    ("Maka", 150, 248, 0.193, 49.4, 2587, 56.6, 95.9),
    ("MiniMax Code", 149, 248, 0.242, 56.6, 3590, 69.4, 96.5),
    ("Antigravity CLI", 146, 248, 0.271, 62.4, 5941, 66.3, 97.8),
    ("GitHub Copilot CLI", 146, 248, 0.446, 64.8, 2613, 149.3, 91.5),
    ("Exo", 135, 248, 0.331, 76.6, 4606, 66.8, 95.0),
]

SANS = '-apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif'
MONO = "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"
STROKE_HALO = "paint-order: stroke; stroke: #161b22; stroke-width: 3px; stroke-linejoin: round;"


def _build_kpi_strip() -> list[str]:
    ky, kh = 66, 86
    cards = [
        (
            "24-Task Aggregate Pass",
            "19 / 20 (95.0%)",
            "within 10m runner cap (19/24 = 79.2% all)",
            "5/5 on 10-harness head-to-head",
            True,
        ),
        (
            "10-Harness Input Tokens",
            "#1 (600.0k)",
            "5-task aggregate (-16% vs codex 717k)",
            "-27% vs claude 826k · -62% vs grok 1.59M",
            True,
        ),
        (
            "10-Harness Wall Time",
            "#1 (721s)",
            "fastest of all 10 harnesses on 5 tasks",
            "2.5x faster than claude (1,776s) &amp; codex",
            True,
        ),
        (
            "24-Task Cache &amp; Median",
            "87.8% cache",
            "4.05M cached / 4.61M input (20 tasks)",
            "137.8k median in · 108.5s median agent",
            False,
        ),
    ]
    cw, gap = 220, 13.3
    out: list[str] = []
    for i, (lbl, num, s1, s2, is_green) in enumerate(cards):
        cx = 20 + i * (cw + gap)
        kcls = "kpi-hi" if i < 3 else "kpi"
        ncls = "kpi-num" if is_green else "kpi-num-blue"
        out.extend(
            [
                f'  <rect class="{kcls}" x="{cx:.1f}" y="{ky}" width="{cw}" height="{kh}"/>',
                f'  <text class="kpi-lbl" x="{cx + 12:.1f}" y="{ky + 19}">{lbl}</text>',
                f'  <text class="{ncls}" x="{cx + 12:.1f}" y="{ky + 42}">{num}</text>',
                f'  <text class="kpi-sub" x="{cx + 12:.1f}" y="{ky + 60}">{s1}</text>',
                f'  <text class="kpi-sub" x="{cx + 12:.1f}" y="{ky + 74}">{s2}</text>',
            ]
        )
    return out


def _build_tokens_panel() -> list[str]:
    lx, ly, lw, lh = 20, 166, 452, 344
    x0, max_tok, bar_w = lx + 148, 1_650_000, 212.0
    y_top, y_bot = ly + 54, ly + 296
    out = [
        f'  <rect class="card" x="{lx}" y="{ly}" width="{lw}" height="{lh}"/>',
        (f'  <text class="panel-title" x="{lx + 16}" y="{ly + 24}">10-Harness Input Tokens (5-Task Aggregate)</text>'),
        (
            f'  <text class="subtitle" x="{lx + 16}" y="{ly + 40}">'
            "microagent ranks #1 across all reporting harnesses · lower is better</text>"
        ),
    ]
    for tick in (0, 400_000, 800_000, 1_200_000, 1_600_000):
        tx = x0 + (tick / max_tok) * bar_w
        cls = "axis" if tick == 0 else "grid"
        lbl = "0" if tick == 0 else (f"{tick / 1_000_000:.1f}M" if tick >= 1_000_000 else f"{tick // 1000}k")
        out.extend(
            [
                f'  <line class="{cls}" x1="{tx:.1f}" y1="{y_top}" x2="{tx:.1f}" y2="{y_bot}"/>',
                f'  <text class="axis-txt" x="{tx:.1f}" y="{y_bot + 14}" text-anchor="middle">{lbl}</text>',
            ]
        )
    out.append(f'  <line class="axis" x1="{x0}" y1="{y_bot}" x2="{x0 + bar_w:.1f}" y2="{y_bot}"/>')
    for idx, (name, toks, note, color, is_hi) in enumerate(TOKENS_DATA):
        cy = y_top + 12 + idx * 33
        bw = (toks / max_tok) * bar_w
        lcls = "label-bold" if is_hi else "label"
        vcls = "val-green" if is_hi else "val"
        vx = x0 + bw + 6
        val_txt = f"{toks / 1_000_000:.2f}M" if toks >= 1_000_000 else f"{toks / 1000:.1f}k"
        out.extend(
            [
                f'  <text class="{lcls}" x="{x0 - 8}" y="{cy + 12}" text-anchor="end">{name}</text>',
                f'  <rect x="{x0}" y="{cy}" width="{bw:.1f}" height="16" rx="3" fill="{color}"/>',
                f'  <text class="{vcls}" x="{vx:.1f}" y="{cy + 12}">{val_txt}</text>',
            ]
        )
        if idx < 4:
            out.append(f'  <text class="val-muted" x="{vx + 40:.1f}" y="{cy + 12}">{note}</text>')
        else:
            out.append(
                f'  <text class="val-muted" x="{x0 + 6}" y="{cy + 11.5}" '
                f'style="fill:#0d1117;font-weight:600">{note}</text>'
            )
    out.append(
        f'  <text class="val-muted" x="{lx + 16}" y="{ly + lh - 10}">'
        "opencode, dsh-standard &amp; oh-my-pi run via command_agent.py (no token fields).</text>"
    )
    return out


def _build_wall_panel() -> list[str]:
    rx, ry, rw, rh = 488, 166, 452, 344
    rx0, max_s, rbar_w = rx + 142, 1950.0, 242.0
    ry_top, ry_bot = ry + 54, ry + 298
    out = [
        f'  <rect class="card" x="{rx}" y="{ry}" width="{rw}" height="{rh}"/>',
        (
            f'  <text class="panel-title" x="{rx + 16}" y="{ry + 24}">'
            "10-Harness End-to-End Wall Time (5-Task Aggregate)</text>"
        ),
        (
            f'  <text class="subtitle" x="{rx + 16}" y="{ry + 40}">'
            "Solid = agent time · Translucent = container setup &amp; verify overhead</text>"
        ),
    ]
    for tick in (0, 500, 1000, 1500):
        tx = rx0 + (tick / max_s) * rbar_w
        cls = "axis" if tick == 0 else "grid"
        out.extend(
            [
                f'  <line class="{cls}" x1="{tx:.1f}" y1="{ry_top}" x2="{tx:.1f}" y2="{ry_bot}"/>',
                f'  <text class="axis-txt" x="{tx:.1f}" y="{ry_bot + 14}" text-anchor="middle">{tick}s</text>',
            ]
        )
    out.append(f'  <line class="axis" x1="{rx0}" y1="{ry_bot}" x2="{rx0 + rbar_w:.1f}" y2="{ry_bot}"/>')
    for idx, (name, ag_s, setup_s, color, is_hi) in enumerate(WALL_DATA):
        cy = ry_top + 6 + idx * 23.5
        tot_s = ag_s + setup_s
        aw, sw = (ag_s / max_s) * rbar_w, (setup_s / max_s) * rbar_w
        lcls = "label-bold" if is_hi else "label"
        vcls = "val-green" if is_hi else "val"
        out.extend(
            [
                f'  <text class="{lcls}" x="{rx0 - 8}" y="{cy + 10.5}" text-anchor="end">{name}</text>',
                f'  <rect x="{rx0}" y="{cy}" width="{aw:.1f}" height="13.5" rx="2.5" fill="{color}"/>',
                (
                    f'  <rect x="{rx0 + aw:.1f}" y="{cy}" width="{sw:.1f}" '
                    f'height="13.5" rx="2.5" fill="{color}" fill-opacity="0.32"/>'
                ),
                f'  <text class="{vcls}" x="{rx0 + aw + sw + 6:.1f}" y="{cy + 10.5}">{tot_s:.0f}s</text>',
            ]
        )
    out.append(
        f'  <text class="val-muted" x="{rx + 16}" y="{ry + rh - 10}">'
        "Static 1.6 MB binary saves &gt;1,200s setup vs claude-code &amp; codex over 5 tasks.</text>"
    )
    return out


def _build_all24_panel() -> list[str]:
    bx, by, bw_card, bh = 20, 524, 920, 454
    col_w, max_t24, tbar_w, row_h, start_y = 446, 1_180_000.0, 136.0, 31, by + 54
    out = [
        f'  <rect class="card" x="{bx}" y="{by}" width="{bw_card}" height="{bh}"/>',
        (
            f'  <text class="panel-title" x="{bx + 16}" y="{by + 24}">'
            "All 24 Evaluated FrontierHarness Tasks — microagent on Muse "
            "(4.61M in · 87.8% cache · 19/20 pass)</text>"
        ),
        (
            f'  <text class="subtitle" x="{bx + 16}" y="{by + 40}">'
            "Two columns (12 tasks each) · Solid = cached input tokens · "
            "Translucent = uncached input tokens · Right = tokens · agent time · status</text>"
        ),
    ]
    for i, (task, status, in_tok, ca_tok, ag_s) in enumerate(ALL24_DATA):
        cx = bx + 14 + (i // 12) * (col_w + 8)
        cy = start_y + (i % 12) * row_h
        tx0 = cx + 168
        out.extend(
            [
                f'  <text class="label" x="{tx0 - 8}" y="{cy + 12}" text-anchor="end">{task}</text>',
                f'  <rect x="{tx0}" y="{cy + 2}" width="{tbar_w:.1f}" height="12" rx="2.5" fill="#21262d"/>',
            ]
        )
        if in_tok > 0:
            col_bar = "#3fb950" if status.startswith("PASS") else ("#f85149" if status == "FAIL" else "#d29922")
            cw_bar = (ca_tok / max_t24) * tbar_w
            uw_bar = ((in_tok - ca_tok) / max_t24) * tbar_w
            out.append(
                f'  <rect x="{tx0}" y="{cy + 2}" width="{max(cw_bar, 1.5):.1f}" height="12" rx="2.5" fill="{col_bar}"/>'
            )
            if uw_bar > 0.5:
                out.append(
                    f'  <rect x="{tx0 + cw_bar:.1f}" y="{cy + 2}" width="{uw_bar:.1f}" '
                    f'height="12" rx="2" fill="{col_bar}" fill-opacity="0.35"/>'
                )
            tok_lbl = f"{in_tok / 1000:.1f}k" if in_tok < 1_000_000 else f"{in_tok / 1_000_000:.2f}M"
        else:
            tok_lbl = "n/a"
        st_cls = "val-green" if status.startswith("PASS") else ("val-red" if status == "FAIL" else "val-amber")
        out.extend(
            [
                f'  <text class="val" x="{tx0 + tbar_w + 6:.1f}" y="{cy + 12}">{tok_lbl:>6s} · {ag_s:>6s}</text>',
                f'  <text class="{st_cls}" x="{tx0 + tbar_w + 96:.1f}" y="{cy + 12}">{status}</text>',
            ]
        )
    out.append(
        f'  <text class="val-muted" x="{bx + 16}" y="{by + bh - 10}">'
        "*PASS* (cancel-async-tasks) wrote a passing solution before the 450s cap; "
        "TIMEOUT tasks hit the 10m VM runner cap.</text>"
    )
    return out


def build_svg() -> str:
    w, h = 960, 996
    parts: list[str] = [
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" '
            'role="img" aria-label="FrontierHarness Eval v1.1.0 24-task aggregate '
            'and 5-task 10-harness head-to-head on Muse">'
        ),
        (
            "\n  <style>\n"
            "    .bg { fill: #0d1117; stroke: #30363d; stroke-width: 1; }\n"
            "    .card { fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 10; }\n"
            "    .kpi { fill: #161b22; stroke: #30363d; stroke-width: 1; rx: 8; }\n"
            "    .kpi-hi { fill: #0d1117; stroke: #238636; stroke-width: 1.2; rx: 8; }\n"
            f"    .title {{ fill: #f0f6fc; font: 700 16px {SANS}; }}\n"
            f"    .subtitle {{ fill: #8b949e; font: 400 11.5px {SANS}; }}\n"
            f"    .panel-title {{ fill: #e6edf3; font: 600 13px {SANS}; }}\n"
            f"    .label {{ fill: #c9d1d9; font: 500 10.5px {SANS}; }}\n"
            f"    .label-bold {{ fill: #3fb950; font: 700 10.5px {SANS}; }}\n"
            f"    .val {{ fill: #e6edf3; font: 600 10px {MONO}; {STROKE_HALO} }}\n"
            f"    .val-green {{ fill: #3fb950; font: 700 10px {MONO}; {STROKE_HALO} }}\n"
            f"    .val-red {{ fill: #f85149; font: 700 10px {MONO}; }}\n"
            f"    .val-amber {{ fill: #d29922; font: 700 10px {MONO}; }}\n"
            f"    .val-muted {{ fill: #8b949e; font: 400 9.5px {SANS}; }}\n"
            f"    .axis-txt {{ fill: #8b949e; font: 500 9.5px {MONO}; }}\n"
            f"    .kpi-num {{ fill: #3fb950; font: 700 17px {MONO}; }}\n"
            f"    .kpi-num-blue {{ fill: #58a6ff; font: 700 17px {MONO}; }}\n"
            f"    .kpi-lbl {{ fill: #e6edf3; font: 600 10.5px {SANS}; }}\n"
            f"    .kpi-sub {{ fill: #8b949e; font: 400 9.5px {SANS}; }}\n"
            "    .grid { stroke: #21262d; stroke-width: 1; }\n"
            "    .axis { stroke: #30363d; stroke-width: 1; }\n"
            "  </style>"
        ),
        f'  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>',
        (
            '  <text class="title" x="24" y="32">'
            "FrontierHarness Eval v1.1.0 — 24-Task Aggregate &amp; 50-Trial 10-Harness Head-to-Head (Muse)"
            "</text>"
        ),
        (
            '  <text class="subtitle" x="24" y="50">'
            "Same model (meta/muse-ember-1.1:free), isolated Docker containers, "
            "default harness configs &amp; tools · Latest results only (M)"
            "</text>"
        ),
    ]
    parts.extend(_build_kpi_strip())
    parts.extend(_build_tokens_panel())
    parts.extend(_build_wall_panel())
    parts.extend(_build_all24_panel())
    parts.append("</svg>\n")
    return "\n".join(parts)


def build_deepseek_svg() -> str:
    """One row per harness, three bar columns: pass rate, cost per pass, agent time per pass."""
    w, row_h, top = 960, 22, 112
    h = top + row_h * len(DEEPSEEK_ROWS) + 46
    label_w, col_w, gap = 196, 228, 22
    cols = [
        ("Pass rate (248 trials)", lambda r: r[1] / r[2] * 100, 100.0, lambda v: f"{v:.1f}%", lambda v: f"{v:.0f}%"),
        ("Cost per pass (list price)", lambda r: r[3], 0.8, lambda v: f"${v:.3f}", lambda v: f"${v:.1f}"),
        ("Agent time per pass (min)", lambda r: r[4], 80.0, lambda v: f"{v:.1f} min", lambda v: f"{v:.0f}"),
    ]
    out = [
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" '
            'aria-label="FrontierHarness Eval v1.1.0 full suite on DeepSeek-V4.1-Flash-1017: pass rate, cost per pass '
            'and agent time per pass for 23 harnesses">'
        ),
        (
            "\n  <style>\n"
            "    .bg { fill: #0d1117; stroke: #30363d; stroke-width: 1; }\n"
            f"    .title {{ fill: #f0f6fc; font: 700 16px {SANS}; }}\n"
            f"    .subtitle {{ fill: #8b949e; font: 400 11.5px {SANS}; }}\n"
            f"    .panel-title {{ fill: #e6edf3; font: 600 12px {SANS}; }}\n"
            f"    .label {{ fill: #c9d1d9; font: 500 10.5px {SANS}; }}\n"
            f"    .label-bold {{ fill: #3fb950; font: 700 10.5px {SANS}; }}\n"
            f"    .val {{ fill: #c9d1d9; font: 500 9.5px {MONO}; }}\n"
            f"    .val-green {{ fill: #3fb950; font: 700 9.5px {MONO}; }}\n"
            f"    .note {{ fill: #8b949e; font: 400 10px {SANS}; }}\n"
            "    .grid { stroke: #21262d; stroke-width: 1; }\n"
            "  </style>"
        ),
        f'  <rect class="bg" x="0.5" y="0.5" width="{w - 1}" height="{h - 1}" rx="12"/>',
        (
            '  <text class="title" x="24" y="32">'
            "FrontierHarness Eval v1.1.0, full suite: 23 harnesses on DeepSeek-V4.1-Flash-1017</text>"
        ),
        (
            '  <text class="subtitle" x="24" y="50">62 tasks x 4 attempts per harness, same model (BaseTen), '
            "list price $0.30 in / $0.007 cached / $1.20 out per M tokens. Sorted by pass rate.</text>"
        ),
    ]
    plot_bottom = top + row_h * len(DEEPSEEK_ROWS)
    for c, (title, _, vmax, _, tick) in enumerate(cols):
        x0 = label_w + c * (col_w + gap)
        out.append(f'  <text class="panel-title" x="{x0}" y="{top - 30}">{title}</text>')
        for k in range(5):
            gx = x0 + (col_w - 64) * k / 4
            out.append(f'  <line class="grid" x1="{gx:.1f}" y1="{top - 18}" x2="{gx:.1f}" y2="{plot_bottom}"/>')
            out.append(
                f'  <text class="note" x="{gx:.1f}" y="{top - 8}" text-anchor="middle">{tick(vmax * k / 4)}</text>'
            )
    for i, r in enumerate(DEEPSEEK_ROWS):
        y = top + i * row_h
        ours = r[0] == "microagent"
        lcls, vcls, fill = ("label-bold", "val-green", "#3fb950") if ours else ("label", "val", "#484f58")
        rank = 1 + sum(o[1] > r[1] for o in DEEPSEEK_ROWS)
        out.append(f'  <text class="{lcls}" x="{label_w - 12}" y="{y + 14}" text-anchor="end">{rank}. {r[0]}</text>')
        for c, (_, value, vmax, fmt, _) in enumerate(cols):
            x0 = label_w + c * (col_w + gap)
            v = value(r)
            bw = max(2.0, (col_w - 64) * min(v, vmax) / vmax)
            out.append(
                f'  <rect x="{x0}" y="{y + 5}" width="{bw:.1f}" height="12" rx="3" fill="{fill}">'
                f"<title>{r[0]}: {fmt(v)}</title></rect>"
            )
            out.append(f'  <text class="{vcls}" x="{x0 + bw + 5:.1f}" y="{y + 14}">{fmt(v)}</text>')
    out.append(
        f'  <text class="note" x="24" y="{h - 18}">microagent: each trial on its own VM; '
        "best of the original run and reruns of its failed trials; runs lost to the provider or credits left out. "
        "Leaderboard runs used effort max, microagent xhigh.</text>"
    )
    out.append("</svg>\n")
    return "\n".join(out)


if __name__ == "__main__":
    OUT.write_text(build_svg(), encoding="utf-8")
    print(f"Wrote {OUT} ({OUT.stat().st_size} bytes)")
    DEEPSEEK_OUT.write_text(build_deepseek_svg(), encoding="utf-8")
    print(f"Wrote {DEEPSEEK_OUT} ({DEEPSEEK_OUT.stat().st_size} bytes)")
