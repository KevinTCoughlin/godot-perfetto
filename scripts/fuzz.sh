#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Builds the libFuzzer targets in tests/fuzz with clang, AddressSanitizer and
# UndefinedBehaviorSanitizer into build-fuzz/, then runs one of them.
#
#   scripts/fuzz.sh [--sdk PATH] [TARGET] [-- LIBFUZZER_ARGS...]
#
# TARGET defaults to track_event_fuzz. Without --sdk the pinned SDK is
# downloaded into .cache/sdk, as CMakeLists.txt pins it. Arguments after `--`
# go to libFuzzer, e.g. `-- -max_total_time=180 -jobs=4`. The corpus is kept
# in build-fuzz/corpus/TARGET; delete build-fuzz/ to start over.
#
# Linux or macOS with a clang that ships libFuzzer (Homebrew's llvm on macOS;
# Apple's clang does not). Set CXX to pick one.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_PATH=""
TARGET="track_event_fuzz"
TARGET_SET=0
while [[ $# -gt 0 ]]; do
	case "$1" in
		--sdk)
			if [[ $# -lt 2 || -z "$2" || "$2" == --* || "$2" == -h ]]; then
				echo "Missing argument for $1." >&2
				exit 2
			fi
			SDK_PATH="$2"; shift 2 ;;
		--) shift; break ;;
		-h|--help) sed -n '5,17p' "$0"; exit 0 ;;
		-*) echo "Unknown option: $1" >&2; exit 2 ;;
		*)
			if [[ "$TARGET_SET" -eq 1 ]]; then
				printf 'Unexpected argument: %s\n' "$1" >&2
				exit 2
			fi
			TARGET="$1"; TARGET_SET=1; shift ;;
	esac
done
SOURCE="$REPO_ROOT/tests/fuzz/$TARGET.cpp"
if [[ ! -f "$SOURCE" ]]; then
	echo "No fuzz target $SOURCE." >&2
	exit 2
fi

CXX="${CXX:-clang++}"
if ! grep -q clang <<<"$("$CXX" --version 2>/dev/null || true)"; then
	echo "$CXX is not clang: libFuzzer needs clang. Set CXX." >&2
	exit 2
fi

if [[ -z "$SDK_PATH" ]]; then
	SDK_PATH="$REPO_ROOT/.cache/sdk"
	if [[ ! -f "$SDK_PATH/perfetto.cc" ]]; then
		version="$(sed -n 's/^set(PERFETTO_TRACE_SDK_VERSION "\([^"]*\)".*/\1/p' "$REPO_ROOT/CMakeLists.txt")"
		sha256="$(grep -A1 '^set(PERFETTO_TRACE_SDK_SHA256' "$REPO_ROOT/CMakeLists.txt" | sed -n 's/^ *"\([0-9a-f]\{64\}\)"$/\1/p')"
		mkdir -p "$SDK_PATH"
		zip="$SDK_PATH/perfetto-cpp-sdk-src.zip"
		zip_part="$zip.partial.$$"
		trap 'rm -f "$zip_part"' EXIT
		curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 -o "$zip_part" \
			"https://github.com/google/perfetto/releases/download/$version/perfetto-cpp-sdk-src.zip"
		mv -f "$zip_part" "$zip"
		trap - EXIT
		if [[ "$( (sha256sum "$zip" 2>/dev/null || shasum -a 256 "$zip") | cut -d' ' -f1)" != "$sha256" ]]; then
			echo "Checksum mismatch for the Perfetto SDK $version." >&2
			rm -f "$zip"
			exit 1
		fi
		unset UNZIP UNZIPOPT
		unzip -q -o "$zip" -d "$SDK_PATH"
		rm -f "$zip"
	fi
fi

OUT="$REPO_ROOT/build-fuzz"
mkdir -p "$OUT/corpus/$TARGET"
# shellcheck disable=SC2054 # the commas are -fsanitize's own
FLAGS=(-std=c++17 -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=undefined)
# The SDK once: it is one large translation unit and does not change.
if [[ ! -f "$OUT/perfetto.o" ]]; then
	echo "Building the Perfetto SDK (once)..."
	"$CXX" "${FLAGS[@]}" -fsanitize=fuzzer-no-link -w -c "$SDK_PATH/perfetto.cc" -I "$SDK_PATH" -o "$OUT/perfetto.o"
fi
"$CXX" "${FLAGS[@]}" -fsanitize=fuzzer -Wall -Wextra -I "$SDK_PATH" -I "$REPO_ROOT/src" \
	"$SOURCE" "$OUT/perfetto.o" -lpthread -o "$OUT/$TARGET"
echo "Built $OUT/$TARGET"
cd "$OUT"
exec "./$TARGET" "$@" "corpus/$TARGET"
