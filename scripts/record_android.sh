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
#                             [-p package] [-t seconds] [-g category]...
#                             [-s serial]
#
# With -p the package is started (or restarted) once the recording runs, so
# the trace has its launch. Each -g also records a PerfettoTrace.category()
# of that name. -s picks one of several attached devices. The device must be
# unlocked.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADB="${ADB:-adb}"
OUT="trace.perfetto-trace"
CONFIG="$REPO_ROOT/configs/android.pbtxt"
PACKAGE=""
SECONDS_TO_RECORD=""
CATEGORIES=()

while getopts "o:c:p:t:g:s:h" opt; do
	case "$opt" in
		o) OUT="$OPTARG" ;;
		c) CONFIG="$OPTARG" ;;
		p) PACKAGE="$OPTARG" ;;
		t) SECONDS_TO_RECORD="$OPTARG" ;;
		g) CATEGORIES+=("$OPTARG") ;;
		s) export ANDROID_SERIAL="$OPTARG" ;;
		h) sed -n '6,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) exit 2 ;;
	esac
done

REMOTE="/data/misc/perfetto-traces/godot-perfetto-$$.perfetto-trace"
TEXT="$(cat "$CONFIG")"
if [[ -n "$SECONDS_TO_RECORD" ]]; then
	TEXT="$(printf '%s\n' "$TEXT" | grep -v '^duration_ms:')"$'\n'"duration_ms: $((SECONDS_TO_RECORD * 1000))"
fi

for category in "${CATEGORIES[@]}"; do
	if [[ ! "$category" =~ ^[A-Za-z0-9_.:-]+$ ]]; then
		echo "Not a category name: $category" >&2
		exit 2
	fi
	# Beside the line that enables `game`.
	TEXT="${TEXT/enabled_categories: \"game\"/enabled_categories: \"game\"
      enabled_categories: \"$category\"}"
done
if [[ "${#CATEGORIES[@]}" -gt 0 ]] && ! grep -q "enabled_categories: \"${CATEGORIES[0]}\"" <<<"$TEXT"; then
	echo "The config has no 'enabled_categories: \"game\"' line to add categories beside." >&2
	exit 2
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
