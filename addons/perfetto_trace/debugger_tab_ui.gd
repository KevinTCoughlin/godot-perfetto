# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
@tool
extends VBoxContainer

## The Perfetto debugger tab's controls and its side of the conversation with
## the game. It knows nothing of the editor's debugger classes: `send` is how
## it speaks, `received()` is how it is spoken to, so a test can stand in for
## both.

## Emitted when a trace has been saved, with its path.
signal trace_saved(path: String)

const TraceServer := preload("res://addons/perfetto_trace/trace_server.gd")
const TRACE_DIR := "user://perfetto"

## Set by the owner: sends one debugger message to the game.
var send := func(_message: String, _data: Array) -> void: pass

var _record := Button.new()
var _buffer := SpinBox.new()
var _categories := LineEdit.new()
var _status := Label.new()
var _open := Button.new()
var _show := Button.new()
var _server := TraceServer.new()

var _running := false
var _recording := false
var _receiving := false
var _pending := false
var _incoming := PackedByteArray()
var _expected := 0
var _last_path := ""
var _last_size := 0
var _save_error := ""


func _init() -> void:
	var row := HBoxContainer.new()
	add_child(row)
	_record.text = "Record"
	_record.custom_minimum_size.x = 96
	_record.pressed.connect(_on_record_pressed)
	row.add_child(_record)

	var buffer_label := Label.new()
	buffer_label.text = "Buffer"
	row.add_child(buffer_label)
	_buffer.min_value = 1
	_buffer.max_value = 1024
	_buffer.value = 16
	_buffer.suffix = "MiB"
	_buffer.tooltip_text = "A ring: a recording longer than this keeps its most recent events."
	row.add_child(_buffer)

	var categories_label := Label.new()
	categories_label.text = "Categories"
	row.add_child(categories_label)
	_categories.placeholder_text = "all (or: game, ai)"
	_categories.tooltip_text = "Comma-separated. Empty records every category."
	_categories.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(_categories)

	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_status)

	var actions := HBoxContainer.new()
	add_child(actions)
	_open.text = "Open in Perfetto UI"
	_open.tooltip_text = (
		"Serves the trace on 127.0.0.1:9001 for a minute and opens ui.perfetto.dev,"
		+ " which reads it from there. The trace does not leave this machine."
	)
	_open.pressed.connect(_on_open_pressed)
	actions.add_child(_open)
	_show.text = "Show in File Manager"
	_show.pressed.connect(_on_show_pressed)
	actions.add_child(_show)

	set_process(false)
	_refresh("Run the project to record.")


func _process(_delta: float) -> void:
	_server.poll()
	if not _server.is_serving():
		set_process(false)


func _exit_tree() -> void:
	_server.stop()


## The game connected to the debugger.
func game_started() -> void:
	_running = true
	_recording = false
	_receiving = false
	_pending = true
	_expected = 0
	_incoming = PackedByteArray()
	_save_error = ""
	_refresh("Asking the game...")
	send.call("perfetto:status", [])


## The game went away.
func game_stopped() -> void:
	var lost := _recording or _receiving
	_running = false
	_recording = false
	_receiving = false
	_pending = false
	_expected = 0
	_incoming = PackedByteArray()
	_save_error = ""
	_refresh(
		"The game stopped; its recording went with it." if lost else "Run the project to record."
	)


## A perfetto:* message from the game. False for one this tab does not know.
func received(message: String, data: Array) -> bool:
	match message:
		"perfetto:state":
			_on_state(data)
		"perfetto:trace_begin":
			if data.is_empty() or not (data[0] is int) or int(data[0]) < 0:
				return true
			_receiving = true
			_pending = false
			_expected = int(data[0])
			_incoming = PackedByteArray()
			_save_error = ""
			_refresh("Receiving the trace...")
		"perfetto:trace_chunk":
			if not _receiving or data.is_empty() or not (data[0] is PackedByteArray):
				return true
			var chunk: PackedByteArray = data[0]
			if chunk.size() > _expected - _incoming.size():
				var total := _incoming.size() + chunk.size()
				_save_error = (
					"The trace arrived larger than expected: %s." % _megabytes(total, _expected)
				)
				_receiving = false
				_recording = false
				_pending = false
				_expected = 0
				_incoming = PackedByteArray()
				_refresh(_save_error)
				return true
			_incoming.append_array(chunk)
			_refresh("Receiving the trace: %s" % _megabytes(_incoming.size(), _expected))
		"perfetto:trace_end":
			if not _receiving:
				return true
			_receiving = false
			_recording = false
			_pending = false
			_save()
		_:
			return false
	return true


