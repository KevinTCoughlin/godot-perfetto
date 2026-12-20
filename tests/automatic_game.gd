# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## What the Trace autoload adds on its own, over real frames: frame slices,
## monitors as counters, errors as instants. Then PerfettoHitches: a slow
## frame is saved with what led up to it. scripts/run_tests.sh reads
## user://automatic.perfetto-trace and user://hitch.perfetto-trace.

const TRACE_PATH := "user://automatic.perfetto-trace"
const HITCH_PATH := "user://hitch.perfetto-trace"
const HITCH_FOLDER := "user://hitches"
const TIMEOUT_MSEC := 20_000

var _failures: PackedStringArray = []
var _saved: Array[String] = []
## Whether this Godot says what each custom monitor measures.
var _typed_monitors := false


func _initialize() -> void:
	await _run()
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		if _typed_monitors:
			print("automatic test: custom monitors have units")
		# Godot 4.4 has no Logger to hear errors with.
		print(
			(
				"automatic test: ok, errors %s"
				% ("traced" if ClassDB.class_exists("Logger") else "unheard")
			)
		)
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> bool:
	if not ok:
		_failures.append(what)
	return ok


func _run() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	if not _check(root.get_node_or_null("Trace") != null, "the Trace autoload is in the tree"):
		return
	Performance.add_custom_monitor("test/answer", func() -> int: return 42)
	Performance.add_custom_monitor("test/words", func() -> String: return "not a number")
	# A Godot that says what a custom monitor measures takes a fourth
	# argument: memory, 1, is in bytes. Older ones would refuse the call.
	_typed_monitors = Performance.has_method(&"get_custom_monitor_types")
	if _typed_monitors:
		Performance.call(&"add_custom_monitor", "test/bytes", func() -> int: return 2048, [], 1)

	_check(trace.start_recording(TRACE_PATH, 1024) == OK, "start")
	# Quotes and a comma in a name: scripts/summarize.py reads it back whole.
	trace.begin('load "level", 2')
	OS.delay_msec(1)
	trace.end()
	# A frame on a named track can share a category with work on a thread.
	trace.begin_on("test frames", "tracked_frame")
	trace.begin("same_category_work")
	OS.delay_msec(1)
	trace.end()
	trace.end_on("test frames")
	for frame in 5:
		await process_frame
	push_warning("a warning for the trace")
	await physics_frame
	await process_frame
	_check(trace.stop_recording() == OK, "stop")
	# Left registered, their lambdas outlive GDScript at exit and Godot crashes.
	Performance.remove_custom_monitor("test/answer")
	Performance.remove_custom_monitor("test/words")
	if _typed_monitors:
		Performance.remove_custom_monitor("test/bytes")

	var hitches := PerfettoHitches.new()
	# Well over what a busy CI machine does to a frame by itself. If one
	# does run that long, the trace it saves is one more than is counted on.
	hitches.budget_ms = 100.0
	hitches.after_seconds = 0.1
	hitches.buffer_kb = 512
	hitches.folder = HITCH_FOLDER
	hitches.keep = 2
	hitches.hitch_saved.connect(func(path: String, _ms: float) -> void: _saved.append(path))
	root.add_child(hitches)
	await _frames_until(hitches.is_recording)
	if not _check(hitches.is_recording(), "the hitch recorder is recording"):
		return
	_check(trace.start_recording("user://x") == ERR_ALREADY_IN_USE, "it owns the recording")

	# Smooth frames save nothing.
	for frame in 10:
		await process_frame
	_check(_saved.is_empty(), "nothing saved without a hitch")

	var with_slow_work := ""
	for hitch in 3:
		var before := _saved.size()
		trace.begin("slow_work", {"hitch": hitch})
		OS.delay_msec(250)
		trace.end()
		await _frames_until(func() -> bool: return _saved.size() > before)
		if not _check(_saved.size() > before, "hitch %d was saved" % hitch):
			return
		with_slow_work = _saved[before]
		# A name holds its second: keep the three apart.
		await create_timer(1.1).timeout
	var kept := DirAccess.get_files_at(HITCH_FOLDER)
	_check(kept.size() == 2, "two traces are kept: %s" % [kept])
	_check(not FileAccess.file_exists(_saved[0]), "the oldest was deleted")
	DirAccess.copy_absolute(with_slow_work, ProjectSettings.globalize_path(HITCH_PATH))

	# Two hitches as long as each other, saved within one second, are two
	# traces: the second does not take the first's name.
	var before_pair := _saved.size()
	for hitch in 2:
		var before := _saved.size()
		# Past the frames a fresh recording does not judge.
		for frame in PerfettoHitches.SETTLE_FRAMES + 1:
			await process_frame
		OS.delay_msec(250)
		await _frames_until(func() -> bool: return _saved.size() > before)
	if _check(_saved.size() == before_pair + 2, "both quick hitches were saved"):
		var first := _saved[before_pair]
		var second := _saved[before_pair + 1]
		_check(first != second, "each has its own name: %s" % first)
		_check(FileAccess.file_exists(first), "the first is still there")
		_check(FileAccess.file_exists(second), "and so is the second")

	hitches.paused = true
	_check(not hitches.is_recording(), "paused, it gives the recording up")
	_check(trace.start_recording("user://x.perfetto-trace", 64) == OK, "to the game")
	hitches.paused = false
	for frame in 5:
		await process_frame
	_check(not hitches.is_recording(), "and waits while the game records")
	_check(trace.stop_recording() == OK, "the game stops")
	hitches.queue_free()
	await process_frame
	for file in DirAccess.get_files_at(HITCH_FOLDER):
		DirAccess.remove_absolute(HITCH_FOLDER.path_join(file))
	await _hitches_out_of_range()


## Settings past the inspector's ranges, as a project setting can hold them.
## A long hitch, then a shorter one in the same second: the shorter one's
## name sorts first, and was deleted as the oldest.
func _hitches_out_of_range() -> void:
	var hitches := PerfettoHitches.new()
	hitches.budget_ms = 100.0
	hitches.after_seconds = 0.0
	hitches.buffer_kb = 8
	hitches.folder = HITCH_FOLDER
	hitches.keep = 0
	var saved: Array[String] = []
	hitches.hitch_saved.connect(func(path: String, _ms: float) -> void: saved.append(path))
	root.add_child(hitches)
	await _frames_until(hitches.is_recording)
	if not _check(hitches.is_recording(), "an 8 KiB buffer setting still records"):
		hitches.queue_free()
		return
	# Early in a second, so both land in it.
	while fmod(Time.get_unix_time_from_system(), 1.0) > 0.05:
		await process_frame
	for ms in [300, 120]:
		var before := saved.size()
		for frame in PerfettoHitches.SETTLE_FRAMES + 1:
			await process_frame
		OS.delay_msec(ms)
		await _frames_until(func() -> bool: return saved.size() > before)
	if _check(saved.size() == 2, "both hitches were saved: %s" % [saved]):
		_check(FileAccess.file_exists(saved[1]), "keep 0 keeps the newest: %s" % saved[1])
		_check(not FileAccess.file_exists(saved[0]), "and only it")
	hitches.queue_free()
	await process_frame
	for file in DirAccess.get_files_at(HITCH_FOLDER):
		DirAccess.remove_absolute(HITCH_FOLDER.path_join(file))


func _frames_until(done: Callable) -> void:
	var deadline := Time.get_ticks_msec() + TIMEOUT_MSEC
	while not done.call() and Time.get_ticks_msec() < deadline:
		await process_frame
