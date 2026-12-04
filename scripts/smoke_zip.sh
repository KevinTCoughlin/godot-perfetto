#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# What someone who downloads the zip does: unpacks it into a new, empty Godot
# project, enables the plugin, and records a trace. Fails unless the editor
# opens the project without an error and the trace is written.
#
#   scripts/smoke_zip.sh dist/godot-perfetto-VERSION.zip
#
# Needs Godot on PATH, or GODOT=, on a platform the zip has an editor library
# for.

set -euo pipefail

ZIP="${1:-}"
if [[ -z "$ZIP" || ! -f "$ZIP" ]]; then
	sed -n '6,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
	exit 2
fi
ZIP="$(cd "$(dirname "$ZIP")" && pwd)/$(basename "$ZIP")"
GODOT_BIN="${GODOT:-godot}"

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
PROJECT="$WORK/project"
mkdir -p "$PROJECT"
# Kept out of the developer's own editor settings and user:// (Linux).
export XDG_DATA_HOME="$WORK/data" XDG_CONFIG_HOME="$WORK/config" XDG_CACHE_HOME="$WORK/cache"

unzip -q "$ZIP" -d "$PROJECT"
cat >"$PROJECT/project.godot" <<'PROJECT'
config_version=5

[application]

config/name="Zip Smoke Test"

[autoload]

Trace="*res://addons/perfetto_trace/trace.gd"

[editor_plugins]

enabled=PackedStringArray("res://addons/perfetto_trace/plugin.cfg")
PROJECT
cat >"$PROJECT/smoke.gd" <<'SCRIPT'
extends SceneTree

const PATH := "user://smoke.perfetto-trace"


func _initialize() -> void:
	var trace: Node = root.get_node_or_null("Trace")
	var ok: bool = trace != null and trace.is_available()
	if ok:
		ok = trace.start_recording(PATH) == OK
		trace.begin("smoke", {"from": "the zip"})
		trace.end()
		ok = trace.stop_recording() == OK and ok
		ok = ok and FileAccess.get_file_as_bytes(PATH).size() > 100
	print("smoke: %s" % ("recorded a trace" if ok else "FAILED"))
	quit(0 if ok else 1)
SCRIPT

echo "== the editor opens the project"
# Imports, loads the extension and the plugin (with its debugger tab).
"$GODOT_BIN" --headless --editor --quit-after 60 --path "$PROJECT" >"$WORK/editor.log" 2>&1 || true
if grep -E "ERROR|SCRIPT ERROR|Parse Error" "$WORK/editor.log"; then
	echo "The editor reported errors opening a project with the zip in it." >&2
	exit 1
fi

echo "== a script records a trace"
"$GODOT_BIN" --headless --path "$PROJECT" --script res://smoke.gd 2>&1 | tee "$WORK/game.log"
grep -q "^smoke: recorded a trace" "$WORK/game.log"
if grep -E "ERROR" "$WORK/game.log"; then
	exit 1
fi
echo "The zip works in a new project."
