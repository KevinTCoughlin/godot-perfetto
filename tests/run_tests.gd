# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Records a known set of events into a trace file. scripts/run_tests.sh then
## asks Perfetto's trace processor what the file holds: this script can only
## know that a file was written, not that a trace viewer will read it.
##
## The singleton is looked up by name so this script still parses in a
## project where the library failed to load.

const TRACE_PATH := "user://test.perfetto-trace"

var _failures: PackedStringArray = []
## A script error ends _run() early without failing anything.
var _finished := false


func _initialize() -> void:
	_run()
	_check(_finished, "the test script stopped early: see the script error above")
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("tests: recorded %s" % ProjectSettings.globalize_path(TRACE_PATH))
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)


func _run() -> void:
	if not Engine.has_singleton("PerfettoTrace"):
		_failures.append("the PerfettoTrace singleton is not registered")
		return
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	_check(
		str(trace.get_sdk_version()).begins_with("v"), "sdk version: %s" % trace.get_sdk_version()
	)
	_check(not trace.is_recording(), "recording before start")
	# A system session (scripts/run_tests.sh runs one) enables the category
	# from outside, whatever this process is recording.
	var system_session: bool = trace.is_enabled()
	_check(trace.stop_recording() == ERR_DOES_NOT_EXIST, "stop with nothing running")
	_check(trace.start_recording("") == ERR_INVALID_PARAMETER, "an empty path is refused")
	_check(
		trace.start_recording(TRACE_PATH, 1) == ERR_INVALID_PARAMETER, "a 1 KiB buffer is refused"
	)

	if not system_session:
		# Dropped: nothing is recording yet.
		trace.begin("before_recording")
		trace.end()

	_check(trace.start_recording(TRACE_PATH, 1024) == OK, "start")
	_check(trace.is_recording() and trace.is_enabled(), "recording and enabled after start")
	_check(trace.start_recording(TRACE_PATH) == ERR_ALREADY_IN_USE, "a second start is refused")

	for frame in 3:
		trace.begin("frame", {"index": frame, "label": "tést", "paused": false, "scale": 1.5})
		trace.begin("physics")
		OS.delay_usec(200)
		trace.end()
		trace.counter("enemies", 10 + frame)
		# Known only at the end: added to the slice's own arguments.
		trace.end({"spawned": frame * 2})
	trace.instant("checkpoint", {"gate": 2})
	# Counters with units: Perfetto's three by their own name, others as text.
	trace.counter("wait", 1500, "ns")
	trace.counter("heap", 4096, "bytes")
	trace.counter("spawned", 2, "count")
	trace.counter("frame_time", 16.5, "ms")
	trace.counter("temperature", 41.5, "°C")

	var worker := Thread.new()
	worker.start(
		func() -> void:
			trace.begin("worker_job")
			OS.delay_usec(200)
			trace.end()
	)
	worker.wait_to_finish()

	_scoped(trace, true)
	_scoped(trace, false)
	var closed: Object = trace.scope("closed_early")
	_check(closed != null and closed.is_open(), "a scope is open while recording")
	closed.close({"reason": "done"})
	_check(not closed.is_open(), "a closed scope is not open")
	closed.close({"reason": "twice"})
	closed = null

	# A slice on a track of its own, opened here and closed by a worker.
	trace.begin_on("loading", "level_1", {"chunks": 4})
	trace.instant_on("loading", "chunk_ready", {"index": 0})
	var loader := Thread.new()
	loader.start(func() -> void: trace.end_on("loading", 0, {"bytes": 4096}))
	loader.wait_to_finish()
	# Two that overlap, told apart by id.
	trace.begin_on("download", "a.pck", {}, 1)
	trace.begin_on("download", "b.pck", {}, 2)
	trace.end_on("download", 1)
	trace.end_on("download", 2, {"ok": false})

	# A category of the game's own, with the same events.
	_check(trace.category("") == null, "a category with no name is refused")
	_check(trace.category("a,b") == null, "a category name with a comma is refused")
	var ai: Object = trace.category("ai")
	_check(ai != null and ai.get_name() == "ai", "a named category")
	_check(ai.is_enabled(), "the ai category is recorded")
	ai.begin("plan", {"agents": 3})
	ai.instant("replan")
	ai.end({"steps": 5})
	ai.counter("agents", 3)
	ai.counter("plan_time", 2.5, "ms")
	_scoped(ai, true)
	ai.begin_on("pathfinding", "request")
	ai.end_on("pathfinding", 0, {"found": true})

	# A flow: the slice that queues a job, joined to the one that runs it on
	# another thread.
	trace.flow(7)
	trace.begin("queue_job")
	trace.end()
	var runner := Thread.new()
	runner.start(
		func() -> void:
			trace.flow(7)
			ai.begin("run_job")
			ai.end()
	)
	runner.wait_to_finish()
	_portable(trace)
	_trace_server()
	_failures.append_array(preload("res://tests/trace_server_fuzz.gd").new().run())

	# One sample of each of Godot's monitors, as counters: static memory with
	# its unit, the object count with none.
	var monitors: Node = preload("res://addons/perfetto_trace/perfetto_monitors.gd").new()
	monitors.monitors = {
		Performance.OBJECT_COUNT: "godot.objects",
		Performance.MEMORY_STATIC: "godot.memory_static_bytes",
	}
	root.add_child(monitors)
	monitors.sample()
	# As on a platform with no library: nothing to sample, and no error.
	monitors._trace = null
	monitors._process(0.0)
	monitors.sample()
	monitors.free()

	_check(trace.stop_recording() == OK, "stop")
	_check(not trace.is_recording(), "not recording after stop")
	_check(trace.is_enabled() == system_session, "enabled after stop only by a system session")
	_check(FileAccess.file_exists(TRACE_PATH), "the trace file exists")
	var size := FileAccess.get_file_as_bytes(TRACE_PATH).size()
	_check(size > 100, "the trace file has %d bytes" % size)

	# Dropped again.
	if not system_session:
		trace.instant("after_recording")
		trace.begin_on("loading", "after_recording")
		trace.end_on("loading", 0, {"dropped": true})
		trace.begin("after_recording")
		trace.end({"dropped": true})
		_check(trace.scope("after_recording") == null, "no scope object with nothing recording")
	# A second recording starts clean, and takes only the categories it names.
	_check(
		trace.start_recording("user://second.perfetto-trace", 1024, ["ai"]) == OK,
		"a second recording starts"
	)
	_check(ai.is_enabled(), "ai is recorded by a recording that names it")
	_check(trace.is_enabled() == system_session, "game is not, unless a system session asks")
	# The flow goes with the event that was left out, not on to the next.
	trace.flow(8)
	trace.instant("left_out")
	ai.instant("kept")
	trace.flow(8)
	ai.instant("kept_too")
	_check(trace.stop_recording() == OK, "and stops")

	# A streamed recording is written as it runs: the file is there, and
	# growing, before the stop.
	var streamed := "user://streamed.perfetto-trace"
	_check(trace.start_recording(streamed, 1024, [], true) == OK, "a streamed recording starts")
	trace.instant("streamed")
	OS.delay_msec(1500)
	_check(FileAccess.get_file_as_bytes(streamed).size() > 0, "it is in the file before the stop")
	trace.instant("streamed_late")
	_check(trace.stop_recording() == OK, "and stops")
	_check(
		trace.start_recording("user://no/such/folder/x", 1024, [], true) == ERR_FILE_CANT_WRITE,
		"a streamed recording to nowhere is refused"
	)
	_check(not trace.is_recording(), "and leaves nothing running")
	_check(trace.start_recording("user://no/such/folder/y", 64) == OK, "one kept in memory starts")
	_check(
		trace.stop_recording() == ERR_FILE_NOT_FOUND,
		"and its stop says the folder is not there, as FileAccess would"
	)

	# Left running: quitting writes it.
	_check(trace.start_recording("user://quit.perfetto-trace", 1024) == OK, "a third starts")
	trace.instant("recorded_at_quit")
	_finished = true


