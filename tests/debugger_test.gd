# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Plays the editor's debugger to a real game process: listens where the game
## is told to connect, then starts a recording, stops it, and writes the trace
## the game sends back to user://debugger.perfetto-trace. Then the editor
## tab's own controls (addons/perfetto_trace/debugger_tab_ui.gd) have the same
## conversation, and their trace is copied to user://debugger_tab.perfetto-trace.

const PORT := 6117
const TRACE_PATH := "user://debugger.perfetto-trace"
const TAB_TRACE_PATH := "user://debugger_tab.perfetto-trace"
const TabUi := preload("res://addons/perfetto_trace/debugger_tab_ui.gd")
const TIMEOUT_MSEC := 30_000
## Long enough for the game to fill the buffer more than once.
const RECORD_SECONDS := 4.0
const BUFFER_KB := 2048
## Set PERFETTO_TEST_ATTACH=1 to wait for a game started elsewhere, such as on
## a phone, instead of starting one: see "Testing" in the README.
var _attach := OS.get_environment("PERFETTO_TEST_ATTACH") == "1"

var _failures: PackedStringArray = []
var _server := TCPServer.new()
var _peer := PacketPeerStream.new()
var _thread_id := 0
var _game_pid := -1


func _initialize() -> void:
	await _run()
	if _game_pid > 0:
		OS.kill(_game_pid)
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("debugger test: recorded %s" % ProjectSettings.globalize_path(TRACE_PATH))
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> bool:
	if not ok:
		_failures.append(what)
	return ok


func _run() -> void:
	if not _check(_server.listen(PORT, "127.0.0.1") == OK, "listen on %d" % PORT):
		return
	if _attach:
		print("debugger test: waiting for a game on tcp://127.0.0.1:%d" % PORT)
	else:
		_game_pid = (
			OS
			. create_process(
				OS.get_executable_path(),
				[
					"--headless",
					"--path",
					ProjectSettings.globalize_path("res://"),
					"--remote-debug",
					"tcp://127.0.0.1:%d" % PORT,
					"--script",
					"res://tests/debugger_game.gd",
				]
			)
		)
	var deadline := Time.get_ticks_msec() + TIMEOUT_MSEC
	while not _server.is_connection_available() and Time.get_ticks_msec() < deadline:
		await process_frame
	if not _check(_server.is_connection_available(), "the game connected"):
		return
	var stream := _server.take_connection()
	_peer.stream_peer = stream
	_peer.input_buffer_max_size = 8 * 1024 * 1024

	# The game drops a message that does not name its main thread, which its
	# own first message tells us.
	var deadline_for_hello := Time.get_ticks_msec() + TIMEOUT_MSEC
	while _thread_id == 0 and Time.get_ticks_msec() < deadline_for_hello:
		await _receive([], 100)
	if not _check(_thread_id != 0, "the game said which thread is its main one"):
		return

	var state: Array = await _ask("status")
	if not _check(state.size() == 4, "a state answer: %s" % [state]):
		return
	_check(state[0] == false and state[1] == false, "nothing recording at first")
	_check(str(state[2]).begins_with("v"), "the sdk version in the state")

	state = await _ask("start", [1, PackedStringArray()])
	_check(state[3] == ERR_INVALID_PARAMETER, "a 1 KiB buffer is refused: %s" % [state])
	state = await _ask("start", [BUFFER_KB, PackedStringArray(["game"])])
	_check(state[0] == true and state[1] == true and state[3] == OK, "started: %s" % [state])
	state = await _ask("start", [BUFFER_KB, PackedStringArray()])
	_check(state[3] == ERR_ALREADY_IN_USE, "a second start is refused: %s" % [state])

	await create_timer(RECORD_SECONDS).timeout
	_send("stop")
	var trace := PackedByteArray()
	var expected := -1
	var chunks := 0
	while true:
		var message: Array = await _receive(["trace_begin", "trace_chunk", "trace_end", "state"])
		if message.is_empty():
			_check(false, "the trace arrived")
			return
		match message[0]:
			"perfetto:trace_begin":
				expected = message[1][0]
			"perfetto:trace_chunk":
				trace.append_array(message[1][0])
				chunks += 1
			"perfetto:trace_end":
				break
			"perfetto:state":
				_check(false, "a state before the trace: %s" % [message[1]])
				return
	_check(expected == trace.size(), "%d bytes announced, %d received" % [expected, trace.size()])
	_check(_attach or chunks > 1, "the trace came in more than one piece (%d)" % chunks)
	state = (await _receive(["state"]))[1]
	_check(state[0] == false and state[3] == OK, "stopped: %s" % [state])
	state = await _ask("stop")
	_check(state[3] == ERR_DOES_NOT_EXIST, "a second stop has nothing to stop: %s" % [state])

	var file := FileAccess.open(TRACE_PATH, FileAccess.WRITE)
	file.store_buffer(trace)
	file.close()
	await _tab()


