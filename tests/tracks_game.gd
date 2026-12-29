# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Many tracks within one incremental-state period: a slice on a named track
## with a new id each time, and counters with new names, more of them than a
## thread may describe before it starts its incremental state over.
## tests/expect.py --tracks checks that the thread did start over, and that
## every slice and counter still reads. A second recording begins its slices on
## one thread and ends them on another, which describes the tracks too.

const TRACK_EVENTS := 5000
const COUNTER_TRACKS := 1500

var _failures: PackedStringArray = []


func _initialize() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	# 16 MiB: incremental state is cleared once a second, longer than this
	# takes, so any other clear is the library's.
	_check(trace.start_recording("user://tracks.perfetto-trace") == OK, "start")
	var started := Time.get_ticks_usec()
	for id in TRACK_EVENTS:
		trace.begin_on("request", "fetch", {}, id + 1)
		trace.end_on("request", id + 1)
	for index in COUNTER_TRACKS:
		trace.counter("sensor_%d" % index, index)
	var took_ms := (Time.get_ticks_usec() - started) / 1000.0
	_check(trace.stop_recording() == OK, "stop")
	_end_on_another_thread(trace)
	for failure in _failures:
		push_error(failure)
	print("tracks test: %d track events in %.1f ms" % [TRACK_EVENTS + COUNTER_TRACKS, took_ms])
	print("tracks test: %s" % ("ok" if _failures.is_empty() else "FAILED"))
	quit(0 if _failures.is_empty() else 1)


func _end_on_another_thread(trace: Object) -> void:
	_check(trace.start_recording("user://tracks_handed_over.perfetto-trace") == OK, "start again")
	for id in TRACK_EVENTS:
		trace.begin_on("request", "fetch", {}, id + 1)
	var worker := Thread.new()
	worker.start(
		func() -> void:
			for id in TRACK_EVENTS:
				trace.end_on("request", id + 1)
	)
	worker.wait_to_finish()
	_check(trace.stop_recording() == OK, "stop again")


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)
