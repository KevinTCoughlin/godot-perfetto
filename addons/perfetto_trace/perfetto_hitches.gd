# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name PerfettoHitches
extends Node

## Keeps a recording running in a ring buffer and saves it when a frame takes
## longer than `budget_ms`: the trace holds the seconds that led up to the
## hitch, and `after_seconds` of what followed.
##
## The `Trace` autoload adds one when the project setting
## `perfetto_trace/hitches/enabled` is on. While it runs it owns the game's
## one in-process recording: `start_recording()` and the editor's Perfetto tab
## are refused until `paused` is set. If something else is already recording
## it waits for that to end.

## Emitted after a trace is written, with its path and the frame's length.
signal hitch_saved(path: String, frame_ms: float)

const CATEGORY := "frames"
const PENDING_NAME := "hitch_recording.perfetto-trace"
## Frames not judged after a save or a start: writing the trace is itself slow.
const SETTLE_FRAMES := 3
const RETRY_MSEC := 1000

## A frame longer than this is a hitch.
@export var budget_ms := 50.0
## The ring buffer: how far back a saved trace reaches.
@export_range(64, 1048576) var buffer_kb := 8192
## How much of what follows a hitch to record before saving.
@export var after_seconds := 0.5
## Where traces are written.
@export var folder := "user://perfetto"
## The oldest traces beyond this many are deleted.
@export_range(1, 1000) var keep := 5
## Set to give the recording up, to record another way; clear to take it back.
@export var paused := false:
	set(value):
		paused = value
		if paused:
			_abandon()

var _trace: Object = null
var _category: Object = null
var _owning := false
var _recording_path := ""
var _last_usec := 0
var _settle := SETTLE_FRAMES
var _retry_at := 0
var _save_at := 0
var _worst_ms := 0.0


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")
		_category = _trace.category(CATEGORY)
	process_mode = Node.PROCESS_MODE_ALWAYS
	# After the game's nodes: the frame is measured once its work is done.
	process_priority = 1001


func _ready() -> void:
	set_process(_trace != null)


func _exit_tree() -> void:
	_abandon()


func _process(_delta: float) -> void:
	# The engine's delta is scaled and capped; a hitch is wall time.
	var now := Time.get_ticks_usec()
	var frame_ms := (now - _last_usec) / 1000.0
	_last_usec = now
	if paused:
		return
	if not _owning:
		if now / 1000 >= _retry_at:
			_start()
		return
	if _settle > 0:
		_settle -= 1
		return
	if frame_ms > budget_ms:
		_category.instant("hitch", {"ms": frame_ms, "budget_ms": budget_ms})
		_worst_ms = maxf(_worst_ms, frame_ms)
		if _save_at == 0:
			_save_at = now + int(after_seconds * 1e6)
	if _save_at != 0 and now >= _save_at:
		_save()


## Whether the recording running now is this node's.
func is_recording() -> bool:
	return _owning


func _pending_path() -> String:
	return folder.path_join(PENDING_NAME)


func _start() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(folder))
	var pending := _pending_path()
	# The project setting is not held to the inspector's range: a size the
	# library refuses logged an error every second and recorded nothing.
	_owning = _trace.start_recording(pending, clampi(buffer_kb, 64, 1048576)) == OK
	_recording_path = pending if _owning else ""
	_retry_at = Time.get_ticks_msec() + RETRY_MSEC
	_settle = SETTLE_FRAMES
	_save_at = 0
	_worst_ms = 0.0


func _save() -> void:
	var worst := _worst_ms
	var pending := _recording_path if not _recording_path.is_empty() else _pending_path()
	_owning = false
	_recording_path = ""
	_save_at = 0
	_worst_ms = 0.0
	var stopped: Error = _trace.stop_recording()
	if stopped != OK:
		if stopped == ERR_FILE_CANT_WRITE:
			DirAccess.remove_absolute(ProjectSettings.globalize_path(pending))
		_retry_at = Time.get_ticks_msec() + RETRY_MSEC
		return
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(folder))
	var stamp := Time.get_datetime_string_from_system().replace(":", "-").replace("T", "_")
	var base := "hitch_%s_%dms" % [stamp, int(worst)]
	var path := folder.path_join(base + ".perfetto-trace")
	# Hitches less than a second apart can share a name; renaming over the first
	# would lose it (and fails outright on Windows). `_2` sorts after it.
	var taken := 1
	while FileAccess.file_exists(path):
		taken += 1
		path = folder.path_join("%s_%d.perfetto-trace" % [base, taken])
	if (
		DirAccess.rename_absolute(
			ProjectSettings.globalize_path(pending), ProjectSettings.globalize_path(path)
		)
		!= OK
	):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(pending))
		_retry_at = Time.get_ticks_msec() + RETRY_MSEC
		return
	_prune(path.get_file())
	_start()
	hitch_saved.emit(path, worst)


## Stop without keeping anything.
func _abandon() -> void:
	if not _owning:
		return
	var pending := _recording_path if not _recording_path.is_empty() else _pending_path()
	_owning = false
	_recording_path = ""
	_save_at = 0
	_worst_ms = 0.0
	var stopped: Error = _trace.stop_recording()
	if stopped == OK or stopped == ERR_FILE_CANT_WRITE:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(pending))


## Deletes the oldest traces beyond `keep`, never `newest`, the one just saved.
func _prune(newest: String) -> void:
	var saved: Array[String] = []
	for file in DirAccess.get_files_at(folder):
		if (
			file.begins_with("hitch_")
			and file.ends_with(".perfetto-trace")
			and file != PENDING_NAME
			and file != newest
		):
			saved.append(file)
	# The names begin with the time, so they sort by age, but only to the
	# second: within one they sort by the frame's milliseconds, and a 120 ms
	# hitch saved after a 300 ms one sorted first and was deleted as the
	# oldest. A `keep` below 1 (the project setting is not held to the
	# inspector's range) deleted it too, before hitch_saved named it.
	# Collision suffixes (`_2`, ..., `_10`) are ordered numerically so `_10`
	# is not treated as older than `_2`.
	saved.sort_custom(_older_hitch)
	while saved.size() > maxi(keep, 1) - 1:
		DirAccess.remove_absolute(folder.path_join(saved.pop_front()))


static func _split_hitch_name(file: String) -> Array:
	var stem := file.trim_suffix(".perfetto-trace")
	var sep := stem.rfind("_")
	if sep > 0:
		var tail := stem.substr(sep + 1)
		if tail.is_valid_int():
			var num := tail.to_int()
			if num >= 2 and str(num) == tail:
				return [stem.substr(0, sep), num]
	return [stem, 1]


static func _older_hitch(a: String, b: String) -> bool:
	var a_key := _split_hitch_name(a)
	var b_key := _split_hitch_name(b)
	if a_key[0] != b_key[0]:
		return a_key[0] < b_key[0]
	if a_key[1] != b_key[1]:
		return a_key[1] < b_key[1]
	return a < b
