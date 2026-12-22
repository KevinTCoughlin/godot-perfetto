# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Runs tests/trace_server_fuzz.gd standalone without the native extension.

const TraceServerFuzz := preload("res://tests/trace_server_fuzz.gd")


func _initialize() -> void:
	var failures: PackedStringArray = TraceServerFuzz.new().run()
	for failure in failures:
		push_error(failure)
	if failures.is_empty():
		print("trace server test: ok")
	quit(0 if failures.is_empty() else 1)
