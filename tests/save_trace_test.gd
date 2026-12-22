# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Started by scripts/run_tests.sh under a file size limit of
## PERFETTO_TEST_LIMIT_KB, as a full disk would cut a write short: the Perfetto
## tab must say that a trace it could not write whole was not saved.

const TabUi := preload("res://addons/perfetto_trace/debugger_tab_ui.gd")

var _failures: PackedStringArray = []


func _initialize() -> void:
	var limit := int(OS.get_environment("PERFETTO_TEST_LIMIT_KB")) * 1024
	_check(limit > 0, "PERFETTO_TEST_LIMIT_KB is not set")
	var small := PackedByteArray()
	small.resize(1024)
	var big := PackedByteArray()
	big.resize(limit * 4)

	_check(TabUi.write_trace("user://small.perfetto-trace", small) == OK, "a small trace")
	_check(
		TabUi.write_trace("user://big.perfetto-trace", big) == ERR_FILE_CANT_WRITE,
		"a trace over the limit is not written"
	)
	_check(
		not FileAccess.file_exists("user://big.perfetto-trace"),
		"a truncated trace file is removed after a failed write"
	)
	_check(
		TabUi.write_trace("user://missing/dir/x.perfetto-trace", small) != OK,
		"a file that cannot be opened"
	)

	# The tab itself, sent a trace too big to write.
	var trace_dir := ProjectSettings.globalize_path(TabUi.TRACE_DIR)
	var before_files := (
		DirAccess.get_files_at(trace_dir)
		if DirAccess.dir_exists_absolute(trace_dir)
		else PackedStringArray()
	)
	before_files.sort()
	var tab := TabUi.new()
	var saved: PackedStringArray = []
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.game_started()
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	_check(tab.received("perfetto:trace_begin", [big.size()]), "trace_begin")
	_check(tab.received("perfetto:trace_chunk", [big]), "trace_chunk")
	_check(tab.received("perfetto:trace_end", []), "trace_end")
	# The game always follows trace_end with its stopped state.
	_check(tab.received("perfetto:state", [false, false, "v0.0", OK]), "state after failed save")
	_check(saved.is_empty(), "the tab did not report a trace saved")
	var after_files := (
		DirAccess.get_files_at(trace_dir)
		if DirAccess.dir_exists_absolute(trace_dir)
		else PackedStringArray()
	)
	after_files.sort()
	_check(after_files == before_files, "a failed tab save leaves no partial trace behind")
	_check(
		tab._status.text.begins_with("Could not write "),
		"write error survives the trailing state: %s" % tab._status.text
	)
	_check(not tab._recording, "recording flag cleared after failed save")
	_check(tab._incoming.is_empty(), "failed trace buffer is dropped")
	_check(tab._open.disabled, "nothing to open")
	tab.free()

	# Two traces saved within a second are two files, not one written over.
	tab = TabUi.new()
	saved.clear()
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.game_started()
	for content: int in [1, 2]:
		var trace := PackedByteArray([content])
		tab.received("perfetto:trace_begin", [trace.size()])
		tab.received("perfetto:trace_chunk", [trace])
		tab.received("perfetto:trace_end", [])
		tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(saved.size() == 2, "both traces saved: %s" % [saved])
	if saved.size() == 2:
		_check(saved[0] != saved[1], "each under a name of its own: %s" % [saved])
		_check(
			FileAccess.get_file_as_bytes(saved[0]) == PackedByteArray([1]),
			"the first trace is still the first"
		)
		_check(
			FileAccess.get_file_as_bytes(saved[1]) == PackedByteArray([2]),
			"the second trace is the second"
		)

	# A later failed write or short trace must not revert the status to the
	# previous trace's "Saved ..." message when the trailing state arrives.
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	tab.received("perfetto:trace_begin", [big.size()])
	tab.received("perfetto:trace_chunk", [big])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(
		tab._status.text.begins_with("Could not write "),
		"write error is not replaced by previous save: %s" % tab._status.text
	)
	_check(tab._incoming.is_empty(), "failed write drops its buffer")

	tab.received("perfetto:state", [true, true, "v0.0", OK])
	tab.received("perfetto:trace_begin", [10])
	tab.received("perfetto:trace_chunk", [PackedByteArray([1])])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(
		tab._status.text.begins_with("The trace arrived short: "),
		"short trace error survives the trailing state: %s" % tab._status.text
	)
	_check(tab._incoming.is_empty(), "short trace drops its buffer")

	# Starting another recording clears the previous save error.
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	_check(
		tab._status.text == "Recording. Perfetto SDK v0.0.",
		"new recording clears save error: %s" % tab._status.text
	)

	# Opening a saved trace that was deleted reports a read error instead of
	# serving empty bytes, and idle state refreshes do not re-read the file.
	var deleted_trace := PackedByteArray()
	deleted_trace.resize(131072)
	saved.clear()
	tab.received("perfetto:trace_begin", [deleted_trace.size()])
	tab.received("perfetto:trace_chunk", [deleted_trace])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(saved.size() == 1, "saved trace before deletion")
	if saved.size() == 1:
		DirAccess.remove_absolute(saved[0])
		tab.received("perfetto:state", [false, false, "v0.0", OK])
		_check(
			tab._status.text.ends_with("(0.1 MiB)."),
			"idle refresh keeps recorded trace size without re-reading disk: %s" % tab._status.text
		)
		var blocker := TCPServer.new()
		var blocked := blocker.listen(TabUi.TraceServer.PORT, "127.0.0.1") == OK
		tab._on_open_pressed()
		if blocked:
			blocker.stop()
		_check(
			tab._status.text.begins_with("Could not read "),
			"opening a missing trace reports a read error: %s" % tab._status.text
		)
		_check(not tab._server.is_serving(), "opening a missing trace does not start the server")
	tab.free()

	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("save trace test: ok")
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("save trace test: %s" % what)
