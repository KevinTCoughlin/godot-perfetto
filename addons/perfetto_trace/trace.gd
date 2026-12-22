# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends Node

## The PerfettoTrace API for a game that also runs where the library does not
## exist (iOS, the web): every call goes to the singleton when
## there is one and does nothing when there is not.
##
## Scripts that name `PerfettoTrace` directly do not compile on those
## platforms. Add this script as an autoload instead (the plugin in this
## folder adds it as `Trace`) and write `Trace.begin("spawn")`. It costs one
## more GDScript call per event than the singleton.


## A category on a platform with no library: the same methods, doing nothing.
class NoCategory:
	extends RefCounted
	var _name: String

	func _init(name: String) -> void:
		_name = name

	func get_name() -> String:
		return _name

	func is_enabled() -> bool:
		return false

	func begin(_name_of_slice: String, _args: Dictionary = {}) -> void:
		pass

	func end(_args: Dictionary = {}) -> void:
		pass

	func scope(_name_of_slice: String, _args: Dictionary = {}) -> RefCounted:
		return null

	func instant(_name_of_instant: String, _args: Dictionary = {}) -> void:
		pass

	func counter(_name_of_counter: String, _value: float, _unit := "") -> void:
		pass

	func begin_on(_track: String, _name_of_slice: String, _args: Dictionary = {}, _id := 0) -> void:
		pass

	func end_on(_track: String, _id := 0, _args: Dictionary = {}) -> void:
		pass

	func instant_on(
		_track: String, _name_of_instant: String, _args: Dictionary = {}, _id := 0
	) -> void:
		pass


## Project settings the plugin registers, with what they are when unset. As
## an autoload this node adds what they ask for, so a trace has frames,
## counters and errors in it before the game marks anything itself.
const SETTINGS := {
	"perfetto_trace/automatic/frame_slices": true,
	"perfetto_trace/automatic/monitors": true,
	"perfetto_trace/automatic/render_times": false,
	"perfetto_trace/automatic/errors": true,
	"perfetto_trace/hitches/enabled": false,
	"perfetto_trace/hitches/budget_ms": 50.0,
	"perfetto_trace/hitches/buffer_kb": 8192,
	"perfetto_trace/hitches/keep": 5,
}

## Godot 4.5 and newer can hand every error and warning to a script. Compiled
## from this text only there: an older editor would refuse a file that names
## the Logger class.
const ERROR_LOGGER := """
extends Logger

var _category: Object


func _log_error(
	function: String, file: String, line: int, code: String, rationale: String,
	_editor_notify: bool, error_type: int, _script_backtraces: Array
) -> void:
	if _category.is_enabled():
		var kind: String = ["error", "warning", "script error", "shader error"][clampi(error_type, 0, 3)]
		_category.instant(kind, {
			"message": rationale if not rationale.is_empty() else code,
			"at": "%s:%d" % [file, line],
			"function": function,
		})


func _log_message(_message: String, _error: bool) -> void:
	pass
"""

## The PerfettoHitches node this autoload added, if the project asks for one.
var hitches: Node = null

var _trace: Object = null
var _error_logger: RefCounted = null


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")


func _ready() -> void:
	if _trace == null:
		return
	if _setting("automatic/frame_slices"):
		add_child(preload("res://addons/perfetto_trace/perfetto_frames.gd").new())
	if _setting("automatic/monitors") or _setting("automatic/render_times"):
		var monitors: Node = preload("res://addons/perfetto_trace/perfetto_monitors.gd").new()
		if not _setting("automatic/monitors"):
			monitors.monitors = {}
			monitors.custom_monitors = false
		monitors.render_times = _setting("automatic/render_times")
		add_child(monitors)
	if _setting("automatic/errors") and ClassDB.class_exists("Logger"):
		var script := GDScript.new()
		script.source_code = ERROR_LOGGER
		if script.reload() == OK:
			_error_logger = script.new()
			_error_logger.set("_category", _trace.category("log"))
			OS.call("add_logger", _error_logger)
	if _setting("hitches/enabled"):
		hitches = preload("res://addons/perfetto_trace/perfetto_hitches.gd").new()
		hitches.budget_ms = _setting("hitches/budget_ms")
		hitches.buffer_kb = _setting("hitches/buffer_kb")
		hitches.keep = _setting("hitches/keep")
		add_child(hitches)


func _exit_tree() -> void:
	if _error_logger != null:
		OS.call("remove_logger", _error_logger)
		_error_logger = null


func _setting(name: String) -> Variant:
	var path := "perfetto_trace/%s" % name
	return ProjectSettings.get_setting(path, SETTINGS[path])


## Whether the library is loaded on this platform.
func is_available() -> bool:
	return _trace != null


func is_enabled() -> bool:
	return _trace != null and _trace.is_enabled()


func begin(name_of_slice: String, args: Dictionary = {}) -> void:
	if _trace:
		_trace.begin(name_of_slice, args)


## `args` are added to the slice it closes.
func end(args: Dictionary = {}) -> void:
	if _trace:
		_trace.end(args)


## Null where there is no library, as it is while nothing records.
func scope(name_of_slice: String, args: Dictionary = {}) -> RefCounted:
	return _trace.scope(name_of_slice, args) if _trace else null


func instant(name_of_instant: String, args: Dictionary = {}) -> void:
	if _trace:
		_trace.instant(name_of_instant, args)


func counter(name_of_counter: String, value: float, unit := "") -> void:
	if _trace:
		_trace.counter(name_of_counter, value, unit)


func begin_on(track: String, name_of_slice: String, args: Dictionary = {}, id := 0) -> void:
	if _trace:
		_trace.begin_on(track, name_of_slice, args, id)


func end_on(track: String, id := 0, args: Dictionary = {}) -> void:
	if _trace:
		_trace.end_on(track, id, args)


func instant_on(track: String, name_of_instant: String, args: Dictionary = {}, id := 0) -> void:
	if _trace:
		_trace.instant_on(track, name_of_instant, args, id)


## A PerfettoCategory, or where there is no library an object with the same
## methods that does nothing. Null for a name the library refuses.
func category(name_of_category: String) -> RefCounted:
	if _trace:
		return _trace.category(name_of_category)
	if (
		name_of_category.is_empty()
		or name_of_category.contains(",")
		or name_of_category.contains("*")
		or name_of_category.contains('"')
	):
		push_error("PerfettoTrace: a category needs a name, without commas, asterisks or quotes.")
		return null
	return NoCategory.new(name_of_category)


## The next slice or instant this thread begins is a step of flow `id`.
func flow(id: int) -> void:
	if _trace != null:
		_trace.flow(id)


## ERR_UNAVAILABLE where there is no library.
func start_recording(
	path: String, buffer_kb := 16384, categories := PackedStringArray(), streaming := false
) -> Error:
	if _trace == null:
		return ERR_UNAVAILABLE
	return _trace.start_recording(path, buffer_kb, categories, streaming)


func stop_recording() -> Error:
	return _trace.stop_recording() if _trace else ERR_UNAVAILABLE


func is_recording() -> bool:
	return _trace != null and _trace.is_recording()


func has_system_backend() -> bool:
	return _trace != null and _trace.has_system_backend()


## Empty where there is no library.
func get_sdk_version() -> String:
	return _trace.get_sdk_version() if _trace else ""
