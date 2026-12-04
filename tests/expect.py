#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
"""Check what Perfetto's trace processor reads out of a trace recorded by
tests/run_tests.gd.

    expect.py TRACE_PROCESSOR_SHELL TRACE [--process NAME]

Exit status 1, with what differed, unless the trace holds exactly the test's
events: the slices and their nesting, the worker thread's slice on a thread of
its own, the arguments with their types, and the counter samples.
"""
from __future__ import annotations

import csv
import io
import subprocess
import sys
import tempfile

SLICES = """
select s.name, s.category, s.depth, s.dur > 0 as timed, t.is_main_thread as main, p.name as process
from slice s
join thread_track tt on s.track_id = tt.id
join thread t using (utid)
join process p using (upid)
where s.category = 'game'
order by s.ts, s.depth;
"""
ARGS = """
select s.name, a.key, a.value_type, a.display_value
from slice s join args a using (arg_set_id)
where s.category = 'game' and a.key like 'debug.%'
order by s.ts, a.key;
"""
COUNTERS = """
select ct.name, c.value
from counter c join counter_track ct on c.track_id = ct.id
where ct.name = 'enemies'
order by c.ts;
"""


def query(shell: str, trace: str, sql: str) -> list[dict[str, str]]:
    with tempfile.NamedTemporaryFile("w", suffix=".sql") as f:
        f.write(sql)
        f.flush()
        out = subprocess.run([shell, "-q", f.name, trace], check=True, capture_output=True, text=True).stdout
    return list(csv.DictReader(io.StringIO(out)))


def main() -> int:
    shell, trace = sys.argv[1], sys.argv[2]
    process = sys.argv[4] if len(sys.argv) > 4 and sys.argv[3] == "--process" else None
    failures: list[str] = []

    def check(what: str, got: object, want: object) -> None:
        if got != want:
            failures.append(f"{what}:\n  got  {got}\n  want {want}")

    slices = query(shell, trace, SLICES)
    check(
        "slices (name, depth, on the main thread)",
        [(s["name"], int(s["depth"]), int(s["main"])) for s in slices],
        [("frame", 0, 1), ("physics", 1, 1)] * 3 + [("checkpoint", 0, 1), ("worker_job", 0, 0)],
    )
    check("every slice but the instant has a duration", [s["name"] for s in slices if s["timed"] == "0"], ["checkpoint"])
    if process is not None:
        check("process name", sorted({s["process"] for s in slices}), [process])

    args = query(shell, trace, ARGS)
    frame0 = [(a["key"], a["value_type"], a["display_value"]) for a in args if a["name"] == "frame"][:4]
    check(
        "the first frame's arguments",
        frame0,
        [
            ("debug.index", "int", "0"),
            ("debug.label", "string", "tést"),
            ("debug.paused", "bool", "false"),
            ("debug.scale", "real", "1.5"),
        ],
    )
    check(
        "the instant's argument",
        [(a["key"], a["display_value"]) for a in args if a["name"] == "checkpoint"],
        [("debug.gate", "2")],
    )

    counters = query(shell, trace, COUNTERS)
    check("counter samples", [float(c["value"]) for c in counters], [10.0, 11.0, 12.0])

    for failure in failures:
        print(f"FAIL {failure}", file=sys.stderr)
    if not failures:
        print(f"trace ok: {len(slices)} slices, {len(args)} arguments, {len(counters)} counter samples")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