## The tab's controls, pressed as a person would press them.
func _tab() -> void:
	var tab := TabUi.new()
	root.add_child(tab)
	var saved: Array[String] = []
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	tab.send = func(message: String, data: Array) -> void:
		_peer.put_var([message, _thread_id, data])
	_check(tab._record.disabled, "no recording without a game")

	tab.game_started()
	await _pump(tab, func() -> bool: return tab._status.text.begins_with("Ready"))
	_check(not tab._record.disabled, "the game answered: %s" % tab._status.text)

	tab._buffer.value = BUFFER_KB / 1024.0
	tab._categories.text = " game , ,ai"
	tab._record.pressed.emit()
	await _pump(tab, func() -> bool: return tab._recording)
	_check(tab._record.text == "Stop", "recording: %s" % tab._status.text)
	_check(not tab._categories.editable, "the settings are fixed while recording")

	await create_timer(RECORD_SECONDS).timeout
	tab._record.pressed.emit()
	await _pump(tab, func() -> bool: return not saved.is_empty())
	if not _check(not saved.is_empty(), "the tab saved a trace: %s" % tab._status.text):
		return
	_check(tab._record.text == "Record" and not tab._open.disabled, "ready for another")
	_check(tab._status.text.begins_with("Saved "), "it says where: %s" % tab._status.text)
	DirAccess.copy_absolute(saved[0], ProjectSettings.globalize_path(TAB_TRACE_PATH))
	DirAccess.remove_absolute(saved[0])

	tab.game_stopped()
	_check(tab._record.disabled and not tab._open.disabled, "the trace outlives the game")
	tab.queue_free()


## Hand the game's perfetto messages to the tab until `done` or the timeout.
func _pump(tab: TabUi, done: Callable) -> void:
	var deadline := Time.get_ticks_msec() + TIMEOUT_MSEC
	while not done.call() and Time.get_ticks_msec() < deadline:
		_peer.stream_peer.poll()
		while _peer.get_available_packet_count() > 0:
			var packet: Variant = _peer.get_var()
			if typeof(packet) == TYPE_ARRAY and packet.size() == 3:
				if str(packet[0]).begins_with("perfetto:"):
					_check(tab.received(packet[0], packet[2]), "the tab knows %s" % packet[0])
		await process_frame


func _send(message: String, data: Array = []) -> void:
	_peer.put_var(["perfetto:%s" % message, _thread_id, data])


## Send, and return the data of the perfetto:state that answers.
func _ask(message: String, data: Array = []) -> Array:
	_send(message, data)
	var answer: Array = await _receive(["state"])
	return answer[1] if answer.size() > 1 else []


## The next message named perfetto:<one of names>, as [name, data]; the
## game's other messages are skipped. Empty after the timeout.
func _receive(names: Array, timeout_msec := TIMEOUT_MSEC) -> Array:
	var deadline := Time.get_ticks_msec() + timeout_msec
	while Time.get_ticks_msec() < deadline:
		_peer.stream_peer.poll()
		while _peer.get_available_packet_count() > 0:
			var packet: Variant = _peer.get_var()
			if typeof(packet) != TYPE_ARRAY or packet.size() != 3:
				continue
			_thread_id = packet[1]
			var name: String = packet[0]
			if name.begins_with("perfetto:") and names.has(name.trim_prefix("perfetto:")):
				return [name, packet[2]]
		await process_frame
	return []