func _on_state(data: Array) -> void:
	if data.size() < 4:
		return
	var recording: bool = data[0]
	var ours: bool = data[1]
	var error: Error = data[3]
	_pending = false
	_recording = recording and ours
	if error != OK:
		_save_error = ""
		_refresh("The game answered: %s." % error_string(error))
	elif _receiving:
		var status := "Receiving the trace..."
		if not _incoming.is_empty():
			status = "Receiving the trace: %s" % _megabytes(_incoming.size(), _expected)
		_refresh(status)
	elif recording and not ours:
		_save_error = ""
		_refresh("The game is recording to a file of its own; it has to stop first.")
	elif _recording:
		_save_error = ""
		_refresh("Recording. Perfetto SDK %s." % data[2])
	elif not _save_error.is_empty():
		_refresh(_save_error)
	elif _last_path.is_empty():
		_refresh("Ready. Perfetto SDK %s." % data[2])
	else:
		_refresh("")


func _on_record_pressed() -> void:
	if not _running or _receiving or _pending:
		return
	if _recording:
		_pending = true
		send.call("perfetto:stop", [])
		_refresh("Stopping...")
		return
	_pending = true
	_save_error = ""
	_refresh("Starting...")
	var categories := PackedStringArray()
	for name in _categories.text.split(",", false):
		if not name.strip_edges().is_empty():
			categories.append(name.strip_edges())
	send.call("perfetto:start", [int(_buffer.value) * 1024, categories])


func _save() -> void:
	if _incoming.size() != _expected:
		_save_error = "The trace arrived short: %s." % _megabytes(_incoming.size(), _expected)
		_expected = 0
		_incoming = PackedByteArray()
		_refresh(_save_error)
		return
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(TRACE_DIR))
	var stamp := Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	var path := "%s/trace_%s.perfetto-trace" % [TRACE_DIR, stamp]
	# Two traces saved in the same second would share a name, and the second
	# would replace the first. `_2` sorts after it, as hitches' names do.
	var taken := 1
	while FileAccess.file_exists(path):
		taken += 1
		path = "%s/trace_%s_%d.perfetto-trace" % [TRACE_DIR, stamp, taken]
	var size := _incoming.size()
	var error := write_trace(path, _incoming)
	_expected = 0
	_incoming = PackedByteArray()
	if error != OK:
		_save_error = "Could not write %s: %s." % [path, error_string(error)]
		_refresh(_save_error)
		return
	_save_error = ""
	_last_path = ProjectSettings.globalize_path(path)
	_last_size = size
	_refresh("")
	trace_saved.emit(_last_path)


## Writes `bytes` to `path`. Not OK unless the whole of it is in the file: a
## full disk can refuse the last of a write only when the file is closed, so
## the file's length is the one sure sign. Any truncated file is removed on
## failure.
static func write_trace(path: String, bytes: PackedByteArray) -> Error:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	var stored := file.store_buffer(bytes)
	file.close()
	file = FileAccess.open(path, FileAccess.READ)
	var ok := stored and file != null and file.get_length() == bytes.size()
	if file != null:
		file.close()
	if not ok:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
		return ERR_FILE_CANT_WRITE
	return OK


func _on_open_pressed() -> void:
	var file := FileAccess.open(_last_path, FileAccess.READ)
	if file == null:
		_refresh("Could not read %s: %s." % [_last_path, error_string(FileAccess.get_open_error())])
		return
	var length := file.get_length()
	var bytes := file.get_buffer(length)
	file.close()
	if bytes.size() != length:
		_refresh("Could not read %s: %s." % [_last_path, error_string(ERR_FILE_CANT_READ)])
		return
	var address := _server.serve(bytes, _last_path.get_file())
	if address.is_empty():
		_refresh("Port 9001 is in use: open %s at ui.perfetto.dev by hand." % _last_path)
		return
	set_process(true)
	OS.shell_open(address)


func _on_show_pressed() -> void:
	OS.shell_show_in_file_manager(_last_path)


## Buttons from state; `text` as the status, or the last trace when empty.
func _refresh(text: String) -> void:
	_record.text = "Stop" if _recording else "Record"
	_record.disabled = not _running or _receiving or _pending
	_buffer.editable = _running and not _recording and not _receiving and not _pending
	_categories.editable = _running and not _recording and not _receiving and not _pending
	_open.disabled = _last_path.is_empty()
	_show.disabled = _last_path.is_empty()
	if text.is_empty() and not _last_path.is_empty():
		text = "Saved %s (%s)." % [_last_path, _megabytes(_last_size, 0)]
	_status.text = text


func _megabytes(bytes: int, of: int) -> String:
	if of > 0:
		return "%.1f of %.1f MiB" % [bytes / 1048576.0, of / 1048576.0]
	return "%.1f MiB" % (bytes / 1048576.0)
