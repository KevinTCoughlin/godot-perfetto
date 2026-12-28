# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Odd input to every call, and threads emitting while the main thread starts
## and stops recordings. Nothing here may crash the game or leave a recording
## running; scripts/run_tests.sh then checks that the first trace still reads.

const ODD_PATH := "user://odd.perfetto-trace"
const RACE_PATH := "user://race.perfetto-trace"
const THREADS := 6
const ROUNDS := 40

var _failures: PackedStringArray = []
var _stop_threads := false


func _initialize() -> void:
	_odd_input()
	_race()
	for failure in _failures:
		push_error(failure)
	print("stress test: %s" % ("ok" if _failures.is_empty() else "FAILED"))
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> bool:
	if not ok:
		_failures.append(what)
	return ok


func _odd_input() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	_check(trace.start_recording(ODD_PATH, 8192) == OK, "start")
	var strings: Array[String] = [
		"",
		String.chr(0),
		"a" + String.chr(0) + "b",
		String.chr(0xD800),  # a lone surrogate: not UTF-8 at all
		"é" + String.chr(0xDFFF),
		"🦊\u202ertl",
		# Long, but not past the buffer: more than the buffer holds written
		# within one incremental_state_period_ms() leaves nothing readable.
		"x".repeat(1 << 16),
		'\n\t"\\',
	]
	for text in strings:
		trace.begin(text, {text: text, 1: text, "nested": {"a": [text]}})
		trace.instant(text, {text: NAN})
		trace.counter(text, NAN)
		# The same track again, with the odd text as its unit.
		trace.counter(text, INF, text)
		trace.begin_on(text, text, {}, -1)
		trace.instant_on(text, text, {}, 1 << 62)
		trace.end_on(text, -1)
		trace.end()
		# Null for a name the library refuses (empty, or with a quote).
		var category: Object = trace.category(text)
		if category != null:
			category.begin(text)
			category.end()
			category.instant_on(text, text)
			category.counter(text, -INF, text)
	# That burst (about 1 MB in a few milliseconds, single events over
	# 256 KiB) can outrun the SDK's 256 KiB shared memory, which drops what
	# does not fit (TrackEvent's kDrop policy). Idle so the service can drain
	# that memory: events written while it is still full are dropped too. The
	# thread's events stay unreadable until it next writes its incremental
	# state. A loaded runner (macOS CI did) can delay the session's 1 s clear
	# past this wait, so the library starts that state over once the writer
	# reports a drop. What follows that must read.
	OS.delay_msec(1100)
	# Ends with nothing open, on the thread and on a track.
	for i in 10:
		trace.end()
		trace.end_on("never begun", i)
	# Flow ids at the extremes, and flows that never end.
	for id in [1, -1, -9223372036854775808, 9223372036854775807]:
		trace.flow(id)
		trace.begin("flow step")
		trace.end()
	trace.flow(5)
	trace.end()
	trace.counter("a counter does not take the flow", 1)
	trace.instant("after_odd")
	_check(trace.stop_recording() == OK, "stop after the odd input")

	# A scope opened in one recording and released in the next.
	_check(trace.start_recording("user://held.perfetto-trace", 1024) == OK, "start again")
	var held: Object = trace.scope("held across recordings")
	_check(trace.stop_recording() == OK, "stop with a scope open")
	_check(trace.start_recording("user://held.perfetto-trace", 1024, [""]) == OK, "restart")
	held = null
	_check(trace.stop_recording() == OK, "stop the restarted one")


func _race() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	var threads: Array[Thread] = []
	for i in THREADS:
		var thread := Thread.new()
		thread.start(_emit.bind(trace, i))
		threads.append(thread)
	for round in ROUNDS:
		var streaming := round % 3 == 0
		var started: int = trace.start_recording(RACE_PATH, 64 + 64 * (round % 4), [], streaming)
		_check(started == OK, "race: start %d returned %d" % [round, started])
		OS.delay_msec(round % 7)
		var stopped: int = trace.stop_recording()
		_check(stopped == OK, "race: stop %d returned %d" % [round, stopped])
	_stop_threads = true
	for thread in threads:
		thread.wait_to_finish()
	_check(not trace.is_recording(), "nothing left recording")


func _emit(trace: Object, index: int) -> void:
	var category: Object = trace.category("race")
	var n := 0
	while not _stop_threads:
		n += 1
		trace.flow(n * THREADS + index)
		trace.begin("work", {"n": n})
		var scope: Object = trace.scope("scope")
		category.begin_on("shared", "step", {}, n % 3)
		# One track, its unit changing under the recordings.
		trace.counter("thread %d" % index, n, "ms" if n % 2 == 0 else "bytes")
		category.end_on("shared", n % 3)
		scope = null
		trace.end()
		if n % 50 == 0:
			trace.category("made on a thread %d" % (n % 7))
