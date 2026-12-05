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

	func end() -> void:
		pass

	func scope(_name_of_slice: String, _args: Dictionary = {}) -> RefCounted:
		return null

	func instant(_name_of_instant: String, _args: Dictionary = {}) -> void:
		pass

	func counter(_name_of_counter: String, _value: float) -> void:
		pass

	func begin_on(_track: String, _name_of_slice: String, _args: Dictionary = {}, _id := 0) -> void:
		pass

	func end_on(_track: String, _id := 0) -> void:
		pass

	func instant_on(
		_track: String, _name_of_instant: String, _args: Dictionary = {}, _id := 0
	) -> void:
		pass


var _trace: Object = null


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")


## Whether the library is loaded on this platform.
func is_available() -> bool:
	return _trace != null


func is_enabled() -> bool:
	return _trace != null and _trace.is_enabled()


func begin(name_of_slice: String, args: Dictionary = {}) -> void:
	if _trace:
		_trace.begin(name_of_slice, args)


func end() -> void:
	if _trace:
		_trace.end()


## Null where there is no library, as it is while nothing records.
func scope(name_of_slice: String, args: Dictionary = {}) -> RefCounted:
	return _trace.scope(name_of_slice, args) if _trace else null


func instant(name_of_instant: String, args: Dictionary = {}) -> void:
	if _trace:
		_trace.instant(name_of_instant, args)


func counter(name_of_counter: String, value: float) -> void:
	if _trace:
		_trace.counter(name_of_counter, value)


func begin_on(track: String, name_of_slice: String, args: Dictionary = {}, id := 0) -> void:
	if _trace:
		_trace.begin_on(track, name_of_slice, args, id)


func end_on(track: String, id := 0) -> void:
	if _trace:
		_trace.end_on(track, id)


func instant_on(track: String, name_of_instant: String, args: Dictionary = {}, id := 0) -> void:
	if _trace:
		_trace.instant_on(track, name_of_instant, args, id)


## A PerfettoCategory, or where there is no library an object with the same
## methods that does nothing. Null for a name the library refuses.
func category(name_of_category: String) -> RefCounted:
	if _trace:
		return _trace.category(name_of_category)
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
