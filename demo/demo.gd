# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends Node2D

## A few hundred bouncing squares, traced: a slice for each part of the frame,
## a counter for how many are on screen, an instant for every wave added, a
## track of its own showing which wave is the newest, and Godot's monitors.
##
## Tap or click to add a wave. BENCH measures what an event costs on this
## device. RECORD keeps the next seconds in a file under user://; a system
## trace (scripts/record_android.sh) needs no button at all.

const Bench := preload("res://demo/bench.gd")
const WAVE := 150
const BENCH_EVENTS := 100_000
const RECORD_SECONDS := 5.0
const TRACE_PATH := "user://demo.perfetto-trace"

var _bodies: Array[Dictionary] = []
var _label: Label
var _button: Button
var _bench_button: Button
var _bench_label: Label
var _recording_left := 0.0
var _waves := 0
## Absent when the library did not load (an unsupported platform): the demo
## still runs, untraced.
var _trace: Object = null


func _ready() -> void:
	if Engine.has_singleton("PerfettoTrace"):
		_trace = Engine.get_singleton("PerfettoTrace")
	var layer := CanvasLayer.new()
	add_child(layer)
	var column := VBoxContainer.new()
	column.position = Vector2(16, 48)
	layer.add_child(column)
	_label = Label.new()
	column.add_child(_label)
	_button = Button.new()
	_button.text = "RECORD %d S" % int(RECORD_SECONDS)
	_button.custom_minimum_size = Vector2(220, 72)
	_button.disabled = _trace == null
	_button.pressed.connect(_on_record_pressed)
	column.add_child(_button)
	_bench_button = Button.new()
	_bench_button.text = "BENCH"
	_bench_button.custom_minimum_size = Vector2(220, 72)
	_bench_button.disabled = _trace == null
	_bench_button.pressed.connect(_on_bench_pressed)
	column.add_child(_bench_button)
	# Below the buttons, so its lines do not move them.
	_bench_label = Label.new()
	column.add_child(_bench_label)
	add_child(PerfettoMonitors.new())
	_add_wave()


func _unhandled_input(event: InputEvent) -> void:
	var touched: bool = event is InputEventScreenTouch and event.pressed
	# A touch also arrives as an emulated click: count it once.
	var clicked: bool = (
		event is InputEventMouseButton
		and event.pressed
		and event.device != InputEvent.DEVICE_ID_EMULATION
	)
	if touched or clicked:
		_add_wave()


func _add_wave() -> void:
	var size := get_viewport_rect().size
	for i in WAVE:
		(
			_bodies
			. append(
				{
					"at": Vector2(randf() * size.x, randf() * size.y),
					"v": Vector2(randf_range(-240.0, 240.0), randf_range(-240.0, 240.0)),
					"hue": randf(),
				}
			)
		)
	_waves += 1
	if _trace:
		_trace.instant("wave_added", {"bodies": _bodies.size()})
		# Not a thread's work: one slice per wave, from its tap to the next.
		_trace.end_on("waves")
		_trace.begin_on("waves", "wave %d" % _waves, {"bodies": _bodies.size()})


func _process(delta: float) -> void:
	if _trace:
		_trace.begin("demo_frame", {"bodies": _bodies.size()})
		_trace.begin("move")
	var size := get_viewport_rect().size
	for body in _bodies:
		var at: Vector2 = body.at + body.v * delta
		if at.x < 0.0 or at.x > size.x:
			body.v.x = -body.v.x
		if at.y < 0.0 or at.y > size.y:
			body.v.y = -body.v.y
		body.at = at.clamp(Vector2.ZERO, size)
	if _trace:
		_trace.end()
		_trace.begin("sort")
	_bodies.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.at.y < b.at.y)
	if _trace:
		_trace.end()
		_trace.counter("bodies", _bodies.size())
	queue_redraw()
	_update_recording(delta)
	_label.text = _status()
	if _trace:
		_trace.end()


func _draw() -> void:
	# Ends when this function returns. Null while nothing is recording.
	var _scope: Object = _trace.scope("draw") if _trace else null
	for body in _bodies:
		draw_rect(
			Rect2(body.at - Vector2(6, 6), Vector2(12, 12)), Color.from_hsv(body.hue, 0.7, 1.0)
		)


func _on_record_pressed() -> void:
	if _trace.start_recording(TRACE_PATH) == OK:
		_recording_left = RECORD_SECONDS
		_button.disabled = true


## Freezes the game for a second or so while it measures.
func _on_bench_pressed() -> void:
	var lines := Bench.run(_trace, BENCH_EVENTS)
	for line in lines:
		print("bench: %s" % line)
	_bench_label.text = "\n".join(lines)


func _update_recording(delta: float) -> void:
	if _recording_left <= 0.0:
		return
	_recording_left -= delta
	if _recording_left <= 0.0:
		var error: Error = _trace.stop_recording()
		_button.disabled = false
		print("demo: %s -> %s" % [error_string(error), ProjectSettings.globalize_path(TRACE_PATH)])


func _status() -> String:
	if _trace == null:
		return "PerfettoTrace is not available on this platform."
	var lines := PackedStringArray(
		[
			"Perfetto SDK %s" % _trace.get_sdk_version(),
			"%d bodies, %d fps" % [_bodies.size(), int(Engine.get_frames_per_second())],
			"A session is recording" if _trace.is_enabled() else "No session: events are dropped",
		]
	)
	if _recording_left > 0.0:
		lines.append("Recording to file: %.1f s left" % _recording_left)
	return "\n".join(lines)
