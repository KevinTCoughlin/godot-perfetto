# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends RefCounted

## What one traced event costs from GDScript on this machine, with no session
## and while recording. Used by tests/bench.gd and the demo's BENCH button.


## One line per measurement, in nanoseconds per event, over `n` events each.
## It records into a buffer of its own, so nothing else may be recording.
static func run(trace: Object, n: int) -> PackedStringArray:
	if trace.is_enabled():
		return PackedStringArray(["A session is recording: stop it to measure."])
	var ai: Object = trace.category("ai")
	var pair := func() -> void:
		trace.begin("slice")
		trace.end()
	var pair_args := func() -> void:
		trace.begin("slice", {"index": 1, "scale": 1.5})
		trace.end()
	var pair_end_args := func() -> void:
		trace.begin("slice")
		trace.end({"index": 1, "scale": 1.5})
	var scope := func() -> void: var _scope: Object = trace.scope("slice")
	var on_track := func() -> void:
		trace.begin_on("track", "slice")
		trace.end_on("track")
	var in_category := func() -> void:
		ai.begin("slice")
		ai.end()

	var empty := _time(func() -> void: pass, n)
	var off := _time(pair, n) - empty
	var off_end_args := _time(pair_end_args, n) - empty
	var off_scope := _time(scope, n) - empty
	trace.start_recording("user://bench.perfetto-trace", 65536)
	var on := _time(pair, n) - empty
	var on_args := _time(pair_args, n) - empty
	var on_end_args := _time(pair_end_args, n) - empty
	var on_scope := _time(scope, n) - empty
	var on_on_track := _time(on_track, n) - empty
	var on_category := _time(in_category, n) - empty
	trace.stop_recording()
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://bench.perfetto-trace"))
	return PackedStringArray(
		[
			"begin+end, no session: %.0f ns" % off,
			"begin+end with two arguments at the end, no session: %.0f ns" % off_end_args,
			"scope, no session: %.0f ns" % off_scope,
			"begin+end, recording: %.0f ns" % on,
			"begin+end with two arguments, recording: %.0f ns" % on_args,
			"begin+end with two arguments at the end, recording: %.0f ns" % on_end_args,
			"scope, recording: %.0f ns" % on_scope,
			"begin_on+end_on, recording: %.0f ns" % on_on_track,
			"named category begin+end, recording: %.0f ns" % on_category,
		]
	)


## Nanoseconds per call of `body`, over `n` calls.
static func _time(body: Callable, n: int) -> float:
	var start := Time.get_ticks_usec()
	for i in n:
		body.call()
	return float(Time.get_ticks_usec() - start) * 1000.0 / n
