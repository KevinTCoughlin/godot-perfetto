#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Records a system Perfetto trace on the attached Android device and pulls it
# here: the game's events (the `game` category) beside the scheduler, CPU
# frequency and the frame timeline. Open the result at https://ui.perfetto.dev.
#
#   scripts/record_android.sh [-o out.perfetto-trace] [-c config.pbtxt]
#                             [-p package] [-t seconds]
#
# With -p the package is started (or restarted) once the recording runs, so
# the trace has its launch. The device must be unlocked.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADB="${ADB:-adb}"
OUT="trace.perfetto-trace"
CONFIG="$REPO_ROOT/configs/android.pbtxt"
PACKAGE=""
SECONDS_TO_RECORD=""

while getopts "o:c:p:t:h" opt; do
	case "$opt" in
		o) OUT="$OPTARG" ;;
		c) CONFIG="$OPTARG" ;;
		p) PACKAGE="$OPTARG" ;;
		t) SECONDS_TO_RECORD="$OPTARG" ;;
		h) sed -n '6,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) exit 2 ;;
	esac
done

REMOTE="/data/misc/perfetto-traces/godot-perfetto-$$.perfetto-trace"
TEXT="$(cat "$CONFIG")"
if [[ -n "$SECONDS_TO_RECORD" ]]; then
	TEXT="$(printf '%s\n' "$TEXT" | grep -v '^duration_ms:')"$'\n'"duration_ms: $((SECONDS_TO_RECORD * 1000))"
fi

echo "Recording on $("$ADB" get-serialno) ..."
printf '%s\n' "$TEXT" | "$ADB" shell perfetto --txt -c - -o "$REMOTE" &
RECORDER=$!
if [[ -n "$PACKAGE" ]]; then
	sleep 1
	"$ADB" shell am force-stop "$PACKAGE"
	"$ADB" shell monkey -p "$PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
fi
wait "$RECORDER"

"$ADB" exec-out cat "$REMOTE" >"$OUT"
"$ADB" shell rm -f "$REMOTE"
echo "Wrote $OUT ($(wc -c <"$OUT") bytes). Open it at https://ui.perfetto.dev"
