# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## What the trace must encode at the edges, checked by tests/expect.py:
## counter values at the limits of a double, named tracks told apart by ids at
## the limits of an int, flows handed to threads that come and go, recordings
## started again and again, and buffers that fill.

const THREADS_PER_WAVE := 8
const WAVES := 3
const FILL_EVENTS := 20000
## The ids that tell tracks of one name apart, at the limits.
const LANE_IDS := [0, 1, -1, -9223372036854775808, 9223372036854775807]

var _failures: PackedStringArray = []


func _initialize() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	_restarts(trace)
	_check(trace.start_recording("user://encoding.perfetto-trace", 8192) == OK, "start")
	_counters(trace)
	_lanes(trace)
	_threads(trace)
	_check(trace.stop_recording() == OK, "stop")
	_fill(trace, "user://filled.perfetto-trace", false)
	_fill(trace, "user://filled_streamed.perfetto-trace", true)
	for failure in _failures:
		push_error(failure)
	print("encoding test: %s" % ("ok" if _failures.is_empty() else "FAILED"))
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)


## Each recording reads on its own: nothing it needs was written only into an
## earlier one.
func _restarts(trace: Object) -> void:
	for i in 3:
		var path := "user://restart_%d.perfetto-trace" % i
		_check(trace.start_recording(path, 1024) == OK, "restart %d" % i)
		trace.counter("restarted", i, "bytes")
		trace.begin_on("restart track", "restart_%d" % i, {}, 0)
		trace.end_on("restart track", 0)
		trace.instant("restart_%d" % i)
		_check(trace.stop_recording() == OK, "stop restart %d" % i)


func _counters(trace: Object) -> void:
	var values := {
		"edge.nan": NAN,
		"edge.inf": INF,
		"edge.minus_inf": -INF,
		"edge.max": 1.7976931348623157e308,
		"edge.min": -1.7976931348623157e308,
		# An int past 2^53 reaches the trace as the nearest double.
		"edge.big_int": 9007199254740993,
	}
	for name: String in values:
		trace.counter(name, values[name])
	# Bytes below zero: a delta, say. Nothing refuses it.
	trace.counter("edge.negative_bytes", -4096, "bytes")


func _lanes(trace: Object) -> void:
	for id: int in LANE_IDS:
		trace.begin_on("lane", "lane_slice", {"id": id}, id)
	for id: int in LANE_IDS:
		trace.end_on("lane", id)
	# One id, two names: two tracks.
	for track in ["lane_a", "lane_b"]:
		trace.begin_on(track, "named_" + track, {}, 7)
		trace.end_on(track, 7)


## Waves of threads that start, take a flow from the main thread, emit and
## end: each slice on its own thread's track, each flow joined.
func _threads(trace: Object) -> void:
	for wave in WAVES:
		var threads: Array[Thread] = []
		for index in THREADS_PER_WAVE:
			var id := 1000 + wave * THREADS_PER_WAVE + index
			# Negative ids too.
			if index % 2 == 1:
				id = -id
			trace.flow(id)
			trace.instant("handoff", {"id": id})
			var thread := Thread.new()
			thread.start(_work.bind(trace, id))
			threads.append(thread)
		for thread in threads:
			thread.wait_to_finish()


func _work(trace: Object, id: int) -> void:
	trace.flow(id)
	trace.begin("worker", {"id": id})
	OS.delay_usec(200)
	trace.end()


## Far more events than the 64 KiB buffer holds, paced to under 1 MB/s
## (about 40 bytes an event), so that the buffer always holds the names
## written again within its last incremental_state_period_ms(), 10 ms. Ring:
## the newest events read. Streamed: every one of them.
func _fill(trace: Object, path: String, streaming: bool) -> void:
	_check(trace.start_recording(path, 64, [], streaming) == OK, "start " + path)
	for i in FILL_EVENTS:
		trace.instant("fill", {"i": i})
		if i % 20 == 19:
			OS.delay_usec(1000)
	trace.instant("after_fill")
	_check(trace.stop_recording() == OK, "stop " + path)
