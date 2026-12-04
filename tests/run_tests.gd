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
## A script error ends _run() early without failing anything.
var _finished := false


func _initialize() -> void:
	_run()
	_check(_finished, "the test script stopped early: see the script error above")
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

	_scoped(trace, true)
	_scoped(trace, false)
	var closed: Object = trace.scope("closed_early")
	_check(closed != null and closed.is_open(), "a scope is open while recording")
	closed.close()
	_check(not closed.is_open(), "a closed scope is not open")
	closed.close()
	closed = null

	# A slice on a track of its own, opened here and closed by a worker.
	trace.begin_on("loading", "level_1", {"chunks": 4})
	trace.instant_on("loading", "chunk_ready", {"index": 0})
	var loader := Thread.new()
	loader.start(func() -> void: trace.end_on("loading"))
	loader.wait_to_finish()
	# Two that overlap, told apart by id.
	trace.begin_on("download", "a.pck", {}, 1)
	trace.begin_on("download", "b.pck", {}, 2)
	trace.end_on("download", 1)
	trace.end_on("download", 2)

	# A category of the game's own, with the same events.
	_check(trace.category("") == null, "a category with no name is refused")
	_check(trace.category("a,b") == null, "a category name with a comma is refused")
	var ai: Object = trace.category("ai")
	_check(ai != null and ai.get_name() == "ai", "a named category")
	_check(ai.is_enabled(), "the ai category is recorded")
	ai.begin("plan", {"agents": 3})
	ai.instant("replan")
	ai.end()
	ai.counter("agents", 3)
	_scoped(ai, true)
	ai.begin_on("pathfinding", "request")
	ai.end_on("pathfinding")

	# One sample of each of Godot's monitors, as counters.
	var monitors: Node = preload("res://addons/perfetto_trace/perfetto_monitors.gd").new()
	monitors.monitors = {Performance.OBJECT_COUNT: "godot.objects"}
	root.add_child(monitors)
	monitors.sample()
	monitors.free()

	_check(trace.stop_recording() == OK, "stop")
	_check(not trace.is_recording(), "not recording after stop")
	_check(trace.is_enabled() == system_session, "enabled after stop only by a system session")
	_check(FileAccess.file_exists(TRACE_PATH), "the trace file exists")
	var size := FileAccess.get_file_as_bytes(TRACE_PATH).size()
	_check(size > 100, "the trace file has %d bytes" % size)

	# Dropped again.
	if not system_session:
		trace.instant("after_recording")
		trace.begin_on("loading", "after_recording")
		trace.end_on("loading")
		_check(trace.scope("after_recording") == null, "no scope object with nothing recording")
	# A second recording starts clean, and takes only the categories it names.
	_check(
		trace.start_recording("user://second.perfetto-trace", 1024, ["ai"]) == OK,
		"a second recording starts"
	)
	_check(ai.is_enabled(), "ai is recorded by a recording that names it")
	_check(trace.is_enabled() == system_session, "game is not, unless a system session asks")
	trace.instant("left_out")
	ai.instant("kept")
	_check(trace.stop_recording() == OK, "and stops")

	# Left running: quitting writes it.
	_check(trace.start_recording("user://quit.perfetto-trace", 1024) == OK, "a third starts")
	trace.instant("recorded_at_quit")
	_finished = true


## The scope ends when this function returns, by either path.
func _scoped(trace: Object, early: bool) -> void:
	var _scope: Object = trace.scope("scoped", {"early": early})
	if early:
		return
	trace.begin("scoped_inner")
	trace.end()
