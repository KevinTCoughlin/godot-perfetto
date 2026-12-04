# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## The game in tests/debugger_test.gd: it traces slices every frame until it
## is killed, and never starts a recording itself. The test's stand-in for
## the editor does that over the debugger connection.

## At 60 frames a second, enough to fill the test's buffer in about a second
## on any machine: a ring buffer has to hold more than the second between two
## rewrites of the event names, or nothing in it can be read.
const SLICES_A_FRAME := 200
const GIVE_UP_AFTER_FRAMES := 60 * 60

var _frames := 0


func _initialize() -> void:
	Engine.max_fps = 60


func _process(_delta: float) -> bool:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	for index in SLICES_A_FRAME:
		trace.begin("debugger_frame", {"index": index})
		trace.end()
	# A recording the debugger started is not the game's to stop.
	var stopped: Error = trace.stop_recording()
	if stopped != ERR_DOES_NOT_EXIST and stopped != ERR_ALREADY_IN_USE:
		push_error("the game stopped the debugger's recording: %s" % error_string(stopped))
	_frames += 1
	return _frames > GIVE_UP_AFTER_FRAMES
