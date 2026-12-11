# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Started by scripts/run_tests.sh under a file size limit of
## PERFETTO_TEST_LIMIT_KB, as a full disk would cut a write short: the Perfetto
## tab must say that a trace it could not write whole was not saved.

const TabUi := preload("res://addons/perfetto_trace/debugger_tab_ui.gd")

var _failures: PackedStringArray = []


func _initialize() -> void:
	var limit := int(OS.get_environment("PERFETTO_TEST_LIMIT_KB")) * 1024
	_check(limit > 0, "PERFETTO_TEST_LIMIT_KB is not set")
	var small := PackedByteArray()
	small.resize(1024)
	var big := PackedByteArray()
	big.resize(limit * 4)

	_check(TabUi.write_trace("user://small.perfetto-trace", small) == OK, "a small trace")
	_check(
		TabUi.write_trace("user://big.perfetto-trace", big) == ERR_FILE_CANT_WRITE,
		"a trace over the limit is not written"
	)
	_check(
		TabUi.write_trace("user://missing/dir/x.perfetto-trace", small) != OK,
		"a file that cannot be opened"
	)

	# The tab itself, sent a trace too big to write.
	var tab := TabUi.new()
	var saved: PackedStringArray = []
	tab.trace_saved.connect(func(path: String) -> void: saved.append(path))
	_check(tab.received("perfetto:trace_begin", [big.size()]), "trace_begin")
	_check(tab.received("perfetto:trace_chunk", [big]), "trace_chunk")
	_check(tab.received("perfetto:trace_end", []), "trace_end")
	_check(saved.is_empty(), "the tab did not report a trace saved")
	_check(tab._status.text.begins_with("Could not write "), "it says so: %s" % tab._status.text)
	_check(tab._open.disabled, "nothing to open")
	tab.free()

	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("save trace test: ok")
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("save trace test: %s" % what)
