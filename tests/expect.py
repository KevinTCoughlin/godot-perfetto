#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
"""Check what Perfetto's trace processor reads out of a trace recorded by
tests/run_tests.gd.

    expect.py TRACE_PROCESSOR_SHELL TRACE [--process NAME | --system | --only NAME:CATEGORY... |
              --wrapped NAME:CATEGORY... | --has NAME:CATEGORY... counter:NAME... unit:NAME=UNIT... |
              --encoding | --restart N | --filled | --filled-all | --tracks |
              --tracks-handed-over]

Exit status 1, with what differed, unless the trace holds exactly the test's
events: the slices and their nesting, the worker thread's slice on a thread of
its own, the arguments with their types, and the counter samples and units.
"""
from __future__ import annotations

import csv
import io
import math
import os
import subprocess
import sys
import tempfile

# The stress trace can hold a 64 KiB counter name and the same text as its
# unit; the default CSV field limit is 128 KiB. 1 MiB fits a Windows C long.
csv.field_size_limit(1 << 20)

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
# Arguments given to end(), end_on() and a scope's close(), in any category:
# the trace processor adds them to the slice that each one closes.
END_ARGS = """
select s.name, s.category, a.key, a.display_value
from slice s join args a using (arg_set_id)
where a.key in ('debug.spawned', 'debug.reason', 'debug.bytes', 'debug.ok', 'debug.steps', 'debug.found',
  'debug.ended_via', 'debug.via', 'debug.chunks', 'debug.agents')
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

# tests/encoding_game.gd's traces. Counter values with all 17 digits (`!`:
# SQLite's printf stops at 16 without it).
EDGE_COUNTERS = """
select ct.name, coalesce(ct.unit, '') as unit, count(*) as samples,
  case when max(c.value) is null then 'null' else printf('%!.17g', max(c.value)) end as value
from counter c join counter_track ct on c.track_id = ct.id
where ct.name like 'edge.%' group by ct.id order by ct.name;
"""
LANES = """
select pt.name as track, count(distinct pt.id) as tracks, count(*) as slices, min(s.dur) > 0 as closed,
  group_concat(extract_arg(s.arg_set_id, 'debug.id'), ',') as ids
from slice s join process_track pt on s.track_id = pt.id
group by pt.name order by pt.name;
"""
WORKERS = """
select count(*) as slices, count(distinct s.track_id) as tracks, count(distinct t.tid) as threads,
  sum(t.tid = main.tid) as on_main, min(s.dur) > 0 as closed
from slice s join thread_track tt on s.track_id = tt.id join thread t using (utid),
  (select t.tid from slice s join thread_track tt on s.track_id = tt.id join thread t using (utid)
   where s.name = 'handoff' limit 1) as main
where s.name = 'worker';
"""
HANDOFFS = """
select count(*) as joined from flow f
join slice o on f.slice_out = o.id join slice i on f.slice_in = i.id
where o.name = 'handoff' and i.name = 'worker'
  and extract_arg(o.arg_set_id, 'debug.id') = extract_arg(i.arg_set_id, 'debug.id');
"""
RESTART = """
select (select group_concat(s.name || '@' || coalesce(pt.name, 'thread'), ',')
        from slice s left join process_track pt on s.track_id = pt.id) as slices,
  (select group_concat(ct.name || '=' || coalesce(ct.unit, '') || ':' || c.value, ',')
   from counter c join counter_track ct on c.track_id = ct.id) as counters,
  (select count(*) from stats where name like 'packet_skipped%' and value > 0) as skipped;
"""
FILLED = """
select count(*) as fills, coalesce(min(cast(extract_arg(arg_set_id, 'debug.i') as int)), -1) as first,
  coalesce(max(cast(extract_arg(arg_set_id, 'debug.i') as int)), -1) as last,
  (select count(*) from slice where name = 'after_fill') as after
