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
#                             [-s serial] [-x extra]...
#
# With -p the package is started (or restarted) once the recording runs, so
# the trace has its launch. Each -g also records a PerfettoTrace.category()
# of that name. -s picks one of several attached devices. The device must be
# unlocked.
#
# Each -x adds a data source from configs/extras/: cpu (the game's call
# stacks, sampled), heap (its native allocations), power (battery and power
# rails). cpu and heap need -p and an app that is debuggable or profileable,
# and go in separate recordings: together, the samples lose their stacks.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADB="${ADB:-adb}"
OUT="trace.perfetto-trace"
CONFIG="$REPO_ROOT/configs/android.pbtxt"
PACKAGE=""
SECONDS_TO_RECORD=""
DURATION_SET=0
CATEGORIES=()
EXTRAS=()

while getopts "o:c:p:t:g:s:x:h" opt; do
	case "$opt" in
		o) OUT="$OPTARG" ;;
		c) CONFIG="$OPTARG" ;;
		p) PACKAGE="$OPTARG" ;;
		t) SECONDS_TO_RECORD="$OPTARG"; DURATION_SET=1 ;;
		g) CATEGORIES+=("$OPTARG") ;;
		s)
			if [[ -z "$OPTARG" ]]; then
				echo "Device serial (-s) must not be empty." >&2
				exit 2
			fi
			export ANDROID_SERIAL="$OPTARG"
			;;
		x) EXTRAS+=("$OPTARG") ;;
		h) sed -n '6,23p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) exit 2 ;;
	esac
