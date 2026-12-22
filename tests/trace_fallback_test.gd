# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends SceneTree

## Verifies that addons/perfetto_trace/trace.gd matches PerfettoTrace's
## contract when the native extension is absent (iOS, web): invalid category
## names return null instead of a NoCategory object.

const TraceScript := preload("res://addons/perfetto_trace/trace.gd")

var _failures: PackedStringArray = []


func _initialize() -> void:
	_run()
	for failure in _failures:
		push_error(failure)
	if _failures.is_empty():
		print("trace fallback test: ok")
	quit(0 if _failures.is_empty() else 1)


func _run() -> void:
	var portable: Node = TraceScript.new()
	portable._trace = null
	_check(not portable.is_available(), "reports unavailable without native singleton")
	_check(not portable.is_enabled(), "reports disabled without native singleton")

	for bad in ["", "a,b", "a*b", 'a"b']:
		_check(
			portable.category(bad) == null,
			"invalid category '%s' must return null without native library" % bad
		)

	var ai: Object = portable.category("ai")
	_check(ai != null, "valid category 'ai' returns a fallback category")
	if ai != null:
		_check(ai.get_name() == "ai", "fallback category preserves its name")
		_check(not ai.is_enabled(), "fallback category is never enabled")
		_check(ai.scope("plan") == null, "fallback category scope returns null")

	portable.free()


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append("trace fallback test: %s" % what)
