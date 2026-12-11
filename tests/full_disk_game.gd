# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Started by scripts/run_tests.sh with PERFETTO_TEST_FULL_DIR naming a
## 64 KiB tmpfs: every way a trace reaches a full disk must fail the stop,
## not hand the game a cut-short file as a good trace.

var _failures: PackedStringArray = []


func _initialize() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	var full := OS.get_environment("PERFETTO_TEST_FULL_DIR")

	# Streamed: the disk fills while it runs.
	_check(trace.start_recording(full.path_join("streamed.perfetto-trace"), 1024, [], true) == OK)
	_fill(trace)
	OS.delay_msec(1500)
	_fill(trace)
	_expect_failure(trace.stop_recording(), "a streamed recording that filled the disk")

	# The disk is full now. Streamed, stopped before its first write: only the
	# write at the stop fails.
	_check(trace.start_recording(full.path_join("late.perfetto-trace"), 1024, [], true) == OK)
	trace.instant("late")
	_expect_failure(trace.stop_recording(), "a streamed recording written only at the stop")

	# Kept in memory: a trace small enough to sit in a write buffer until the
	# file is closed.
	_check(trace.start_recording(full.path_join("memory.perfetto-trace"), 64) == OK)
	trace.instant("memory")
	_expect_failure(trace.stop_recording(), "a recording kept in memory")

	_check(not trace.is_recording())
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("full disk test: ok")
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool) -> void:
	if not ok:
		_failures.append("full disk test: a recording did not start or stop as expected")


func _expect_failure(error: Error, what: String) -> void:
	if error != ERR_FILE_CANT_WRITE:
		_failures.append(
			"%s stopped with %s, not ERR_FILE_CANT_WRITE" % [what, error_string(error)]
		)


## More than the disk holds.
func _fill(trace: Object) -> void:
	for i in 2000:
		trace.instant("filler", {"i": i, "text": "a long enough argument to fill the disk quickly"})
