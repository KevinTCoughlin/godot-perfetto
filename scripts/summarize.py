#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
"""Print what a recorded trace says about the game, without opening a viewer.

    summarize.py TRACE [--frame NAME] [--budget-ms 16.7] [--worst 5]
                       [--categories game,ai] [--trace-processor PATH]
                       [--max-over N] [--json OUT] [--baseline JSON]
                       [--tolerance 20]

Always: each slice name with its count, total, median, 95th percentile and
longest, and each counter with its unit and range.

With --frame NAME, where NAME is the slice the game wraps a frame's work in:
how many of those ran over the budget, and for the worst few, which slices
inside them took the time.

As a check in CI, where a nonzero exit fails the job: --max-over N fails when
more than N frames ran over the budget. --json OUT writes the numbers to a
file; --baseline JSON compares this trace with such a file from an earlier
run and fails when the frame time (median or 99th percentile) or any slice's
median is more than --tolerance percent slower.

It asks Perfetto's trace_processor_shell. Pass --trace-processor to use a
specific executable; otherwise it checks $TRACE_PROCESSOR, this repository's
.cache/tools (scripts/fetch_tools.sh), then PATH.
"""
from __future__ import annotations

import argparse
import csv
import io
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
from decimal import Decimal
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def find_shell(given: str | None) -> str:
    if given is not None:
        candidates = [given]
    else:
        candidates = [os.environ.get("TRACE_PROCESSOR")]
        candidates += [str(p) for p in sorted((REPO_ROOT / ".cache" / "tools").glob("*/trace_processor_shell*"))]
        candidates += [shutil.which("trace_processor_shell"), shutil.which("trace_processor")]
    for candidate in candidates:
        for path in (candidate, f"{candidate}.exe") if candidate else ():
            if os.path.isfile(path) and os.access(path, os.X_OK):
                # Launch the file we checked, even if its path is just a filename.
                return str(Path(path).absolute())
    if given is not None:
        sys.exit(f"--trace-processor does not name an executable file: {given!r}")
    sys.exit("No trace_processor_shell found: run scripts/fetch_tools.sh, or pass --trace-processor.")


def query(shell: str, trace: str, sql: str) -> list[dict[str, str]]:
    # Keep a leading dash in a relative filename from being parsed as an option.
    if trace.startswith("-"):
        trace = os.path.join(os.curdir, trace)
    # A file of its own, closed before the shell opens it: Windows refuses a
    # second open of a NamedTemporaryFile.
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "query.sql")
        with open(path, "w", encoding="utf-8") as f:
            f.write(sql)
        # Text mode would normalize line endings even inside quoted CSV fields.
        try:
            done = subprocess.run([shell, "-q", path, trace], capture_output=True)
        except OSError as error:
            sys.exit(f"Could not run trace_processor_shell {shell!r}: {error}")
    if done.returncode != 0:
        sys.exit(f"trace_processor_shell failed:\n{done.stderr.decode('utf-8', errors='replace').strip()}")
    return list(csv.DictReader(io.StringIO(done.stdout.decode("utf-8", errors="replace"), newline="")))


