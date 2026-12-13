"""Convert a Valgrind Callgrind output file into an interactive SVG flamegraph
and print the top self and inclusive instruction hotspots.

Usage:
    python3 bench/flamegraph.py <callgrind.out> <out.svg> [--title "..."]
"""

from __future__ import annotations

import argparse
import collections
import html
import re
import xml.etree.ElementTree as ET
from pathlib import Path

Fn = int | str


# because: keep the Callgrind record cases in one pass
def parse_callgrind(path: str) -> tuple[dict[Fn, str], dict[Fn, int], dict[Fn, dict[Fn, int]], int]:  # noqa: C901, PLR0912
    fn_names: dict[int | str, str] = {}
    self_cost: dict[int | str, int] = collections.defaultdict(int)
    edges: dict[int | str, dict[int | str, int]] = collections.defaultdict(lambda: collections.defaultdict(int))
    total_ir = 0
    cur_fn: int | str | None = None
    pending_cfn: int | str | None = None

    with Path(path).open(encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("summary:"):
                total_ir = int(line.split()[1])
            elif line.startswith("fn="):
                val = line[3:]
                m = re.match(r"\((\d+)\)\s*(.*)", val)
                if m:
                    fid, name = int(m.group(1)), m.group(2)
                    if name:
                        fn_names[fid] = name
                    cur_fn = fid
                else:
                    cur_fn = val
                    fn_names[cur_fn] = val
                pending_cfn = None
            elif line.startswith("cfn="):
                val = line[4:]
                m = re.match(r"\((\d+)\)\s*(.*)", val)
                if m:
                    fid, name = int(m.group(1)), m.group(2)
                    if name:
                        fn_names[fid] = name
                    pending_cfn = fid
                else:
                    pending_cfn = val
                    fn_names[pending_cfn] = val
            elif line.startswith("calls="):
                continue
            elif line[0].isdigit() or line[0] in "+-*":
                parts = line.split()
                if len(parts) >= 2 and parts[-1].isdigit():
                    ir = int(parts[-1])
                    if pending_cfn is not None and cur_fn is not None:
                        edges[cur_fn][pending_cfn] += ir
                        pending_cfn = None
                    elif cur_fn is not None:
                        self_cost[cur_fn] += ir
    return fn_names, self_cost, edges, total_ir


def short_name(fn_names: dict, fid: int | str) -> str:
    n = fn_names.get(fid, str(fid))
    n = re.sub(r"DebugAllocator\(\.\{[^}]+\}\)", "DebugAllocator(...)", n)
    n = re.sub(r"ArrayHashMapUnmanaged\([^)]+\)", "ArrayHashMap(...)", n)
    n = re.sub(r"Custom\([^)]+\)", "Custom(...)", n)
    return re.sub(r"__func_\d+", "", n)


# because: the chart layers share one coordinate system and draw in order
def main() -> int:  # noqa: C901, PLR0912, PLR0915
    ap = argparse.ArgumentParser()
    ap.add_argument("callgrind_out")
    ap.add_argument("svg_out")
    ap.add_argument("--title", default="CPU Instruction Flamegraph (Valgrind Callgrind)")
    ap.add_argument("--subtitle", default=None)
    ap.add_argument("--min-pct", type=float, default=0.2)
    args = ap.parse_args()

    fn_names, self_cost, edges, total_ir = parse_callgrind(args.callgrind_out)
    print(f"Total retired instructions (Ir): {total_ir:,}")
    print("\nTop 15 SELF hotspots:")
    for fid, ir in sorted(self_cost.items(), key=lambda x: -x[1])[:15]:
        print(f"  {ir:10,d}  ({100.0 * ir / max(total_ir, 1):5.2f}%)  {short_name(fn_names, fid)}")

    in_edge_sum: dict[int | str, int] = collections.defaultdict(int)
    for d in edges.values():
        for cid, cir in d.items():
            in_edge_sum[cid] += cir

    def incl(fid: int | str) -> int:
        return self_cost[fid] + sum(edges[fid].values())

    all_nodes = set(edges.keys()) | set(self_cost.keys())
    # Include both true call-graph roots (in_edge_sum == 0) and thread entry points
    # (e.g. clone()) whose inclusive Ir exceeds incoming caller Ir.
    root_entries = []
    for fn in all_nodes:
        excess = incl(fn) - in_edge_sum[fn]
        if excess > 0:
            root_entries.append((fn, excess))
    root_entries.sort(key=lambda x: -x[1])

    width, pad, row_h, row_gap = 1160, 18, 21, 1.5
    bars: list[tuple[int, int, int, str, int]] = [(0, 0, total_ir, "all", total_ir)]
    min_ir = total_ir * (args.min_pct / 100.0)

    def layout(fid: int | str, depth: int, x0: int, span_ir: int, visited: frozenset) -> None:
        if span_ir <= 0 or depth > 24:
            return
        bars.append((depth, x0, x0 + span_ir, short_name(fn_names, fid), span_ir))
        if fid in visited:
            return
        nxt = visited | {fid}
        cx = x0
        for cid, cir in sorted(edges[fid].items(), key=lambda x: -x[1]):
            if cir < min_ir:
                continue
            use = min(cir, (x0 + span_ir) - cx)
            if use <= 0:
                break
            layout(cid, depth + 1, cx, use, nxt)
            cx += use

    rx = 0
    for r, r_ir in root_entries:
        if r_ir < min_ir:
            continue
        use = min(r_ir, total_ir - rx)
        if use <= 0:
            break
        layout(r, 1, rx, use, frozenset())
        rx += use

    rem = total_ir - rx
    if rem >= min_ir:
        bars.append((1, rx, total_ir, "(other / runtime & syscalls)", rem))

    max_depth = max((b[0] for b in bars), default=0)
    top_margin = 76
    bottom_margin = 20
    step = row_h + row_gap
    height = round(top_margin + (max_depth + 1) * step + bottom_margin)
    scale = (width - 2 * pad) / max(total_ir, 1)

    def warm_color(name: str) -> tuple[str, str]:
        if name == "all":
            return "#d29922", "#0d1117"
        if name.startswith("(other"):
            return "#484f58", "#e6edf3"
        h = sum(ord(c) * (i + 1) for i, c in enumerate(name)) % 100
        # Keep luminance high enough for crisp dark-ink monospace readability.
        if name.startswith(("http.", "Io.", "Thread.", "os.linux.")):
            r = 225 + (h % 28)
            g = 128 + ((h * 5) % 62)
            b = 88 + ((h * 3) % 34)
        else:
            r = 232 + (h % 23)
            g = 148 + ((h * 7) % 66)
            b = 62 + ((h * 3) % 34)
        return f"rgb({r},{g},{b})", "#0d1117"

    subtitle = args.subtitle or (
        f"Valgrind Callgrind (Ir = {total_ir:,} retired instructions). Hover any frame for exact Ir & %."
    )

    svg = [
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {height}" width="{width}" '
            f'height="{height}" role="img" aria-label="{html.escape(args.title)}">\n'
            "  <style>\n"
            "    .bg { fill: #0d1117; stroke: #30363d; stroke-width: 1; }\n"
            "    .title "
            "{ fill: #f0f6fc; font: 700 15.5px -apple-system, BlinkMacSystemFont, "
            '"Segoe UI", Helvetica, Arial, sans-serif; }\n'
            "    .sub { fill: #8b949e; font: 400 12px -apple-system, BlinkMacSystemFont, "
            '"Segoe UI", Helvetica, Arial, sans-serif; }\n'
            "    .frame rect { stroke: #0d1117; stroke-width: 0.9; rx: 2.5; }\n"
            "    .frame:hover rect { stroke: #f0f6fc; stroke-width: 1.3; }\n"
            "    .ftxt "
            "{ font: 600 11px ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; pointer-events: none; }\n"
            "  </style>\n"
            f'  <rect class="bg" x="0.5" y="0.5" width="{width - 1}" height="{height - 1}" rx="12"/>\n'
            f'  <text class="title" x="{pad}" y="32">{html.escape(args.title)}</text>\n'
            f'  <text class="sub" x="{pad}" y="52">{html.escape(subtitle)}</text>\n'
        )
    ]
    base_y = height - bottom_margin - row_h
    for depth, x0, x1, name, ir in bars:
        px = pad + x0 * scale
        pw = max(1.0, (x1 - x0) * scale)
        py = base_y - depth * step
        pct = 100.0 * ir / max(total_ir, 1)
        max_chars = int((pw - 10) / 6.8)
        display = f"{name} ({pct:.1f}%)" if depth == 1 and pw >= 160 else name
        if len(display) > max_chars and display != name:
            display = name
        label = (display if len(display) <= max_chars else display[: max_chars - 1] + "…") if max_chars >= 4 else ""
        fill, ink = warm_color(name)
        svg.append(
            f'  <g class="frame"><title>{html.escape(name)} ({ir:,} Ir, {pct:.2f}%)</title>'
            f'<rect x="{px:.1f}" y="{py:.1f}" width="{pw:.1f}" height="{row_h}" fill="{fill}"/>'
        )
        if label:
            svg.append(
                f'<text class="ftxt" fill="{ink}" x="{px + 5:.1f}" y="{py + 14.5:.1f}">{html.escape(label)}</text>'
            )
        svg.append("</g>\n")
    svg.append("</svg>\n")
    out = "".join(svg)
    with Path(args.svg_out).open("w", encoding="utf-8") as f:
        f.write(out)
    # because: validate only the SVG generated in memory by this renderer
    ET.fromstring(out)  # noqa: S314
    print(f"Wrote {args.svg_out} ({len(bars)} frames, depth {max_depth + 1})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
