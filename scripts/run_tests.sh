#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Runs the tests headlessly against the library scripts/build.sh built for
# the editor (`-t editor`). Step 1 runs everywhere; step 2 needs Perfetto's
# Linux tools and is skipped on macOS and Windows.
#
#   1. In-process: tests/run_tests.gd records a trace to a file and
#      tests/expect.py checks it with Perfetto's trace processor.
#   2. System: the same script runs again beside a private `traced`, and a
#      trace recorded by the `perfetto` command line must hold the same
#      events. This is the path a trace of an Android device takes.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

GODOT_BIN="${GODOT:-}"
if [[ -z "$GODOT_BIN" ]]; then
	for candidate in godot godot4 Godot; do
		if command -v "$candidate" >/dev/null 2>&1; then
			GODOT_BIN="$candidate"
			break
		fi
	done
fi
if [[ -z "$GODOT_BIN" ]]; then
	echo "No Godot binary found. Set GODOT=/path/to/godot (4.4 or newer)." >&2
	exit 2
fi
echo "Using Godot: $("$GODOT_BIN" --headless --version)"

TOOLS="$("$REPO_ROOT/scripts/fetch_tools.sh")"
WORK="$(mktemp -d)"
TRACED_PID=""
RECORD_PID=""
cleanup() {
	local status=$?
	[[ -n "$RECORD_PID" ]] && kill "$RECORD_PID" 2>/dev/null || true
	[[ -n "$TRACED_PID" ]] && kill "$TRACED_PID" 2>/dev/null || true
	rm -rf -- "$WORK"
	exit "$status"
}
trap cleanup EXIT

PYTHON="${PYTHON:-}"
if [[ -z "$PYTHON" ]]; then
	PYTHON="$(command -v python3 || command -v python)"
fi

# The game's user:// directory, kept out of the developer's own (Linux; the
# other platforms have no such switch, and the script overwrites its files).
export XDG_DATA_HOME="$WORK/data"
mkdir -p "$XDG_DATA_HOME"
# Sets USER_DIR to where the game wrote its traces, from the line it prints.
run_game() {
	"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/run_tests.gd 2>&1 | tee "$WORK/game.log"
	USER_DIR="$(sed -n 's|^tests: recorded \(.*\)/test\.perfetto-trace.*$|\1|p' "$WORK/game.log" | tr -d '\r' | tail -1)"
	if [[ -z "$USER_DIR" ]]; then
		echo "The test script did not report a trace." >&2
		return 1
	fi
}

# The first headless run imports assets; it exits before any script runs.
"$GODOT_BIN" --headless --path "$REPO_ROOT" --import >/dev/null 2>&1 || true

echo "== in-process recording"
run_game
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/test.perfetto-trace" \
	--process "Godot Perfetto Demo"
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/second.perfetto-trace" \
	--only kept:ai kept_too:ai
# Streamed: written to its file as it ran.
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/streamed.perfetto-trace" \
	--only streamed:game streamed_late:game
# Never stopped: written when the game quit.
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/quit.perfetto-trace" \
	--only recorded_at_quit:game

echo "== a recording asked for on the command line"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/launch_game.gd -- \
	--perfetto-trace=user://launch.perfetto-trace --perfetto-buffer-kb=512 --perfetto-categories=ai --perfetto-streaming
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/launch.perfetto-trace" \
	--only from_launch:ai

echo "== what the Trace autoload adds by itself, and a hitch saved"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/automatic_game.gd 2>&1 | tee "$WORK/automatic.log"
AUTOMATIC=(frame:frames physics_tick:frames counter:godot.fps counter:custom.test/answer)
# Godot 4.4 has no Logger class to hear errors with.
if grep -q "^automatic test: ok, errors traced" "$WORK/automatic.log"; then
	AUTOMATIC+=(warning:log)
else
	grep -q "^automatic test: ok" "$WORK/automatic.log"
fi
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/automatic.perfetto-trace" \
	--has "${AUTOMATIC[@]}"
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/hitch.perfetto-trace" \
	--has slow_work:game hitch:frames frame:frames

echo "== scripts/summarize.py reads that trace"
SUMMARY="$(TRACE_PROCESSOR="$TOOLS/trace_processor_shell" "$PYTHON" "$REPO_ROOT/scripts/summarize.py" \
	"$USER_DIR/test.perfetto-trace" --frame frame --budget-ms 0.05)"
printf '%s\n' "$SUMMARY"
grep -Eq '^  game +physics +3 ' <<<"$SUMMARY"
grep -Eq '^  enemies +3 +10 +11 +12$' <<<"$SUMMARY"
grep -Fq 'Frames (frame): 3, 3 over 0.05 ms' <<<"$SUMMARY"
[[ "$(grep -c ' ms at .*: physics ' <<<"$SUMMARY")" -eq 3 ]]

echo "== a recording started and collected over the debugger connection"
# The game outruns the 2 MiB ring buffer: what is left must still be readable.
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/debugger_test.gd
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/debugger.perfetto-trace" \
	--wrapped debugger_frame:game
# The same again, through the editor tab's controls.
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/debugger_tab.perfetto-trace" \
	--wrapped debugger_frame:game

if [[ "$(uname -s)" != "Linux" ]]; then
	echo "All tests passed (the system recording runs on Linux only)."
	exit 0
fi

echo "== system recording through a private traced"
export PERFETTO_PRODUCER_SOCK_NAME="$WORK/producer.sock"
export PERFETTO_CONSUMER_SOCK_NAME="$WORK/consumer.sock"
"$TOOLS/traced" >"$WORK/traced.log" 2>&1 &
TRACED_PID=$!
for _ in $(seq 1 50); do
	[[ -S "$PERFETTO_CONSUMER_SOCK_NAME" ]] && break
	sleep 0.1
done
"$TOOLS/perfetto" --txt -c "$REPO_ROOT/tests/system.pbtxt" -o "$WORK/system.perfetto-trace" \
	>"$WORK/perfetto.log" 2>&1 &
RECORD_PID=$!
sleep 1
run_game
# Let the producer's last events reach the service, then end the session.
sleep 1
kill -INT "$RECORD_PID"
wait "$RECORD_PID" || true
RECORD_PID=""
if ! "$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$WORK/system.perfetto-trace" --system; then
	echo "--- perfetto ---" >&2; cat "$WORK/perfetto.log" >&2
	echo "--- traced ---" >&2; cat "$WORK/traced.log" >&2
	exit 1
fi

echo "All tests passed."
