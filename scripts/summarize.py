#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
"""Print what a recorded trace says about the game, without opening a viewer.

    summarize.py TRACE [--frame NAME] [--budget-ms 16.7] [--worst 5]
                       [--categories game,ai] [--trace-processor PATH]

Always: each slice name with its count, total, median, 95th percentile and
longest, and each counter with its range.

With --frame NAME, where NAME is the slice the game wraps a frame's work in:
how many of those ran over the budget, and for the worst few, which slices
inside them took the time.

It asks Perfetto's trace_processor_shell, found through --trace-processor,
$TRACE_PROCESSOR, this repository's .cache/tools (scripts/fetch_tools.sh) or
PATH.
"""
from __future__ import annotations

import argparse
import csv
import io
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def find_shell(given: str | None) -> str:
    candidates = [given, os.environ.get("TRACE_PROCESSOR")]
    candidates += [str(p) for p in sorted((REPO_ROOT / ".cache" / "tools").glob("*/trace_processor_shell*"))]
    candidates += [shutil.which("trace_processor_shell"), shutil.which("trace_processor")]
    for candidate in candidates:
        for path in (candidate, f"{candidate}.exe") if candidate else ():
            if os.path.isfile(path) and os.access(path, os.X_OK):
                return path
    sys.exit("No trace_processor_shell found: run scripts/fetch_tools.sh, or pass --trace-processor.")


def query(shell: str, trace: str, sql: str) -> list[dict[str, str]]:
    # A file of its own, closed before the shell opens it: Windows refuses a
    # second open of a NamedTemporaryFile.
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "query.sql")
        with open(path, "w", encoding="utf-8") as f:
            f.write(sql)
        done = subprocess.run([shell, "-q", path, trace], capture_output=True, text=True, encoding="utf-8")
    if done.returncode != 0:
        sys.exit(f"trace_processor_shell failed:\n{done.stderr.strip()}")
    return list(csv.DictReader(io.StringIO(done.stdout)))


def quoted(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


def ms(nanoseconds: str | float) -> str:
    return f"{float(nanoseconds) / 1e6:.3f}"


def table(headers: list[str], rows: list[list[str]], left: int = 1) -> None:
    """Print rows in columns: the first `left` flush left, the rest flush right."""
    widths = [max(len(str(r[i])) for r in [headers] + rows) for i in range(len(headers))]
    for row in [headers] + rows:
        cells = [str(c).ljust(w) if i < left else str(c).rjust(w) for i, (c, w) in enumerate(zip(row, widths))]
        print("  " + "  ".join(cells).rstrip())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("trace")
    parser.add_argument("--frame", metavar="NAME", help="the slice that wraps one frame's work")
    parser.add_argument("--budget-ms", type=float, default=1000.0 / 60.0, help="a frame's budget (default 16.67)")
    parser.add_argument("--worst", type=int, default=5, help="how many of the longest frames to break down")
    parser.add_argument("--categories", default="", help="comma-separated; default: every track-event category")
    parser.add_argument("--trace-processor", metavar="PATH")
    args = parser.parse_args()
    if not os.path.isfile(args.trace):
        sys.exit(f"No such trace: {args.trace}")
    shell = find_shell(args.trace_processor)

    names = [c.strip() for c in args.categories.split(",") if c.strip()]
    in_categories = (
        "s.category in (" + ", ".join(quoted(c) for c in names) + ")" if names else "s.category is not null"
    )

    slices = query(
        shell,
        args.trace,
        f"""
        select s.category, s.name, count(*) as n, sum(s.dur) as total,
               percentile(s.dur, 50) as p50, percentile(s.dur, 95) as p95, max(s.dur) as longest
        from slice s
        where {in_categories} and s.dur > 0
        group by 1, 2 order by total desc;
        """,
    )
    if not slices:
        print("No slices" + (f" in {', '.join(names)}" if names else "") + ": was the category recorded?")
    else:
        print("Slices (ms)")
        table(
            ["category", "name", "count", "total", "median", "p95", "longest"],
            [[s["category"], s["name"], s["n"], ms(s["total"]), ms(s["p50"]), ms(s["p95"]), ms(s["longest"])] for s in slices],
            left=2,
        )

    counters = query(
        shell,
        args.trace,
        """
        select ct.name, count(*) as n, min(c.value) as lo, avg(c.value) as mean, max(c.value) as hi
        from counter c join counter_track ct on c.track_id = ct.id
        where ct.type = 'process_counter_track_event' or ct.type like '%track_event%'
        group by 1 order by 1;
        """,
    )
    if counters:
        print("\nCounters")
        table(
            ["name", "samples", "min", "mean", "max"],
            [[c["name"], c["n"], f"{float(c['lo']):g}", f"{float(c['mean']):.4g}", f"{float(c['hi']):g}"] for c in counters],
        )

    if not args.frame:
        return 0
    budget = int(args.budget_ms * 1e6)
    frames = query(
        shell,
        args.trace,
        f"""
        select count(*) as n, coalesce(sum(s.dur > {budget}), 0) as over,
               percentile(s.dur, 50) as p50, percentile(s.dur, 99) as p99, max(s.dur) as longest
        from slice s where {in_categories} and s.name = {quoted(args.frame)} and s.dur > 0;
        """,
    )[0]
    if int(frames["n"]) == 0:
        print(f"\nNo slice named {args.frame!r}.")
        return 1
    print(
        f"\nFrames ({args.frame}): {frames['n']}, {frames['over']} over {args.budget_ms:.2f} ms; "
        f"median {ms(frames['p50'])}, p99 {ms(frames['p99'])}, longest {ms(frames['longest'])} ms"
    )
    # The longest frames, each with the slices directly inside it.
    worst = query(
        shell,
        args.trace,
        f"""
        with worst as (
          select s.id, s.ts, s.dur from slice s
          where {in_categories} and s.name = {quoted(args.frame)} and s.dur > 0
          order by s.dur desc limit {max(args.worst, 0)}
        )
        select w.id, w.ts - (select start_ts from trace_bounds) as at, w.dur,
               c.name as child, sum(c.dur) as child_total, count(c.id) as child_n
        from worst w left join slice c on c.parent_id = w.id and c.dur > 0
        group by w.id, c.name order by w.dur desc, w.id, child_total desc;
        """,
    )
    seen: dict[str, list[str]] = {}
    heads: dict[str, str] = {}
    for row in worst:
        heads.setdefault(row["id"], f"  {ms(row['dur'])} ms at {int(row['at']) / 1e9:.3f} s")
        parts = seen.setdefault(row["id"], [])
        if row["child"] and row["child"] != "[NULL]" and len(parts) < 6:
            parts.append(f"{row['child']} {ms(row['child_total'])}" + (f" x{row['child_n']}" if int(row["child_n"]) > 1 else ""))
    for frame_id, head in heads.items():
        print(head + (": " + ", ".join(seen[frame_id]) if seen[frame_id] else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
