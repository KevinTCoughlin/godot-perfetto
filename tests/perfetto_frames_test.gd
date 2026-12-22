# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Verifies that PerfettoFrames disconnects its SceneTree and RenderingServer
## signals on _exit_tree(), stops emitting events while detached, and resumes
## cleanly if re-added to the tree.

const PerfettoFramesScript := preload("res://addons/perfetto_trace/perfetto_frames.gd")

var _failures: PackedStringArray = []


class FakeCategory:
	extends RefCounted

	var enabled := true
	var events: Array[Array] = []

	func is_enabled() -> bool:
		return enabled

	func begin_on(track: String, slice_name: String, _args: Dictionary = {}, _id: int = 0) -> void:
		events.append(["begin", track, slice_name])

	func end_on(track: String, _id: int = 0, _args: Dictionary = {}) -> void:
		events.append(["end", track])

	func instant_on(
		track: String, instant_name: String, _args: Dictionary = {}, _id: int = 0
	) -> void:
		events.append(["instant", track, instant_name])


func _initialize() -> void:
	await _run()
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("perfetto frames test: ok")
	quit(0 if _failures.is_empty() else 1)


func _run() -> void:
	var fake := FakeCategory.new()
	var frames: Node = PerfettoFramesScript.new()
	frames._category = fake
	root.add_child(frames)

	await process_frame
	await physics_frame
	await process_frame
	_check(not fake.events.is_empty(), "records frame events while in the tree")

	# Removing the node must close open slices and disconnect every signal.
	root.remove_child(frames)
	_check(
		not process_frame.is_connected(frames._on_process_frame),
		"process_frame disconnected on _exit_tree"
	)
	_check(
		not physics_frame.is_connected(frames._on_physics_frame),
		"physics_frame disconnected on _exit_tree"
	)
	_check(
		not RenderingServer.frame_pre_draw.is_connected(frames._on_pre_draw),
		"frame_pre_draw disconnected on _exit_tree"
	)
	_check(
		not RenderingServer.frame_post_draw.is_connected(frames._on_post_draw),
		"frame_post_draw disconnected on _exit_tree"
	)

	var after_exit := fake.events.size()
	await process_frame
	await physics_frame
	await process_frame
	_check(
		fake.events.size() == after_exit,
		"detached PerfettoFrames emitted %d stray events" % (fake.events.size() - after_exit)
	)
	_check(not frames._frame_open, "detached PerfettoFrames must not leave a frame slice open")
	_check(not frames._draw_open, "detached PerfettoFrames must not leave a draw slice open")

	# Re-adding the node reconnects its signals and resumes recording.
	root.add_child(frames)
	await process_frame
	await process_frame
	_check(fake.events.size() > after_exit, "re-added PerfettoFrames resumes recording events")
	root.remove_child(frames)
	frames.free()


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("perfetto frames test: %s" % what)
