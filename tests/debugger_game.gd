# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## The game in tests/debugger_test.gd: it traces slices every frame until it
## is killed, and never starts a recording itself. The test's stand-in for
## the editor does that over the debugger connection.

## Enough to fill the test's buffer in about two seconds, whatever frame rate
## the machine manages: a ring buffer has to hold more than the second between
## two rewrites of the event names, or nothing in it can be read.
const SLICES_A_SECOND := 16000
const GIVE_UP_AFTER_SECONDS := 120.0

var _emitted := 0


func _initialize() -> void:
	Engine.max_fps = 60


func _process(_delta: float) -> bool:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	var seconds := Time.get_ticks_usec() / 1e6
	var due := int(seconds * SLICES_A_SECOND)
	while _emitted < due:
		trace.begin("debugger_frame", {"index": _emitted})
		trace.end()
		_emitted += 1
	# A recording the debugger started is not the game's to stop.
	var stopped: Error = trace.stop_recording()
	if stopped != ERR_DOES_NOT_EXIST and stopped != ERR_ALREADY_IN_USE:
		push_error("the game stopped the debugger's recording: %s" % error_string(stopped))
	return seconds > GIVE_UP_AFTER_SECONDS
