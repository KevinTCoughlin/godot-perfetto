# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name PerfettoFrames
extends Node

## Marks every frame in the trace without a line in the game: a `frame` slice
## from one process frame to the next on a "Frames" track, a `draw` slice
## while the rendering server draws on a "Render" track, and an instant for
## each physics tick. They are in a category of their own, `frames`.
##
## The `Trace` autoload adds one when the project setting
## `perfetto_trace/automatic/frame_slices` is on (it is by default). It costs
## a few native calls a frame while nothing records.

const CATEGORY := "frames"
const FRAMES_TRACK := "Frames"
const RENDER_TRACK := "Render"
const PHYSICS_TRACK := "Physics ticks"

var _category: Object = null
var _frame_open := false
var _draw_open := false


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_category = Engine.get_singleton("PerfettoTrace").category(CATEGORY)
	process_mode = Node.PROCESS_MODE_ALWAYS


func _enter_tree() -> void:
	if _category == null:
		return
	var tree := get_tree()
	if tree != null:
		if not tree.process_frame.is_connected(_on_process_frame):
			tree.process_frame.connect(_on_process_frame)
		if not tree.physics_frame.is_connected(_on_physics_frame):
			tree.physics_frame.connect(_on_physics_frame)
	if not RenderingServer.frame_pre_draw.is_connected(_on_pre_draw):
		RenderingServer.frame_pre_draw.connect(_on_pre_draw)
	if not RenderingServer.frame_post_draw.is_connected(_on_post_draw):
		RenderingServer.frame_post_draw.connect(_on_post_draw)


func _exit_tree() -> void:
	if _category == null:
		return
	var tree := get_tree()
	if tree != null:
		if tree.process_frame.is_connected(_on_process_frame):
			tree.process_frame.disconnect(_on_process_frame)
		if tree.physics_frame.is_connected(_on_physics_frame):
			tree.physics_frame.disconnect(_on_physics_frame)
	if RenderingServer.frame_pre_draw.is_connected(_on_pre_draw):
		RenderingServer.frame_pre_draw.disconnect(_on_pre_draw)
	if RenderingServer.frame_post_draw.is_connected(_on_post_draw):
		RenderingServer.frame_post_draw.disconnect(_on_post_draw)
	if _frame_open:
		_category.end_on(FRAMES_TRACK)
	if _draw_open:
		_category.end_on(RENDER_TRACK)
	_frame_open = false
	_draw_open = false


func _on_process_frame() -> void:
	# The slice a recording did not see begin is still closed: an end with
	# nothing open is ignored by the viewer, an open slice with no end is not.
	if _frame_open:
		_category.end_on(FRAMES_TRACK)
	_frame_open = _category.is_enabled()
	if _frame_open:
		_category.begin_on(FRAMES_TRACK, "frame", {"index": Engine.get_process_frames()})


func _on_physics_frame() -> void:
	if _category.is_enabled():
		_category.instant_on(PHYSICS_TRACK, "physics_tick")


func _on_pre_draw() -> void:
	_draw_open = _category.is_enabled()
	if _draw_open:
		_category.begin_on(RENDER_TRACK, "draw")


func _on_post_draw() -> void:
	if _draw_open:
		_category.end_on(RENDER_TRACK)
	_draw_open = false