## The scope ends when this function returns, by either path.
func _scoped(trace: Object, early: bool) -> void:
	var _scope: Object = trace.scope("scoped", {"early": early})
	if early:
		return
	trace.begin("scoped_inner")
	trace.end()


## addons/perfetto_trace/trace.gd: the same API, with and without the library.
func _portable(trace: Object) -> void:
	var script: GDScript = load("res://addons/perfetto_trace/trace.gd")
	var portable: Node = script.new()
	_check(portable.is_available() and portable.is_enabled(), "the autoload finds the library")
	portable.begin("portable", {"via": "autoload"})
	portable.end({"ended_via": "autoload"})
	_same_methods("PerfettoTrace", portable, "trace.gd")
	_same_methods("PerfettoCategory", script.NoCategory.new("x"), "trace.gd's NoCategory")

	# As on a platform with no library: every call is accepted and does nothing.
	portable._trace = null
	_check(not portable.is_available() and not portable.is_enabled(), "no library: not enabled")
	portable.begin("dropped", {"a": 1})
	portable.end({"a": 2})
	portable.instant("dropped")
	portable.counter("dropped", 1.0)
	portable.counter("dropped", 1.0, "ms")
	portable.begin_on("dropped", "dropped", {}, 1)
	portable.instant_on("dropped", "dropped")
	portable.end_on("dropped", 1, {"a": 2})
	portable.flow(1)
	_check(portable.scope("dropped") == null, "no library: no scope")
	_check(portable.start_recording("user://x") == ERR_UNAVAILABLE, "no library: start")
	_check(portable.stop_recording() == ERR_UNAVAILABLE, "no library: stop")
	_check(not portable.is_recording(), "no library: not recording")
	_check(portable.get_sdk_version() == "", "no library: no version")
	var none: Object = portable.category("ai")
	_check(none.get_name() == "ai" and not none.is_enabled(), "no library: a category that is off")
	none.begin("dropped", {"a": 1})
	none.end({"a": 2})
	none.instant("dropped")
	none.counter("dropped", 1.0)
	none.counter("dropped", 1.0, "ms")
	none.begin_on("dropped", "dropped")
	none.instant_on("dropped", "dropped")
	none.end_on("dropped", 0, {"a": 2})
	_check(none.scope("dropped") == null, "no library: no scope in a category")
	portable.free()
	_check(trace.is_enabled(), "the library itself is untouched")


