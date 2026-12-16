#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
"""Check what Perfetto's trace processor reads out of a trace recorded by
tests/run_tests.gd.

    expect.py TRACE_PROCESSOR_SHELL TRACE [--process NAME | --system | --only NAME:CATEGORY... |
              --wrapped NAME:CATEGORY... | --has NAME:CATEGORY... counter:NAME... unit:NAME=UNIT...]

Exit status 1, with what differed, unless the trace holds exactly the test's
events: the slices and their nesting, the worker thread's slice on a thread of
its own, the arguments with their types, and the counter samples and units.
"""
from __future__ import annotations

import csv
import io
import os
import subprocess
import sys
import tempfile

SLICES = """
select s.name, s.category, s.depth, s.dur > 0 as timed, t.utid as thread, p.name as process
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
TRACK_SLICES = """
select s.name, pt.name as track, s.depth, s.dur
from slice s join process_track pt on s.track_id = pt.id
where s.category = 'game'
order by s.ts, s.depth;
"""
COUNTERS = """
select ct.name, c.value
from counter c join counter_track ct on c.track_id = ct.id
where ct.name in ('enemies', 'godot.objects', 'agents')
order by c.ts;
"""
# Every counter track and its unit, '' for none.
UNITS = """
select distinct ct.name, coalesce(ct.unit, '') as unit
from counter c join counter_track ct on c.track_id = ct.id
order by ct.name;
"""


def query(shell: str, trace: str, sql: str) -> list[dict[str, str]]:
    # A file of its own, closed before the shell opens it: Windows refuses a
    # second open of a NamedTemporaryFile.
    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "query.sql")
        with open(path, "w", encoding="utf-8") as f:
            f.write(sql)
        out = subprocess.run(
            [shell, "-q", path, trace], check=True, capture_output=True, text=True, encoding="utf-8"
        ).stdout
    return list(csv.DictReader(io.StringIO(out)))


WRAPPED = """
select coalesce(sum(value), 0) as chunks from stats where name = 'traced_buf_chunks_overwritten';
"""
FLOWS = """
select o.name as source, i.name as target
from flow f join slice o on f.slice_out = o.id join slice i on f.slice_in = i.id
order by o.ts;
"""
# The Trace autoload marks frames and errors in categories of its own; which
# of them a short test catches is a matter of timing.
NAMES = """
select s.name, s.category from slice s where s.category not in ('frames', 'log') order by s.ts;
"""
HAS = """
select distinct s.name || ':' || s.category as what from slice s
union select distinct 'counter:' || ct.name from counter c join counter_track ct on c.track_id = ct.id
union select distinct 'unit:' || ct.name || '=' || ct.unit from counter c join counter_track ct on c.track_id = ct.id
where ct.unit is not null;
"""
AI = """
select s.name, s.depth, coalesce(pt.name, 'thread') as track
from slice s left join process_track pt on s.track_id = pt.id
where s.category = 'ai'
order by s.ts, s.depth;
"""


def main() -> int:
    shell, trace = sys.argv[1], sys.argv[2]
    option = sys.argv[3] if len(sys.argv) > 3 else None
    process = sys.argv[4] if len(sys.argv) > 4 and option == "--process" else None
    # A system session outlives the test's own recordings, so it also holds
    # what the test emits after its first one stops.
    system = option == "--system"
    failures: list[str] = []

    def check(what: str, got: object, want: object) -> None:
        if got != want:
            failures.append(f"{what}:\n  got  {got}\n  want {want}")

    def finish(summary: str) -> int:
        for failure in failures:
            print(f"FAIL {failure}", file=sys.stderr)
        if not failures:
            print(summary)
        return 1 if failures else 0

    if option == "--has":
        # At least one of each of these: slices as name:category, counters
        # as counter:name, a counter's unit as unit:name=unit.
        have = {row["what"] for row in query(shell, trace, HAS)}
        check("missing from the trace", sorted(set(sys.argv[4:]) - have), [])
        return finish(f"trace ok: has {', '.join(sys.argv[4:])}")

    if option == "--wrapped":
        # A recording that outran its ring buffer: the oldest events are gone,
        # and what is left is exactly these distinct slices, as name:category.
        check("the ring buffer wrapped", int(query(shell, trace, WRAPPED)[0]["chunks"]) > 0, True)
        names = sorted({f"{s['name']}:{s['category']}" for s in query(shell, trace, NAMES)})
        check("the distinct slices in the trace", names, sorted(sys.argv[4:]))
        return finish(f"trace ok: {', '.join(names)}")

    if option == "--only":
        # A recording of chosen categories, or one written at quit: exactly
        # these slices, as name:category.
        names = [f"{s['name']}:{s['category']}" for s in query(shell, trace, NAMES)]
        check("the slices in the trace", names, sys.argv[4:])
        check("no flows", query(shell, trace, FLOWS), [])
        return finish(f"trace ok: only {', '.join(names)}")

    slices = query(shell, trace, SLICES)
    # The first slice is the main thread's. Only Linux and Android say which
    # thread is the main one, so the others are compared with it.
    first = slices[0]["thread"] if slices else None
    check(
        "slices (name, depth, on the first slice's thread)",
        [(s["name"], int(s["depth"]), int(s["thread"] == first)) for s in slices],
        [("frame", 0, 1), ("physics", 1, 1)] * 3
        + [("checkpoint", 0, 1), ("worker_job", 0, 0)]
        + [("scoped", 0, 1), ("scoped", 0, 1), ("scoped_inner", 1, 1), ("closed_early", 0, 1)]
        + [("queue_job", 0, 1), ("portable", 0, 1)]
        + ([("left_out", 0, 1), ("streamed", 0, 1), ("streamed_late", 0, 1), ("recorded_at_quit", 0, 1)] if system else []),
    )
    check(
        "every slice but the instants has a duration",
        [s["name"] for s in slices if s["timed"] == "0"],
        ["checkpoint"] + (["left_out", "streamed", "streamed_late", "recorded_at_quit"] if system else []),
    )

    tracks = query(shell, trace, TRACK_SLICES)
    check(
        "slices on named tracks (name, track, depth)",
        [(s["name"], s["track"], int(s["depth"])) for s in tracks],
        [("level_1", "loading", 0), ("chunk_ready", "loading", 1), ("a.pck", "download", 0), ("b.pck", "download", 0)],
    )
    check(
        "every named-track slice but the instant is closed, with a duration",
        [s["name"] for s in tracks if int(s["dur"]) <= 0],
        ["chunk_ready"],
    )
    if process is not None:
        check("process name", sorted({s["process"] for s in slices}), [process])

    args = query(shell, trace, ARGS)
    frame0 = [(a["key"], a["value_type"], a["display_value"]) for a in args if a["name"] == "frame"][:4]
    check(
        "the scopes' arguments",
        [(a["key"], a["display_value"]) for a in args if a["name"] == "scoped"],
        [("debug.early", "true"), ("debug.early", "false")],
    )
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

    check(
        "the ai category's slices (name, depth, track)",
        [(s["name"], int(s["depth"]), s["track"]) for s in query(shell, trace, AI)],
        [("plan", 0, "thread"), ("replan", 1, "thread"), ("scoped", 0, "thread"), ("request", 0, "pathfinding")]
        + [("run_job", 0, "thread")]
        + ([("kept", 0, "thread"), ("kept_too", 0, "thread")] if system else []),
    )

    # In a system session the second recording's left-out event is recorded
    # too, and its flow with it.
    check(
        "flows (from, to)",
        [(f["source"], f["target"]) for f in query(shell, trace, FLOWS)],
        [("queue_job", "run_job")] + ([("left_out", "kept_too")] if system else []),
    )

    counters = query(shell, trace, COUNTERS)
    check(
        "counter samples",
        [float(c["value"]) for c in counters if c["name"] == "enemies"],
        [10.0, 11.0, 12.0],
    )
    nodes = [float(c["value"]) for c in counters if c["name"] == "godot.objects"]
    check("one sample of the object-count monitor, above zero", len(nodes) == 1 and nodes[0] > 0.0, True)

    check("the ai category's counter", [float(c["value"]) for c in counters if c["name"] == "agents"], [3.0])
    # Perfetto's three units by their own names, any other as written, and
    # none where none was given.
    want_units = [
        ("wait", "ns"),
        ("heap", "bytes"),
        ("spawned", "count"),
        ("frame_time", "ms"),
        ("temperature", "°C"),
        ("plan_time", "ms"),
        ("godot.memory_static_bytes", "bytes"),
        ("enemies", ""),
        ("agents", ""),
        ("godot.objects", ""),
    ]
    units = {u["name"]: u["unit"] for u in query(shell, trace, UNITS)}
    check("counter units (name, unit)", [(name, units.get(name)) for name, _ in want_units], want_units)
    return finish(
        f"trace ok: {len(slices)} thread slices, {len(tracks)} track slices, "
        f"{len(args)} arguments, {len(counters)} counter samples"
    )


if __name__ == "__main__":
    sys.exit(main())
