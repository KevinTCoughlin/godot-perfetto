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

## Also sample the monitors the game added with
## [method Performance.add_custom_monitor], as `custom.<their name>`.
@export var custom_monitors := true

## Also sample how long the main viewport took to render, on the CPU and on
## the GPU, and the CPU time spent preparing the frame, in milliseconds. This
## turns on the viewport's render-time measurement, which has a small cost.
@export var render_times := false:
	set(value):
		render_times = value
		if is_inside_tree():
			_measure_render_times()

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

## Unit of the counter track for each [enum Performance.Monitor] in
## [member monitors], for a trace viewer to label its values with (see
## [method PerfettoTrace.counter]). A monitor not in here has none.
var units: Dictionary = {
	Performance.TIME_FPS: "fps",
	Performance.TIME_PROCESS: "s",
	Performance.TIME_PHYSICS_PROCESS: "s",
	Performance.MEMORY_STATIC: "bytes",
	Performance.RENDER_VIDEO_MEM_USED: "bytes",
}

var _trace: Object = null
var _frame := 0
## Whether this Godot says what each custom monitor measures.
var _custom_types := Performance.has_method(&"get_custom_monitor_types")


func _init() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")
	# After the game's own nodes, so a frame's sample follows its work.
	process_priority = 1000
	process_mode = Node.PROCESS_MODE_ALWAYS


func _ready() -> void:
	# Nothing to do each frame on a platform with no library.
	set_process(_trace != null)
	_measure_render_times()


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
		_trace.counter(monitors[monitor], Performance.get_monitor(monitor), units.get(monitor, ""))
	if custom_monitors:
		var names := Performance.get_custom_monitor_names()
		# Godot's own Performance.MonitorType, from the version that has it:
		# memory (1) is in bytes and time (2) in seconds. Quantities and
		# percentages (a fraction of one) have no unit.
		var types := PackedInt32Array()
		if _custom_types:
			types = Performance.call(&"get_custom_monitor_types")
		for index in names.size():
			var value: Variant = Performance.get_custom_monitor(names[index])
			if typeof(value) == TYPE_INT or typeof(value) == TYPE_FLOAT:
				var type := types[index] if index < types.size() else 0
				var unit := "bytes" if type == 1 else "s" if type == 2 else ""
				_trace.counter("custom.%s" % names[index], value, unit)
	if render_times and is_inside_tree():
		var viewport := get_tree().root.get_viewport_rid()
		_trace.counter(
			"godot.render_cpu_ms",
			RenderingServer.viewport_get_measured_render_time_cpu(viewport),
			"ms"
		)
		_trace.counter(
			"godot.render_gpu_ms",
			RenderingServer.viewport_get_measured_render_time_gpu(viewport),
			"ms"
		)
		_trace.counter("godot.frame_setup_cpu_ms", RenderingServer.get_frame_setup_time_cpu(), "ms")


func _measure_render_times() -> void:
	if _trace != null and render_times:
		RenderingServer.viewport_set_measure_render_time(get_tree().root.get_viewport_rid(), true)
