# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## What one traced slice costs from GDScript, with no session and while
## recording. Run with: godot --headless --path . --script res://tests/bench.gd

const N := 500_000


func _initialize() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	var empty := _time(func() -> void: pass)
	var off := _time(
		func() -> void:
			trace.begin("slice")
			trace.end()
	)
	trace.start_recording("user://bench.perfetto-trace", 65536)
	var on := _time(
		func() -> void:
			trace.begin("slice")
			trace.end()
	)
	var on_args := _time(
		func() -> void:
			trace.begin("slice", {"index": 1, "scale": 1.5})
			trace.end()
	)
	var on_scope := _time(func() -> void: var _scope: Object = trace.scope("slice"))
	var on_track := _time(
		func() -> void:
			trace.begin_on("track", "slice")
			trace.end_on("track")
	)
	var ai: Object = trace.category("ai")
	var on_category := _time(
		func() -> void:
			ai.begin("slice")
			ai.end()
	)
	trace.stop_recording()
	var off_category := _time(
		func() -> void:
			ai.begin("slice")
			ai.end()
	)
	var off_scope := _time(func() -> void: var _scope: Object = trace.scope("slice"))
	print("bench: empty call %.0f ns" % empty)
	print("bench: begin+end, no session %.0f ns" % (off - empty))
	print("bench: begin+end, recording %.0f ns" % (on - empty))
	print("bench: begin+end with two arguments, recording %.0f ns" % (on_args - empty))
	print("bench: scope, no session %.0f ns" % (off_scope - empty))
	print("bench: scope, recording %.0f ns" % (on_scope - empty))
	print("bench: begin_on+end_on, recording %.0f ns" % (on_track - empty))
	print("bench: named category begin+end, no session %.0f ns" % (off_category - empty))
	print("bench: named category begin+end, recording %.0f ns" % (on_category - empty))
	quit(0)


## Nanoseconds per call of `body`, over N calls.
func _time(body: Callable) -> float:
	var start := Time.get_ticks_usec()
	for i in N:
		body.call()
	return float(Time.get_ticks_usec() - start) * 1000.0 / N
