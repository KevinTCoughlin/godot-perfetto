# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Records a known set of events into a trace file. scripts/run_tests.sh then
## asks Perfetto's trace processor what the file holds: this script can only
## know that a file was written, not that a trace viewer will read it.
##
## The singleton is looked up by name so this script still parses in a
## project where the library failed to load.

const TRACE_PATH := "user://test.perfetto-trace"

var _failures: PackedStringArray = []


func _initialize() -> void:
	_run()
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("tests: recorded %s" % ProjectSettings.globalize_path(TRACE_PATH))
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)


func _run() -> void:
	if not Engine.has_singleton("PerfettoTrace"):
		_failures.append("the PerfettoTrace singleton is not registered")
		return
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	_check(
		str(trace.get_sdk_version()).begins_with("v"), "sdk version: %s" % trace.get_sdk_version()
	)
	_check(not trace.is_recording(), "recording before start")
	# A system session (scripts/run_tests.sh runs one) enables the category
	# from outside, whatever this process is recording.
	var system_session: bool = trace.is_enabled()
	_check(trace.stop_recording() == ERR_DOES_NOT_EXIST, "stop with nothing running")
	_check(trace.start_recording("") == ERR_INVALID_PARAMETER, "an empty path is refused")
	_check(
		trace.start_recording(TRACE_PATH, 1) == ERR_INVALID_PARAMETER, "a 1 KiB buffer is refused"
	)

	if not system_session:
		# Dropped: nothing is recording yet.
		trace.begin("before_recording")
		trace.end()

	_check(trace.start_recording(TRACE_PATH, 1024) == OK, "start")
	_check(trace.is_recording() and trace.is_enabled(), "recording and enabled after start")
	_check(trace.start_recording(TRACE_PATH) == ERR_ALREADY_IN_USE, "a second start is refused")

	for frame in 3:
		trace.begin("frame", {"index": frame, "label": "tést", "paused": false, "scale": 1.5})
		trace.begin("physics")
		OS.delay_usec(200)
		trace.end()
		trace.counter("enemies", 10 + frame)
		trace.end()
	trace.instant("checkpoint", {"gate": 2})

	var worker := Thread.new()
	worker.start(
		func() -> void:
			trace.begin("worker_job")
			OS.delay_usec(200)
			trace.end()
	)
	worker.wait_to_finish()

	_check(trace.stop_recording() == OK, "stop")
	_check(not trace.is_recording(), "not recording after stop")
	_check(trace.is_enabled() == system_session, "enabled after stop only by a system session")
	_check(FileAccess.file_exists(TRACE_PATH), "the trace file exists")
	var size := FileAccess.get_file_as_bytes(TRACE_PATH).size()
	_check(size > 100, "the trace file has %d bytes" % size)

	# Dropped again, and a second recording starts clean.
	if not system_session:
		trace.instant("after_recording")
	_check(trace.start_recording("user://second.perfetto-trace") == OK, "a second recording starts")
	_check(trace.stop_recording() == OK, "and stops")
