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

	# A stray trace_end or trace_chunk with no active transfer (or after the
	# game stopped/restarted mid-transfer) must not write a 0-byte trace file
	# or overwrite the previous saved trace.
	tab = TabUi.new()
	saved.clear()
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.game_started()
	var valid_trace := PackedByteArray([7, 8, 9])
	tab.received("perfetto:trace_begin", [valid_trace.size()])
	tab.received("perfetto:trace_chunk", [valid_trace])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(saved.size() == 1, "baseline trace saved before stray transfer messages")
	var valid_path := saved[0] if saved.size() == 1 else ""
	var before_stray := DirAccess.get_files_at(trace_dir)
	before_stray.sort()

	# Duplicate/stray trace_end after save must be ignored.
	tab.received("perfetto:trace_end", [])
	# Stray trace_chunk without trace_begin must be ignored.
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2])])
	# An interrupted transfer followed by game_stopped() and a trailing trace_end.
	tab.received("perfetto:trace_begin", [10])
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2, 3])])
	tab.game_stopped()
	tab.received("perfetto:trace_end", [])
	# An interrupted transfer followed by game_started() must discard prior chunks.
	tab.game_started()
	tab.received("perfetto:trace_begin", [4])
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2, 3, 4])])
	tab.game_started()
	tab.received("perfetto:trace_end", [])

	var after_stray := DirAccess.get_files_at(trace_dir)
	after_stray.sort()
	_check(saved.size() == 1, "stray trace_end must not emit trace_saved (%d)" % saved.size())
	_check(after_stray == before_stray, "stray trace_end must not create empty files on disk")
	_check(tab._last_path == valid_path, "stray trace_end must preserve previous _last_path")
	_check(tab._incoming.is_empty(), "stray chunks and restarts leave _incoming empty")
	if not valid_path.is_empty():
		DirAccess.remove_absolute(valid_path)
	tab.free()

	# While a trace transfer is active (_receiving), recording controls stay
	# disabled so pressing the button cannot send duplicate stop/start messages
	# mid-transfer, and disconnecting mid-transfer reports the lost recording.
	tab = TabUi.new()
	var sent_messages: Array[Array] = []
	tab.send = func(message: String, data: Array) -> void: sent_messages.append([message, data])
	tab.game_started()
	sent_messages.clear()
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	tab.received("perfetto:trace_begin", [10])
	_check(tab._record.disabled, "record/stop button is disabled while receiving a trace")
	_check(not tab._buffer.editable, "buffer spinbox is disabled while receiving a trace")
	_check(not tab._categories.editable, "categories edit is disabled while receiving a trace")
	tab._on_record_pressed()
	_check(
		sent_messages.is_empty(),
		(
			"pressing record/stop during an active transfer must not send messages: %s"
			% [sent_messages]
		)
	)
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2, 3])])
	_check(tab._record.disabled, "record/stop button stays disabled across chunks")
	# Even if a trailing state clears _recording before transfer finishes,
	# controls stay disabled and game_stopped() still reports a lost recording.
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(tab._record.disabled, "record/stop stays disabled until trace_end")
	_check(not tab._buffer.editable, "buffer spinbox stays disabled until trace_end")
	_check(not tab._categories.editable, "categories edit stays disabled until trace_end")
	tab._on_record_pressed()
	_check(sent_messages.is_empty(), "pressing record while still receiving sends nothing")
	tab.game_stopped()
	_check(
		tab._status.text == "The game stopped; its recording went with it.",
		"stopping mid-transfer reports a lost recording: %s" % tab._status.text
	)
	# Completing a transfer re-enables the controls once the game is idle.
	tab.game_started()
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	tab.received("perfetto:trace_begin", [2])
	tab.received("perfetto:trace_chunk", [PackedByteArray([4, 5])])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(not tab._record.disabled, "record button re-enables after transfer finishes")
	_check(tab._buffer.editable, "buffer spinbox re-enables after transfer finishes")
	_check(tab._categories.editable, "categories edit re-enables after transfer finishes")
	if not tab._last_path.is_empty():
		DirAccess.remove_absolute(tab._last_path)
	tab.free()

	# Pending debugger requests (initial status, start, stop) must disable
	# recording controls until the game answers so double-clicks cannot send
	# duplicate start/stop messages, and trace_end must clear _recording even
	# before the trailing state arrives.
	tab = TabUi.new()
	sent_messages.clear()
	tab.send = func(message: String, data: Array) -> void: sent_messages.append([message, data])
	tab.game_started()
	_check(tab._record.disabled, "record button stays disabled until initial status arrives")
	_check(not tab._buffer.editable, "buffer spinbox stays disabled until initial status arrives")
	_check(
		not tab._categories.editable, "categories edit stays disabled until initial status arrives"
	)
	sent_messages.clear()
	tab._on_record_pressed()
	_check(
		sent_messages.is_empty(),
		"pressing record before initial status arrives sends nothing: %s" % [sent_messages]
	)
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(not tab._record.disabled, "record button enables once initial status arrives")

	tab._on_record_pressed()
	_check(sent_messages.size() == 1 and sent_messages[0][0] == "perfetto:start", "sends start")
	_check(tab._record.disabled, "record button disables while start request is pending")
	_check(not tab._buffer.editable, "buffer spinbox disables while start request is pending")
	_check(not tab._categories.editable, "categories edit disables while start request is pending")
	tab._on_record_pressed()
	_check(
		sent_messages.size() == 1,
		"second press while start is pending must not send duplicate start: %s" % [sent_messages]
	)

	tab.received("perfetto:state", [true, true, "v0.0", OK])
	_check(not tab._record.disabled and tab._record.text == "Stop", "stop button enables on start")
	sent_messages.clear()
	tab._on_record_pressed()
	_check(sent_messages.size() == 1 and sent_messages[0][0] == "perfetto:stop", "sends stop")
	_check(tab._record.disabled, "stop button disables while stop request is pending")
	tab._on_record_pressed()
	_check(
		sent_messages.size() == 1,
		"second press while stop is pending must not send duplicate stop: %s" % [sent_messages]
	)

	tab.received("perfetto:trace_begin", [2])
	tab.received("perfetto:trace_chunk", [PackedByteArray([6, 7])])
	tab.received("perfetto:trace_end", [])
	_check(not tab._recording, "trace_end clears recording before trailing state arrives")
	_check(
		tab._record.text == "Record",
		"record button does not revert to Stop between trace_end and trailing state"
	)
	if not tab._last_path.is_empty():
		DirAccess.remove_absolute(tab._last_path)
	tab.free()

	# Chunks exceeding the declared trace_begin size must abort the transfer
	# immediately instead of growing _incoming and misreporting it as short.
	tab = TabUi.new()
	saved.clear()
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.game_started()
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	tab.received("perfetto:trace_begin", [4])
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2, 3])])
	tab.received("perfetto:trace_chunk", [PackedByteArray([4, 5, 6])])
	_check(not tab._receiving, "oversized chunk aborts active transfer immediately")
	_check(not tab._recording, "oversized chunk clears recording flag")
	_check(tab._incoming.is_empty(), "oversized chunk drops buffered bytes immediately")
	_check(
		tab._status.text.begins_with("The trace arrived larger than expected: "),
		"oversized chunk reports overflow error: %s" % tab._status.text
	)
	tab.received("perfetto:trace_chunk", [PackedByteArray([7, 8])])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(saved.is_empty(), "oversized transfer must not emit trace_saved")
	_check(tab._incoming.is_empty(), "trailing chunks after overflow are ignored")
	_check(
		tab._status.text.begins_with("The trace arrived larger than expected: "),
		"overflow error survives trace_end and trailing state: %s" % tab._status.text
	)
	tab.free()

	# A non-error perfetto:state arriving mid-transfer must not replace the
	# active receiving status with Ready, Recording, or a previous Saved path.
	tab = TabUi.new()
	saved.clear()
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.game_started()
	tab.received("perfetto:trace_begin", [1024])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(
		tab._status.text == "Receiving the trace...",
		"state before first chunk keeps receiving status: %s" % tab._status.text
	)
	tab.received("perfetto:trace_chunk", [PackedByteArray([1, 2, 3, 4])])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(
		tab._status.text.begins_with("Receiving the trace: "),
		"trailing idle state keeps chunk progress status: %s" % tab._status.text
	)
	tab.received("perfetto:state", [true, true, "v0.0", OK])
	_check(
		tab._status.text.begins_with("Receiving the trace: "),
		"stale recording state keeps chunk progress status: %s" % tab._status.text
	)
	var rest := PackedByteArray()
	rest.resize(1020)
	tab.received("perfetto:trace_chunk", [rest])
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(saved.size() == 1, "first trace saved before second transfer")
	tab.received("perfetto:trace_begin", [10])
	tab.received("perfetto:trace_chunk", [PackedByteArray([9])])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	_check(
		tab._status.text.begins_with("Receiving the trace: "),
		"state mid-transfer does not revert to previous Saved status: %s" % tab._status.text
	)
	tab.received("perfetto:trace_end", [])
	tab.received("perfetto:state", [false, false, "v0.0", OK])
	if not tab._last_path.is_empty():
		DirAccess.remove_absolute(tab._last_path)
	tab.free()

	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("save trace test: ok")
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("save trace test: %s" % what)
