# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends Logger

## Collects the errors logged while it is installed with OS.add_logger().
## Logger is Godot 4.5's, so tests/trace_server_fuzz.gd loads this only where
## the class exists.

var errors := PackedStringArray()
var _mutex := Mutex.new()


func _log_error(
	function: String,
	_file: String,
	_line: int,
	code: String,
	rationale: String,
	_editor_notify: bool,
	_error_type: int,
	_script_backtrace: Array[ScriptBacktrace]
) -> void:
	_mutex.lock()
	errors.append("%s: %s %s" % [function, code, rationale])
	_mutex.unlock()


func _log_message(message: String, error: bool) -> void:
	if error:
		_mutex.lock()
		errors.append(message.strip_edges())
		_mutex.unlock()
