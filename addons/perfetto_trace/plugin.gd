# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
@tool
extends EditorPlugin

## Enabling the plugin adds the `Trace` autoload (trace.gd); disabling it
## removes it. The PerfettoTrace singleton is there either way.

const AUTOLOAD := "Trace"


func _enable_plugin() -> void:
	add_autoload_singleton(AUTOLOAD, "res://addons/perfetto_trace/trace.gd")


func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD)
