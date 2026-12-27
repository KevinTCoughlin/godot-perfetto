# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Verifies that PerfettoHitches removes truncated pending trace files and
## backs off retries when stop_recording() fails on a full disk, and cleans up
## partial files on _abandon().

const PerfettoHitchesScript := preload("res://addons/perfetto_trace/perfetto_hitches.gd")

var _failures: PackedStringArray = []


class FakeCategory:
	extends RefCounted

	func instant(_name: String, _args: Dictionary = {}) -> void:
		pass


class FakeTrace:
	extends RefCounted

	var start_calls := 0
	var stop_error: Error = OK
	var write_partial_on_stop := false
	var last_path := ""

	func start_recording(path: String, _buffer_kb: int = 16384) -> Error:
		start_calls += 1
		last_path = path
		return OK

	func stop_recording() -> Error:
		if write_partial_on_stop and not last_path.is_empty():
			var file := FileAccess.open(last_path, FileAccess.WRITE)
			if file != null:
				file.store_buffer(PackedByteArray([1, 2, 3, 4]))
				file.close()
		return stop_error


func _initialize() -> void:
	_run()
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("perfetto hitches test: ok")
	quit(0 if _failures.is_empty() else 1)


func _run() -> void:
	var folder := "user://hitches_cleanup_test_%d" % OS.get_process_id()
	var global_folder := ProjectSettings.globalize_path(folder)
	DirAccess.make_dir_recursive_absolute(global_folder)

	# 1. Failed _save() on ERR_FILE_CANT_WRITE removes truncated pending trace
	# and applies RETRY_MSEC backoff instead of tight-looping on the next frame.
	var fake := FakeTrace.new()
	var hitches: Node = PerfettoHitchesScript.new()
	hitches._trace = fake
	hitches._category = FakeCategory.new()
	hitches.folder = folder
	hitches._start()
	_check(hitches.is_recording(), "starts owning the recording")

	# Pretend the recording started well in the past so the old _retry_at is stale.
	hitches._retry_at = 0
	hitches._save_at = Time.get_ticks_usec()
	hitches._worst_ms = 123.0
	fake.stop_error = ERR_FILE_CANT_WRITE
	fake.write_partial_on_stop = true
	var saved: Array[String] = []
	hitches.hitch_saved.connect(func(path: String, _ms: float) -> void: saved.append(path))

	hitches._save()
	var pending: String = hitches._pending_path()
	_check(saved.is_empty(), "failed save must not emit hitch_saved")
	_check(
		not FileAccess.file_exists(pending),
		"failed _save() must remove truncated pending trace file"
	)
	_check(hitches._save_at == 0, "failed _save() must clear _save_at")
	_check(hitches._worst_ms == 0.0, "failed _save() must clear _worst_ms")

	var starts_before := fake.start_calls
	hitches._process(0.016)
	_check(
		fake.start_calls == starts_before,
		"failed _save() must wait RETRY_MSEC before retrying _start()"
	)

	# 2. _abandon() on ERR_FILE_CANT_WRITE must also remove the partial pending file.
	hitches._start()
	hitches._save_at = Time.get_ticks_usec() + 500_000
	hitches._worst_ms = 88.0
	fake.stop_error = ERR_FILE_CANT_WRITE
	fake.write_partial_on_stop = true
	hitches.paused = true
	_check(
		not FileAccess.file_exists(pending),
		"_abandon() must remove truncated pending file after ERR_FILE_CANT_WRITE"
	)
	_check(hitches._save_at == 0, "_abandon() must clear _save_at")
	_check(hitches._worst_ms == 0.0, "_abandon() must clear _worst_ms")

	# 3. _abandon() on ERR_ALREADY_IN_USE must not delete an unrelated file.
	hitches.paused = false
	hitches._start()
	var sentinel := FileAccess.open(pending, FileAccess.WRITE)
	if sentinel != null:
		sentinel.store_buffer(PackedByteArray([9]))
		sentinel.close()
	fake.stop_error = ERR_ALREADY_IN_USE
	fake.write_partial_on_stop = false
	hitches.paused = true
	_check(
		FileAccess.file_exists(pending),
		"_abandon() must not delete pending file when stop_recording() returned ERR_ALREADY_IN_USE"
	)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(pending))

	# 4. Normal _save() still succeeds, renames the pending file, and restarts.
	hitches.paused = false
	hitches._start()
	hitches._worst_ms = 75.0
	fake.stop_error = OK
	fake.write_partial_on_stop = true
	hitches._save()
	_check(saved.size() == 1, "successful _save() emits hitch_saved")
	if saved.size() == 1:
		_check(FileAccess.file_exists(saved[0]), "saved hitch file exists")
	_check(hitches.is_recording(), "successful _save() restarts recording")

	# 5. Changing `folder` while recording must still save, clean up, and
	# abandon the pending file in the folder where recording actually started.
	var moved_folder := "user://hitches_moved_test_%d" % OS.get_process_id()
	var moved_global := ProjectSettings.globalize_path(moved_folder)
	var old_pending: String = hitches._pending_path()
	hitches.folder = moved_folder
	hitches._worst_ms = 91.0
	fake.stop_error = OK
	fake.write_partial_on_stop = true
	hitches._save()
	_check(saved.size() == 2, "changing folder mid-recording still saves and emits hitch_saved")
	if saved.size() == 2:
		_check(
			saved[1].begins_with(moved_folder),
			"saved hitch after folder change lands in new folder: %s" % saved[1]
		)
		_check(
			FileAccess.file_exists(saved[1]),
			"saved hitch file exists in new folder after folder change"
		)
	_check(
		not FileAccess.file_exists(old_pending),
		"old folder must not retain orphaned pending trace after folder change"
	)
	_check(
		fake.last_path == moved_folder.path_join(PerfettoHitchesScript.PENDING_NAME),
		"restarted recording targets the new folder: %s" % fake.last_path
	)

	# 6. Changing `folder` before a failed _save() or _abandon() must still
	# remove the pending trace from the folder where recording started.
	var third_folder := "user://hitches_third_test_%d" % OS.get_process_id()
	var third_global := ProjectSettings.globalize_path(third_folder)
	if not hitches.is_recording():
		hitches._start()
	var moved_pending := fake.last_path
	hitches.folder = third_folder
	hitches._worst_ms = 64.0
	fake.stop_error = ERR_FILE_CANT_WRITE
	fake.write_partial_on_stop = true
	hitches._save()
	_check(
		not FileAccess.file_exists(moved_pending),
		"failed _save() after folder change must remove truncated pending file in old folder"
	)

	hitches._start()
	var third_pending := third_folder.path_join(PerfettoHitchesScript.PENDING_NAME)
	hitches.folder = folder
	fake.stop_error = OK
	fake.write_partial_on_stop = true
	hitches.paused = true
	_check(
		not FileAccess.file_exists(third_pending),
		"_abandon() after folder change must remove pending file in old folder"
	)

	# 7. _prune() ignores unrelated hitch_* files and orders collision
	# suffixes (_2, ..., _10) numerically rather than lexicographically.
	var prune_folder := "user://hitches_prune_test_%d" % OS.get_process_id()
	var prune_global := ProjectSettings.globalize_path(prune_folder)
	DirAccess.make_dir_recursive_absolute(prune_global)
	var unrelated := prune_folder.path_join("hitch_0_notes.txt")
	var base_name := "hitch_2026-12-27_05-00-00_50ms"
	var oldest := prune_folder.path_join(base_name + ".perfetto-trace")
	var second := prune_folder.path_join(base_name + "_2.perfetto-trace")
	var tenth := prune_folder.path_join(base_name + "_10.perfetto-trace")
	var eleventh := prune_folder.path_join(base_name + "_11.perfetto-trace")
	for file_path: String in [unrelated, oldest, second, tenth, eleventh]:
		var f := FileAccess.open(file_path, FileAccess.WRITE)
		if f != null:
			f.store_buffer(PackedByteArray([1]))
			f.close()
	hitches.folder = prune_folder
	hitches.keep = 2
	hitches._prune(eleventh.get_file())
	_check(FileAccess.file_exists(unrelated), "_prune() must keep unrelated hitch_* files")
	_check(not FileAccess.file_exists(oldest), "_prune() deletes oldest collision trace")
	_check(not FileAccess.file_exists(second), "_prune() deletes _2 before _10")
	_check(FileAccess.file_exists(tenth), "_prune() keeps _10 over _2")
	_check(FileAccess.file_exists(eleventh), "_prune() keeps newest trace")

	hitches.free()
	for dir_path: String in [global_folder, moved_global, third_global, prune_global]:
		if DirAccess.dir_exists_absolute(dir_path):
			for file in DirAccess.get_files_at(dir_path):
				DirAccess.remove_absolute(dir_path.path_join(file))
			DirAccess.remove_absolute(dir_path)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("perfetto hitches test: %s" % what)