def quoted(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


def text(column: str) -> str:
    """`column` with its double quotes doubled. trace_processor_shell puts
    text in quotes but leaves the quotes inside it alone, so a slice named
    `load "level"` would split its row in the CSV."""
    return f"replace({column}, '\"', '\"\"')"


def ms(nanoseconds: str | float) -> str:
    return f"{float(nanoseconds) / 1e6:.3f}"


def number(value: str, spec: str) -> str:
    """A counter's value as `spec` formats it. The trace processor reads a NaN
    sample as NULL, and a counter of nothing else has no range to print."""
    return "-" if value == "[NULL]" else format(float(value), spec)


def table(headers: list[str], rows: list[list[str]], left: int = 1) -> None:
    """Print rows in columns: the first `left` flush left, the rest flush right."""
    widths = [max(len(str(r[i])) for r in [headers] + rows) for i in range(len(headers))]
    for row in [headers] + rows:
        cells = [str(c).ljust(w) if i < left else str(c).rjust(w) for i, (c, w) in enumerate(zip(row, widths))]
        print("  " + "  ".join(cells).rstrip())


# Below these, a difference is noise whatever its percentage.
REGRESSION_FLOOR_MS = 0.05
REGRESSION_MIN_COUNT = 5


def _is_finite_nonneg_number(value: object) -> bool:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value < 0:
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        # JSON integers can exceed the float range used for trace timings.
        return False


def _is_nonneg_int(value: object) -> bool:
    return not isinstance(value, bool) and isinstance(value, int) and value >= 0


def _validate_baseline(before: object) -> str | None:
    if not isinstance(before, dict) or not isinstance(before.get("slices"), dict):
        return "--baseline must contain a 'slices' object"
    frames = before.get("frames")
    if frames is not None:
        if not isinstance(frames, dict):
            return "--baseline 'frames' must be an object or null"
        for field in ("median_ms", "p99_ms"):
            if not _is_finite_nonneg_number(frames.get(field)):
                return f"--baseline 'frames.{field}' must be a finite nonnegative number"
    for name, entry in before["slices"].items():
        if not isinstance(entry, dict):
            return f"--baseline slice {name!r} must be an object"
        if not _is_nonneg_int(entry.get("count")):
            return f"--baseline slice {name!r} must have a nonnegative integer 'count'"
        if not _is_finite_nonneg_number(entry.get("median_ms")):
            return f"--baseline slice {name!r} must have a finite nonnegative 'median_ms'"
    return None


def regressions(now: dict, before: dict, tolerance: float) -> list[str]:
    """What in `now` is more than `tolerance` percent slower than in `before`."""
    found = []
    # Compare decimal thresholds as reported in JSON. For example, 3 * 1.2
    # in binary floating point falls just below the allowed 3.6 ms.
    factor = 1 + Decimal(str(tolerance)) / 100
    floor = Decimal(str(REGRESSION_FLOOR_MS))

    def compare(what: str, current: float, baseline: float) -> None:
        current_ms = Decimal(str(current))
        baseline_ms = Decimal(str(baseline))
        if current_ms - baseline_ms > floor and current_ms > baseline_ms * factor:
            change = f"+{(current / baseline - 1) * 100:.0f}%" if baseline > 0 else "new"
            found.append(f"{what}: {baseline:.3f} -> {current:.3f} ms ({change})")

    if now.get("frames") and before.get("frames"):
        compare("frame median", now["frames"]["median_ms"], before["frames"]["median_ms"])
        compare("frame p99", now["frames"]["p99_ms"], before["frames"]["p99_ms"])
    for name, current in now["slices"].items():
        baseline = before["slices"].get(name)
        if baseline and min(current["count"], baseline["count"]) >= REGRESSION_MIN_COUNT:
            compare(f"{name} median", current["median_ms"], baseline["median_ms"])
    return found


def main() -> int:
    # Names are the game's own text. Into a pipe or a file, Python on Windows
    # writes the ANSI code page, which has no "°" of its own for a UTF-8
    # reader and no emoji at all: one in a slice name stopped the script.
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("trace")
    parser.add_argument("--frame", metavar="NAME", help="the slice that wraps one frame's work")
    parser.add_argument("--budget-ms", type=float, default=1000.0 / 60.0, help="a frame's budget (default 16.67)")
    parser.add_argument("--worst", type=int, default=5, help="how many of the longest frames to break down (0 skips it)")
    parser.add_argument("--categories", default="", help="comma-separated; default: every track-event category")
    parser.add_argument("--trace-processor", metavar="PATH")
    parser.add_argument("--max-over", type=int, metavar="N", help="fail if more than N frames ran over the budget (N >= 0)")
    parser.add_argument("--json", metavar="OUT", help="write the numbers to this file")
    parser.add_argument("--baseline", metavar="JSON", help="fail if slower than this earlier --json file")
    parser.add_argument("--tolerance", type=float, default=20.0, help="percent slower that --baseline allows (default 20)")
    args = parser.parse_args()
    if args.frame == "":
        parser.error("--frame name must not be empty")
    if args.max_over is not None:
        if not args.frame:
            parser.error("--max-over needs --frame")
        if args.max_over < 0:
            parser.error("--max-over must be nonnegative")
    if args.worst < 0:
        parser.error("--worst must be nonnegative")
    # Scale in decimal so an exact nanosecond boundary survives truncation.
    budget_ns = Decimal(str(args.budget_ms)) * 1_000_000
    if not math.isfinite(budget_ns):
        parser.error("--budget-ms must be finite when converted to nanoseconds")
    if args.budget_ms <= 0:
        parser.error("--budget-ms must be positive")
    if not math.isfinite(args.tolerance):
        parser.error("--tolerance must be finite")
    if args.tolerance < 0:
        parser.error("--tolerance must be nonnegative")
    if args.json == "":
        parser.error("--json path must not be empty")
    if args.baseline == "":
        parser.error("--baseline path must not be empty")
    if not os.path.isfile(args.trace):
        sys.exit(f"No such trace: {args.trace}")
    if args.json:
        for source, label in [(args.trace, "input trace"), (args.baseline, "baseline")]:
            if source is None:
                continue
            try:
                same_file = os.path.samefile(source, args.json)
            except FileNotFoundError:
                continue  # The output normally does not exist yet.
            except OSError as error:
                parser.error(f"could not check --json output {args.json!r} against {label}: {error}")
            if same_file:
                parser.error(f"--json output must not be the {label}")
    before = None
    if args.baseline:
        try:
            with open(args.baseline, encoding="utf-8") as f:
                before = json.load(f)
        except (OSError, UnicodeDecodeError) as error:
            parser.error(f"--baseline could not be read: {error}")
        except json.JSONDecodeError as error:
            parser.error(f"--baseline must contain valid JSON: {error}")
        baseline_error = _validate_baseline(before)
        if baseline_error is not None:
            parser.error(baseline_error)
    shell = find_shell(args.trace_processor)

    names = [c.strip() for c in args.categories.split(",") if c.strip()]
    in_categories = (
        "s.category in (" + ", ".join(quoted(c) for c in names) + ")" if names else "s.category is not null"
    )

    slices = query(
        shell,
        args.trace,
        f"""
        select {text("s.category")} as category, {text("s.name")} as name, count(*) as n, sum(s.dur) as total,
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

    # Different processes can record counters with the same name in different units.
    counters = query(
        shell,
        args.trace,
        f"""
        select {text("ct.name")} as name, {text("coalesce(ct.unit, '')")} as unit,
            count(*) as n, min(c.value) as lo, avg(c.value) as mean, max(c.value) as hi
        from counter c join counter_track ct on c.track_id = ct.id
        where ct.type = 'process_counter_track_event' or ct.type like '%track_event%'
        group by 1, 2 order by 1, 2;
        """,
    )
    if counters:
        print("\nCounters")
        table(
            ["name", "unit", "samples", "min", "mean", "max"],
            [
                [c["name"], c["unit"], c["n"], number(c["lo"], "g"), number(c["mean"], ".4g"), number(c["hi"], "g")]
                for c in counters
            ],
            left=2,
        )

    numbers: dict = {
        "frames": None,
        "slices": {
            f"{s['category']}/{s['name']}": {
                "count": int(s["n"]),
                "median_ms": float(s["p50"]) / 1e6,
                "p95_ms": float(s["p95"]) / 1e6,
                "longest_ms": float(s["longest"]) / 1e6,
            }
            for s in slices
        },
    }

    def finish(status: int) -> int:
        """Write --json, compare with --baseline; the exit status."""
        if args.json:
            try:
                with open(args.json, "w", encoding="utf-8") as f:
                    json.dump(numbers, f, indent=1, sort_keys=True)
                    f.write("\n")
            except OSError as error:
                parser.error(f"could not write --json output {args.json!r}: {error}")
        if before is not None:
            slower = regressions(numbers, before, args.tolerance)
            if slower:
                print(f"\nSlower than {args.baseline} by more than {args.tolerance:g}%:")
                for line in slower:
                    print(f"  {line}")
                return 1
            print(f"\nNo slower than {args.baseline} (within {args.tolerance:g}%).")
        return status

    if not args.frame:
        return finish(0)
    budget = int(budget_ns)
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
        return finish(1)
    numbers["frames"] = {
        "count": int(frames["n"]),
        "over_budget": int(frames["over"]),
        "budget_ms": args.budget_ms,
        "median_ms": float(frames["p50"]) / 1e6,
        "p99_ms": float(frames["p99"]) / 1e6,
        "longest_ms": float(frames["longest"]) / 1e6,
    }
    print(
        f"\nFrames ({args.frame}): {frames['n']}, {frames['over']} over {args.budget_ms:.2f} ms; "
        f"median {ms(frames['p50'])}, p99 {ms(frames['p99'])}, longest {ms(frames['longest'])} ms"
    )
    # The longest frames, each with the slices directly inside it. A frame
    # slice on a track of its own (like the Trace autoload's) has no thread
    # children: also show the outermost slices any thread began while it ran,
    # even if they share the frame's category.
    worst_sql = f"""
        with worst as (
          select s.id, s.ts, s.dur,
                 s.track_id not in (select id from thread_track) as on_track
          from slice s
          where {in_categories} and s.name = {quoted(args.frame)} and s.dur > 0
          order by s.dur desc limit {args.worst}
        )
        select w.id, w.ts - (select start_ts from trace_bounds) as at, w.dur,
               {text("c.name")} as child, sum(c.dur) as child_total, count(c.name) as child_n
        from worst w left join slice c on c.dur > 0 and (
          c.parent_id = w.id
          or (w.on_track and c.depth = 0
              and c.ts >= w.ts and c.ts < w.ts + w.dur
              and c.track_id in (select id from thread_track)))
        group by w.id, c.name order by w.dur desc, w.id, child_total desc;
    """
    # Each query loads the trace again, even with LIMIT 0.
    worst = query(shell, args.trace, worst_sql) if args.worst > 0 else []
    seen: dict[str, list[str]] = {}
    heads: dict[str, str] = {}
    for row in worst:
        heads.setdefault(row["id"], f"  {ms(row['dur'])} ms at {int(row['at']) / 1e9:.3f} s")
        parts = seen.setdefault(row["id"], [])
        if row["child"] and int(row["child_n"]) > 0 and len(parts) < 6:
            parts.append(f"{row['child']} {ms(row['child_total'])}" + (f" x{row['child_n']}" if int(row["child_n"]) > 1 else ""))
    for frame_id, head in heads.items():
        print(head + (": " + ", ".join(seen[frame_id]) if seen[frame_id] else ""))
    if args.max_over is not None and int(frames["over"]) > args.max_over:
        print(f"\n{frames['over']} frames over {args.budget_ms:.2f} ms: more than the {args.max_over} allowed.")
        return finish(1) or 1
    return finish(0)


if __name__ == "__main__":
    sys.exit(main())