## Every method the native class binds exists on `stand_in` and takes as many
## arguments, so a script written against one runs against the other.
func _same_methods(native: String, stand_in: Object, what: String) -> void:
	var have := {}
	for method in stand_in.get_method_list():
		have[method.name] = method.args.size()
	for method in ClassDB.class_get_method_list(native, true):
		# Not part of the API a game calls.
		if method.name.begins_with("_"):
			continue
		_check(have.has(method.name), "%s has no %s()" % [what, method.name])
		_check(
			have.get(method.name, -1) == method.args.size(),
			"%s.%s() takes a different number of arguments" % [what, method.name]
		)


## addons/perfetto_trace/trace_server.gd: one file, to the Perfetto UI only.
func _trace_server() -> void:
	var server: RefCounted = load("res://addons/perfetto_trace/trace_server.gd").new()
	var bytes := PackedByteArray()
	bytes.resize(300_000)
	for index in bytes.size():
		bytes[index] = index % 251
	var address: String = server.serve(bytes, "a trace.perfetto-trace")
	if address.is_empty():
		_failures.append("the trace server could not listen on 127.0.0.1:9001")
		return
	_check(
		address == "https://ui.perfetto.dev/#!/?url=http://127.0.0.1:9001/a%20trace.perfetto-trace",
		"the address for the Perfetto UI: %s" % address
	)
	var preflight := _http(server, "OPTIONS /a%20trace.perfetto-trace HTTP/1.1")
	_check(
		preflight.begins_with("HTTP/1.1 204"), "a preflight is answered: %s" % preflight.left(40)
	)
	_check(
		preflight.contains("Access-Control-Allow-Origin: https://ui.perfetto.dev\r\n"),
		"only the Perfetto UI may read it"
	)
	_check(_http(server, "GET /other HTTP/1.1").begins_with("HTTP/1.1 404"), "no other path")
	_check(server.is_serving(), "still serving before the trace is fetched")
	var answer := _http_bytes(server, "GET /a%20trace.perfetto-trace HTTP/1.1")
	var split := answer.get_string_from_ascii().find("\r\n\r\n")
	_check(
		answer.slice(0, split).get_string_from_ascii().contains("Content-Length: 300000"), "length"
	)
	_check(answer.slice(split + 4) == bytes, "the trace arrives whole")
	_check(not server.is_serving(), "it stops once the trace is fetched")


func _http(server: RefCounted, request_line: String) -> String:
	return _http_bytes(server, request_line).get_string_from_ascii()


## One request to the trace server, polled by hand as the editor would.
func _http_bytes(server: RefCounted, request_line: String) -> PackedByteArray:
	var client := StreamPeerTCP.new()
	client.connect_to_host("127.0.0.1", 9001)
	var sent := false
	var answer := PackedByteArray()
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		server.poll()
		client.poll()
		var status := client.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED and not sent:
			client.put_data(("%s\r\nHost: 127.0.0.1:9001\r\n\r\n" % request_line).to_utf8_buffer())
			sent = true
		if status == StreamPeerTCP.STATUS_CONNECTED and client.get_available_bytes() > 0:
			answer.append_array(client.get_data(client.get_available_bytes())[1])
		if sent and status != StreamPeerTCP.STATUS_CONNECTED:
			break
		OS.delay_msec(2)
	return answer
