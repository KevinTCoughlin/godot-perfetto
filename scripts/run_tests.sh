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
FULL_MOUNTED=""
cleanup() {
	local status=$?
	if [[ -n "$FULL_MOUNTED" ]] && ! sudo -n umount "$FULL_MOUNTED"; then
		echo "warning: could not unmount the test tmpfs at $FULL_MOUNTED" >&2
	fi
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

echo "== scripts/summarize.py unit tests"
(cd "$REPO_ROOT" && "$PYTHON" -B -m unittest discover -s tests -p 'test_summarize*.py')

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

echo "== scripts/record_android.sh builds its config (against a stand-in adb)"
# /bin/bash: on macOS that is bash 3.2, the one a Mac user's shell runs it with.
record_android() {
	ADB="$REPO_ROOT/tests/fake_adb.sh" FAKE_ADB_CONFIG="$WORK/android.pbtxt" \
		/bin/bash "$REPO_ROOT/scripts/record_android.sh" -o "$WORK/android.perfetto-trace" "$@" >"$WORK/android.log" 2>&1
}
record_android -t 2 || { cat "$WORK/android.log" >&2; exit 1; }
grep -q 'enabled_categories: "game"' "$WORK/android.pbtxt"
grep -q '^duration_ms: 2000$' "$WORK/android.pbtxt"
grep -q '^fake trace$' "$WORK/android.perfetto-trace"
record_android -g ai -x power -x cpu -p com.example.game || { cat "$WORK/android.log" >&2; exit 1; }
grep -q 'enabled_categories: "ai"' "$WORK/android.pbtxt"
grep -q 'name: "android.power"' "$WORK/android.pbtxt"
grep -q 'target_cmdline: "com.example.game"' "$WORK/android.pbtxt"
if record_android -x cpu -x heap -p com.example.game; then
	echo "record_android.sh took -x cpu with -x heap" >&2
	exit 1
fi
(cd "$REPO_ROOT" && "$PYTHON" -B -m unittest tests/test_record_android.py tests/test_script_args.py)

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
# An `=` in the path is the path's own.
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/launch_game.gd -- \
	--perfetto-trace=user://launch=1.perfetto-trace --perfetto-buffer-kb=512 --perfetto-categories=ai --perfetto-streaming
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/launch=1.perfetto-trace" \
	--only from_launch:ai

echo "== odd input, and threads racing recordings that start and stop"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/stress_game.gd 2>&1 | tee "$WORK/stress.log"
grep -q "^stress test: ok" "$WORK/stress.log"
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/odd.perfetto-trace" \
	--has after_odd:game "flow step:game"
# Its names and units are odd text, its counters NaN and infinite.
TRACE_PROCESSOR="$TOOLS/trace_processor_shell" "$PYTHON" "$REPO_ROOT/scripts/summarize.py" \
	"$USER_DIR/odd.perfetto-trace" >"$WORK/odd_summary.log"

echo "== values at the edges, threads that come and go, restarts, a buffer that fills"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/encoding_game.gd 2>&1 | tee "$WORK/encoding.log"
grep -q "^encoding test: ok" "$WORK/encoding.log"
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/encoding.perfetto-trace" --encoding
for n in 0 1 2; do
	"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/restart_$n.perfetto-trace" --restart "$n"
done
# 800 KB in about a second into a 64 KiB buffer. A ring keeps the newest of
# it; a stream must keep all of it (it once kept only the last 3,000 or so).
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/filled.perfetto-trace" --filled
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/filled_streamed.perfetto-trace" \
	--filled-all

echo "== more tracks than a thread may describe before it starts over"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/tracks_game.gd 2>&1 | tee "$WORK/tracks.log"
grep -q "^tracks test: ok" "$WORK/tracks.log"
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/tracks.perfetto-trace" --tracks
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/tracks_handed_over.perfetto-trace" \
	--tracks-handed-over

echo "== a full disk fails the stop"
# A 64 KiB tmpfs: in a user namespace of its own where the kernel allows
# mounting one there, else through sudo where that needs no password (CI).
# Bounded: a stop that never returned would otherwise hold the run forever.
full_disk_game() {
	local status=0
	timeout 120 "$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/full_disk_game.gd || status=$?
	if [[ "$status" -eq 124 ]]; then
		echo "tests/full_disk_game.gd did not finish in 120 s: a stop on a full disk hung." >&2
	fi
	return "$status"
}
FULL_DIR="$WORK/full"
mkdir -p "$FULL_DIR"
if [[ "$(uname -s)" != "Linux" ]]; then
	echo "(skipped: Linux only)"
elif unshare -rm sh -c 'mount -t tmpfs -o size=64k tmpfs "$1"' _ "$FULL_DIR" 2>/dev/null; then
	export -f full_disk_game
	export GODOT_BIN REPO_ROOT
	PERFETTO_TEST_FULL_DIR="$FULL_DIR" unshare -rm bash -c \
		'mount -t tmpfs -o size=64k tmpfs "$PERFETTO_TEST_FULL_DIR" && full_disk_game'
elif sudo -n mount -t tmpfs -o "size=64k,uid=$(id -u),gid=$(id -g)" tmpfs "$FULL_DIR" 2>/dev/null; then
	FULL_MOUNTED="$FULL_DIR"
	PERFETTO_TEST_FULL_DIR="$FULL_DIR" full_disk_game
	if sudo -n umount "$FULL_DIR"; then
		FULL_MOUNTED=""
	else
		echo "warning: could not unmount the test tmpfs at $FULL_DIR" >&2
	fi
elif [[ -n "${CI:-}" ]]; then
	echo "No way to mount a small tmpfs here." >&2
	exit 1
else
	echo "(skipped: no user namespaces and no passwordless sudo to mount a tmpfs)"
fi

echo "== what the Trace autoload adds by itself, and a hitch saved"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/automatic_game.gd 2>&1 | tee "$WORK/automatic.log"
AUTOMATIC=(frame:frames physics_tick:frames counter:godot.fps counter:custom.test/answer
	unit:godot.fps=fps unit:godot.process_s=s unit:godot.memory_static_bytes=bytes)
if grep -q "^automatic test: custom monitors have units" "$WORK/automatic.log"; then
	AUTOMATIC+=(unit:custom.test/bytes=bytes)
fi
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
grep -Eq '^  temperature +°C +1 +41.5 +41.5 +41.5$' <<<"$SUMMARY"
grep -Fq 'Frames (frame): 3, 3 over 0.05 ms' <<<"$SUMMARY"
[[ "$(grep -c ' ms at .*: physics ' <<<"$SUMMARY")" -eq 3 ]]

echo "== and fails a run that is over budget or slower than a baseline"
summarize() {
	TRACE_PROCESSOR="$TOOLS/trace_processor_shell" "$PYTHON" "$REPO_ROOT/scripts/summarize.py" "$@" >"$WORK/gate.log" 2>&1
}
summarize "$USER_DIR/test.perfetto-trace" --frame frame --budget-ms 0.05 --max-over 3 --json "$WORK/now.json"
if summarize "$USER_DIR/test.perfetto-trace" --frame frame --budget-ms 0.05 --max-over 2; then
	echo "--max-over 2 passed a trace with 3 frames over budget" >&2
	exit 1
fi
summarize "$USER_DIR/test.perfetto-trace" --frame frame --baseline "$WORK/now.json"
# The same numbers as a baseline from a run twice as fast.
"$PYTHON" - "$WORK/now.json" "$WORK/faster.json" <<'HALVE'
import json, sys
numbers = json.load(open(sys.argv[1]))
numbers["frames"]["median_ms"] /= 2
numbers["frames"]["p99_ms"] /= 2
json.dump(numbers, open(sys.argv[2], "w"))
HALVE
if summarize "$USER_DIR/test.perfetto-trace" --frame frame --baseline "$WORK/faster.json"; then
	echo "--baseline passed a trace twice as slow as its baseline" >&2
	exit 1
fi
grep -q "frame median: .* (+100%)" "$WORK/gate.log"
# The autoload's frame slices are on a track of their own: the worst frames
# still name the work inside them.
summarize "$USER_DIR/hitch.perfetto-trace" --frame frame --categories frames,game --worst 1
grep -q " ms at .*: slow_work " "$WORK/gate.log"
# Thread slices in the same category as a named-track frame count, too.
summarize "$USER_DIR/automatic.perfetto-trace" --frame tracked_frame --categories game --worst 1
grep -q ' ms at .*: same_category_work ' "$WORK/gate.log"
# A name with quotes in it is one row, not split at its comma.
summarize "$USER_DIR/automatic.perfetto-trace" --categories game
grep -Eq '^  game +load "level", 2 +1 ' "$WORK/gate.log"

echo "== a recording started and collected over the debugger connection"
# The game outruns the 2 MiB ring buffer: what is left must still be readable.
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/debugger_test.gd
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/debugger.perfetto-trace" \
	--wrapped debugger_frame:game
# The same again, through the editor tab's controls.
"$PYTHON" "$REPO_ROOT/tests/expect.py" "$TOOLS/trace_processor_shell" "$USER_DIR/debugger_tab.perfetto-trace" \
	--wrapped debugger_frame:game

echo "== PerfettoFrames disconnects its signals on tree exit"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/perfetto_frames_test.gd

echo "== PerfettoHitches cleans up failed saves and backs off retries"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/perfetto_hitches_test.gd

echo "== Trace fallback rejects invalid category names without the native library"
"$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/trace_fallback_test.gd

echo "== the tab does not call a trace cut short saved"
# A file size limit stands in for a full disk: writes past it fail with
# EFBIG (SIGXFSZ ignored), as a full disk's fail with ENOSPC.
case "$(uname -s)" in
Linux | Darwin)
	(
		trap '' XFSZ
		ulimit -f 256
		PERFETTO_TEST_LIMIT_KB=256 exec "$GODOT_BIN" --headless --path "$REPO_ROOT" --script res://tests/save_trace_test.gd
	)
	;;
*) echo "(skipped: no file size limit here)" ;;
esac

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