done
shift "$((OPTIND - 1))"
if (( $# > 0 )); then
	printf 'Unexpected argument: %s\n' "$1" >&2
	exit 2
fi

if [[ -z "$OUT" ]]; then
	echo "Output path must not be empty." >&2
	exit 2
fi
if [[ -d "$OUT" || "$OUT" == */ ]]; then
	echo "Output path must be a file, not a directory: $OUT" >&2
	exit 2
fi
OUT_DIR="$(dirname -- "$OUT")"
if [[ ! -d "$OUT_DIR" ]]; then
	echo "Output directory does not exist: $OUT_DIR" >&2
	exit 2
fi
if [[ ! -w "$OUT_DIR" ]]; then
	echo "Output directory is not writable: $OUT_DIR" >&2
	exit 2
fi

REMOTE="/data/misc/perfetto-traces/godot-perfetto-$$.perfetto-trace"
TEXT="$(cat -- "$CONFIG")"
if [[ "$DURATION_SET" -eq 1 ]]; then
	if [[ ! "$SECONDS_TO_RECORD" =~ ^[0-9]+$ ]]; then
		echo "Not a duration in seconds: $SECONDS_TO_RECORD" >&2
		exit 2
	fi
	SECONDS_CLEAN="${SECONDS_TO_RECORD#"${SECONDS_TO_RECORD%%[!0]*}"}"
	if [[ -z "$SECONDS_CLEAN" || "${#SECONDS_CLEAN}" -gt 7 || "$SECONDS_CLEAN" -gt 4294967 ]]; then
		echo "Duration must be between 1 and 4294967 seconds: $SECONDS_TO_RECORD" >&2
		exit 2
	fi
	TEXT="$(printf '%s\n' "$TEXT" | grep -Ev '^[[:space:]]*duration_ms[[:space:]]*:' || true)"$'\n'"duration_ms: $((SECONDS_CLEAN * 1000))"
fi

# The ${a[@]+...} forms: macOS ships bash 3.2, where `set -u` calls an
# empty array unbound.
if [[ "${#CATEGORIES[@]}" -gt 0 ]]; then
	ADDED_CATEGORIES=""
	for category in "${CATEGORIES[@]}"; do
		if [[ ! "$category" =~ ^[A-Za-z0-9_.:-]+$ ]]; then
			echo "Not a category name: $category" >&2
			exit 2
		fi
		ADDED_CATEGORIES+=$'\n'"      enabled_categories: \"$category\""
	done
	if ! grep -Eq '^[[:space:]]*enabled_categories: "game"[[:space:]]*$' <<<"$TEXT"; then
		echo "The config has no 'enabled_categories: \"game\"' line to add categories beside." >&2
		exit 2
	fi
	# Beside the active line that enables `game`, never inside a comment.
	TEXT="$(ADDED_CATEGORIES="$ADDED_CATEGORIES" awk '
		!inserted && /^[[:space:]]*enabled_categories: "game"[[:space:]]*$/ {
			print $0 ENVIRON["ADDED_CATEGORIES"]
			inserted = 1
			next
		}
		{ print }
	' <<<"$TEXT")"
fi

if [[ -n "$PACKAGE" && ! "$PACKAGE" =~ ^[A-Za-z0-9_.]+$ ]]; then
	echo "Not a package name: $PACKAGE" >&2
	exit 2
fi
if [[ " ${EXTRAS[*]-} " == *" cpu "* && " ${EXTRAS[*]-} " == *" heap "* ]]; then
	echo "-x cpu and -x heap go in separate recordings: together, the CPU samples lose their call stacks." >&2
	exit 2
fi
for extra in ${EXTRAS[@]+"${EXTRAS[@]}"}; do
	fragment="$REPO_ROOT/configs/extras/$extra.pbtxt"
	if [[ ! "$extra" =~ ^[a-z]+$ || ! -f "$fragment" ]]; then
		echo "No such extra: $extra (there are: $(cd "$REPO_ROOT/configs/extras" && ls | sed 's/\.pbtxt$//' | tr '\n' ' '))" >&2
		exit 2
	fi
	if grep -q '"PACKAGE"' "$fragment" && [[ -z "$PACKAGE" ]]; then
		echo "-x $extra needs -p PACKAGE: it follows one app." >&2
		exit 2
	fi
	TEXT+=$'\n'"$(sed "s/\"PACKAGE\"/\"$PACKAGE\"/" "$fragment")"
done

RECORDER=""
REMOTE_ACTIVE=0
OUT_TMP=""
cleanup() {
	if [[ -n "$OUT_TMP" ]]; then
		rm -f -- "$OUT_TMP"
	fi
	if [[ -n "$RECORDER" ]]; then
		kill "$RECORDER" 2>/dev/null || true
		wait "$RECORDER" 2>/dev/null || true
	fi
	if [[ "$REMOTE_ACTIVE" -eq 1 ]]; then
		"$ADB" shell rm -f "$REMOTE" >/dev/null 2>&1 || true
	fi
}
trap cleanup EXIT

SERIAL="$("$ADB" get-serialno)"
if [[ -z "$SERIAL" ]]; then
	echo "Could not determine Android device serial." >&2
	exit 1
fi
echo "Recording on $SERIAL ..."
REMOTE_ACTIVE=1
printf '%s\n' "$TEXT" | "$ADB" shell perfetto --txt -c - -o "$REMOTE" &
RECORDER=$!
if [[ -n "$PACKAGE" ]]; then
	sleep 1
	if kill -0 "$RECORDER" 2>/dev/null; then
		"$ADB" shell am force-stop "$PACKAGE"
		# monkey is chatty when it works; what it says matters when it does not.
		if ! LAUNCH_LOG="$("$ADB" shell monkey -p "$PACKAGE" -c android.intent.category.LAUNCHER 1 2>&1)"; then
			printf 'Could not start %s: is it installed on the device?\n%s\n' "$PACKAGE" "$LAUNCH_LOG" >&2
			exit 1
		fi
	fi
fi
wait "$RECORDER"
RECORDER=""

OUT_TMP="${OUT}.tmp.$$"
"$ADB" exec-out cat "$REMOTE" >"$OUT_TMP"
if [[ ! -s "$OUT_TMP" ]]; then
	echo "Downloaded trace is empty; not writing $OUT." >&2
	exit 1
fi
mv -f -- "$OUT_TMP" "$OUT"
OUT_TMP=""
"$ADB" shell rm -f "$REMOTE"
REMOTE_ACTIVE=0
echo "Wrote $OUT ($(wc -c <"$OUT") bytes). Open it at https://ui.perfetto.dev"
