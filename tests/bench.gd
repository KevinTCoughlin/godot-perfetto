# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## What one traced event costs from GDScript. Run with:
## godot --headless --path . --script res://tests/bench.gd

const Bench := preload("res://demo/bench.gd")
const N := 500_000


func _initialize() -> void:
	for line in Bench.run(Engine.get_singleton("PerfettoTrace"), N):
		print("bench: %s" % line)
	quit(0)
