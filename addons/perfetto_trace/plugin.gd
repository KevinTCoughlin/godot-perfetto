# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
@tool
extends EditorPlugin

## Enabling the plugin adds the `Trace` autoload (trace.gd); disabling it
## removes it. The PerfettoTrace singleton is there either way. While the
## plugin is on, the Debugger panel has a Perfetto tab (debugger_tab.gd).

const AUTOLOAD := "Trace"
const DebuggerTab := preload("res://addons/perfetto_trace/debugger_tab.gd")

var _debugger_tab: EditorDebuggerPlugin


func _enter_tree() -> void:
	# Shown under Project Settings, Perfetto Trace; trace.gd acts on them.
	var settings: Dictionary = preload("res://addons/perfetto_trace/trace.gd").SETTINGS
	for path: String in settings:
		if not ProjectSettings.has_setting(path):
			ProjectSettings.set_setting(path, settings[path])
		ProjectSettings.set_initial_value(path, settings[path])
		ProjectSettings.set_as_basic(path, true)
	_debugger_tab = DebuggerTab.new()
	add_debugger_plugin(_debugger_tab)


func _exit_tree() -> void:
	remove_debugger_plugin(_debugger_tab)
	_debugger_tab = null


func _enable_plugin() -> void:
	add_autoload_singleton(AUTOLOAD, "res://addons/perfetto_trace/trace.gd")


func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD)