from slice where name = 'fill';
"""
FILL_EVENTS = 20000
# tests/tracks_game.gd's trace.
TRACKS = """
select (select count(*) from slice s join process_track pt on s.track_id = pt.id
        where s.name = 'fetch' and pt.name = 'request' and s.dur >= 0) as fetches,
  (select count(distinct ct.name) from counter c join counter_track ct on c.track_id = ct.id
   where ct.name like 'sensor_%') as sensors;
"""
TRACK_EVENTS = 5000
COUNTER_TRACKS = 1500
# A thread may describe 1024 tracks (checked every 64 events) before it
# starts over: at least this many times in TRACK_EVENTS + COUNTER_TRACKS.
TRACK_RESETS = 5
# The same for a thread with only the TRACK_EVENTS begins, or only the ends.
HANDED_OVER_RESETS = 4
SEQ_INCREMENTAL_STATE_CLEARED = 1


def varint(data: bytes, at: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = data[at]
        at += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return value, at


def fields(data: bytes):
    """(field number, wire type, value) of each field of one protobuf message."""
    at = 0
    while at < len(data):
        key, at = varint(data, at)
        number, wire = key >> 3, key & 7
        if wire == 0:
            value, at = varint(data, at)
        elif wire == 1:
            value, at = data[at : at + 8], at + 8
        elif wire == 2:
            size, at = varint(data, at)
            value, at = data[at : at + size], at + size
        elif wire == 5:
            value, at = data[at : at + 4], at + 4
        else:
            raise ValueError(f"wire type {wire}")
        yield number, wire, value


def incremental_resets(trace: str) -> dict[int, int]:
    """How many packets of each sequence say its incremental state was cleared."""
    with open(trace, "rb") as f:
        data = f.read()
    resets: dict[int, int] = {}
    for number, wire, packet in fields(data):
        if number != 1 or wire != 2:
            continue
        sequence = flags = 0
        for field, _, value in fields(packet):
            if field == 10:
                sequence = value
            elif field == 13:
                flags = value
        if flags & SEQ_INCREMENTAL_STATE_CLEARED:
            resets[sequence] = resets.get(sequence, 0) + 1
    return resets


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

    if option == "--encoding":
        # Counter values at the limits of a double: NaN reads as NULL.
        check(
            "edge counters (name, unit, samples, value)",
            [
                (c["name"], c["unit"], int(c["samples"]), None if c["value"] == "null" else float(c["value"]))
                for c in query(shell, trace, EDGE_COUNTERS)
            ],
            [
                ("edge.big_int", "", 1, 2.0**53),
                ("edge.inf", "", 1, math.inf),
                ("edge.max", "", 1, sys.float_info.max),
                ("edge.min", "", 1, -sys.float_info.max),
                ("edge.minus_inf", "", 1, -math.inf),
                ("edge.nan", "", 1, None),
                ("edge.negative_bytes", "bytes", 1, -4096.0),
            ],
        )
        # A track for each id of one name, the int64 limits too; one for each
        # name of one id.
        lanes = {row["track"]: row for row in query(shell, trace, LANES)}
        check(
            "named tracks (name, tracks, slices, all closed)",
            [(n, int(lanes[n]["tracks"]), int(lanes[n]["slices"]), lanes[n]["closed"]) for n in sorted(lanes)],
            [("lane", 5, 5, "1"), ("lane_a", 1, 1, "1"), ("lane_b", 1, 1, "1")],
        )
        check(
            "the ids of the lane slices",
            sorted(int(i) for i in lanes.get("lane", {"ids": ""})["ids"].split(",") if i),
            sorted([0, 1, -1, -(2**63), 2**63 - 1]),
        )
        # Threads that came and went: each slice closed, on its own thread.
        workers = query(shell, trace, WORKERS)[0]
        check(
            "worker slices (slices, tracks, threads, on the main thread, all closed)",
            (int(workers["slices"]), int(workers["tracks"]), int(workers["threads"]), workers["on_main"], workers["closed"]),
            (24, 24, 24, "0", "1"),
        )
        check("flows from each handoff to its worker", int(query(shell, trace, HANDOFFS)[0]["joined"]), 24)
        return finish("trace ok: edge counters, named tracks, threads and flows")

    if option == "--restart":
        # One of several recordings in a row: it reads on its own.
        n = sys.argv[4]
        row = query(shell, trace, RESTART)[0]
        check(
            "the restarted recording (slices, counters, packets skipped)",
            (row["slices"], row["counters"], row["skipped"]),
            (f"restart_{n}@restart track,restart_{n}@thread", f"restarted=bytes:{float(n)}", "0"),
        )
        return finish(f"trace ok: recording {n} of a restart")

    if option in ("--filled", "--filled-all"):
        # A 64 KiB buffer given far more than it holds. Ring: what is left
        # reads, up to the last event. Streamed: every event.
        row = query(shell, trace, FILLED)[0]
        fills, first, last = int(row["fills"]), int(row["first"]), int(row["last"])
        check("the last event", (last, row["after"]), (FILL_EVENTS - 1, "1"))
        check("the newest events read, one after the other", fills, last - first + 1)
        if option == "--filled-all":
            check("events kept by the stream", (fills, first), (FILL_EVENTS, 0))
        else:
            check("the ring buffer wrapped", int(query(shell, trace, WRAPPED)[0]["chunks"]) > 0, True)
        return finish(f"trace ok: {fills} of {FILL_EVENTS} events, the last {last}")

    if option == "--tracks":
        # A track per id and a counter per name, more than a thread may
        # describe: every event still reads, and the thread started over.
        row = query(shell, trace, TRACKS)[0]
        check("fetch slices and sensor counters", (int(row["fetches"]), int(row["sensors"])), (TRACK_EVENTS, COUNTER_TRACKS))
        most = max(incremental_resets(trace).values(), default=0)
        check(f"a sequence started over at least {TRACK_RESETS} times", most >= TRACK_RESETS, True)
        return finish(f"trace ok: {TRACK_EVENTS} track slices, {COUNTER_TRACKS} counters, {most} resets")

    if option == "--tracks-handed-over":
        # Begun on one thread and ended on another: both described every
        # track, so both started over.
        row = query(shell, trace, TRACKS)[0]
        check("fetch slices", int(row["fetches"]), TRACK_EVENTS)
        resets = sorted(incremental_resets(trace).values(), reverse=True)
        check(
            f"two sequences started over at least {HANDED_OVER_RESETS} times (resets: {resets})",
            sum(count >= HANDED_OVER_RESETS for count in resets),
            2,
        )
        return finish(f"trace ok: {TRACK_EVENTS} track slices ended on another thread, {resets} resets")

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
    frame0 = [(a["key"], a["value_type"], a["display_value"]) for a in args if a["name"] == "frame"][:5]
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
            ("debug.spawned", "int", "0"),
        ],
    )
    # What end() added sits beside what begin() gave, on the slice it closed;
    # a second close() of a scope adds nothing.
    check(
        "arguments given at the end (slice, category, key, value)",
        [(a["name"], a["category"], a["key"], a["display_value"]) for a in query(shell, trace, END_ARGS)],
        [("frame", "game", "debug.spawned", str(2 * i)) for i in range(3)]
        + [("closed_early", "game", "debug.reason", "done")]
        + [("level_1", "game", "debug.bytes", "4096"), ("level_1", "game", "debug.chunks", "4")]
        + [("b.pck", "game", "debug.ok", "false")]
        + [("plan", "ai", "debug.agents", "3"), ("plan", "ai", "debug.steps", "5")]
        + [("request", "ai", "debug.found", "true")]
        + [("portable", "game", "debug.ended_via", "autoload"), ("portable", "game", "debug.via", "autoload")],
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
