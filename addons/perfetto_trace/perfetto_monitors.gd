# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
class_name PerfettoMonitors
extends Node

## Writes Godot's performance monitors into the trace as counter tracks, so
## the engine's own numbers (frame rate, draw calls, node count, memory) sit
## under the game's slices.
##
## Add one to the scene, or as an autoload. It costs nothing while no session
## is recording, and does nothing on a platform with no PerfettoTrace library.

## Sample every this many frames. 1 is every frame.
@export_range(1, 600) var every_frames := 1

## Counter track name for each [enum Performance.Monitor] sampled. Replace or
## extend it at any time.
var monitors: Dictionary = {
	Performance.TIME_FPS: "godot.fps",
	Performance.TIME_PROCESS: "godot.process_s",
	Performance.TIME_PHYSICS_PROCESS: "godot.physics_process_s",
	Performance.MEMORY_STATIC: "godot.memory_static_bytes",
	Performance.OBJECT_NODE_COUNT: "godot.nodes",
	Performance.OBJECT_ORPHAN_NODE_COUNT: "godot.orphan_nodes",
	Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME: "godot.draw_calls",
	Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME: "godot.primitives",
	Performance.RENDER_VIDEO_MEM_USED: "godot.video_memory_bytes",
}

var _trace: Object = null
var _frame := 0


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")
	# After the game's own nodes, so a frame's sample follows its work.
	process_priority = 1000
	process_mode = Node.PROCESS_MODE_ALWAYS


func _ready() -> void:
	# Nothing to do each frame on a platform with no library.
	set_process(_trace != null)


func _process(_delta: float) -> void:
	if _trace == null:
		return
	_frame += 1
	if _frame < every_frames:
		return
	_frame = 0
	if _trace.is_enabled():
		sample()


## Write one sample of every monitor now, in the tree or not.
func sample() -> void:
	if _trace == null:
		return
	for monitor: int in monitors:
		_trace.counter(monitors[monitor], Performance.get_monitor(monitor))
