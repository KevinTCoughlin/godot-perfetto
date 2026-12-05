# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Started by scripts/run_tests.sh with --perfetto-trace= and its companions
## after the `--`: the recording is running before this script is, in the
## categories asked for, and quitting ends it.


func _initialize() -> void:
	var trace: Object = Engine.get_singleton("PerfettoTrace")
	var ok: bool = trace.is_recording() and not trace.is_enabled()
	trace.instant("not_in_the_categories")
	trace.category("ai").instant("from_launch")
	if not ok:
		push_error("no recording of the ai category alone was running at launch")
	quit(0 if ok else 1)
