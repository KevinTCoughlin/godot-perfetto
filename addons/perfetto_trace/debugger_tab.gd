# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
@tool
extends EditorDebuggerPlugin

## A "Perfetto" tab in the editor's Debugger panel: record the running game's
## events, on this machine or on a device with remote debug, without a line of
## code in the game. The library in the game answers; see
## PerfettoTrace._debugger_capture.

const Tab := preload("res://addons/perfetto_trace/debugger_tab_ui.gd")

var _tabs: Dictionary = {}


func _has_capture(capture: String) -> bool:
	return capture == "perfetto"


func _setup_session(session_id: int) -> void:
	var session := get_session(session_id)
	var tab := Tab.new()
	tab.name = "Perfetto"
	tab.send = func(message: String, data: Array) -> void: session.send_message(message, data)
	session.started.connect(tab.game_started)
	session.stopped.connect(tab.game_stopped)
	session.add_session_tab(tab)
	_tabs[session_id] = tab


func _capture(message: String, data: Array, session_id: int) -> bool:
	var tab: Tab = _tabs.get(session_id)
	return tab != null and tab.received(message, data)
