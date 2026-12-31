#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Builds the GDExtension into addons/perfetto_trace/bin, for this machine
# (Linux, macOS as a universal library, or Windows from Git Bash) or, with
# --android, for an Android ABI through the NDK.
#
# Requirements: cmake >= 3.22, a C++17 compiler (Visual Studio on Windows;
# WINDOWS_ARCH=ARM64 builds for Windows on Arm), ninja or make elsewhere. For
# Android, an NDK: ANDROID_NDK_HOME, or the newest under $ANDROID_HOME/ndk.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TARGET="template_release"
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
ANDROID_ABI=""
IOS=0
GODOT_CPP_PATH=""
SDK_PATH=""
WERROR=0
CLEAN=0

usage() {
	cat <<'EOF'
Usage: scripts/build.sh [options]

Options:
  -t, --target TARGET   template_release (default), template_debug or editor.
      --android [ABI]   Cross-build for Android: arm64-v8a (default) or x86_64.
      --ios             Cross-build for iOS devices (arm64), on a Mac with Xcode.
                        Experimental: see "iOS" in the README.
  -j, --jobs N          Parallel compile jobs (default: nproc).
      --godot-cpp PATH  Use a local godot-cpp checkout.
      --sdk PATH        Use perfetto.h and perfetto.cc from PATH instead of
                        downloading the pinned release.
      --werror          Treat this project's warnings as errors (CI does).
      --clean           Remove the build directory first.
  -h, --help            Show this help.

Writes addons/perfetto_trace/bin/libperfetto_trace.<platform>.<target>.<arch>.<so|dll|dylib>
EOF
}

require_arg() {
	if [[ $# -lt 2 || -z "$2" || "$2" == --* || "$2" == -h ]]; then
		echo "Missing argument for $1." >&2
		usage >&2
		exit 2
	fi
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		-t|--target) require_arg "$@"; TARGET="$2"; shift 2 ;;
		--android)
			if [[ $# -gt 1 && -z "$2" ]]; then
				echo "Unsupported Android ABI ''." >&2
				exit 2
			elif [[ $# -gt 1 && "$2" != -* ]]; then
				ANDROID_ABI="$2"; shift 2
			else
				ANDROID_ABI="arm64-v8a"; shift
			fi ;;
		--ios) IOS=1; shift ;;
		-j|--jobs) require_arg "$@"; JOBS="$2"; shift 2 ;;
		--godot-cpp) require_arg "$@"; GODOT_CPP_PATH="$2"; shift 2 ;;
		--sdk) require_arg "$@"; SDK_PATH="$2"; shift 2 ;;
		--werror) WERROR=1; shift ;;
		--clean) CLEAN=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
done

case "$TARGET" in
	template_release|template_debug|editor) ;;
	*) echo "Invalid target '$TARGET'." >&2; exit 2 ;;
esac
# Optimised for every target: a tracer that is slow in debug exports would
# distort the frames it is there to measure. Set CMAKE_BUILD_TYPE yourself
# (cmake -DCMAKE_BUILD_TYPE=Debug) to step through it.
BUILD_TYPE="Release"

BUILD_DIR="$REPO_ROOT/build-$TARGET"
CONFIGURE_ARGS=(
	-S "$REPO_ROOT"
	-DCMAKE_BUILD_TYPE="$BUILD_TYPE"
	-DGODOTCPP_TARGET="$TARGET"
	-DPERFETTO_TRACE_WERROR="$([[ "$WERROR" -eq 1 ]] && echo ON || echo OFF)"
)
HOST="$(uname -s)"
case "$HOST" in
	MINGW*|MSYS*|CYGWIN*)
		# CMake's default there is Visual Studio, which finds MSVC itself;
		# Ninja would take whichever compiler is first on PATH.
		if [[ -n "${WINDOWS_ARCH:-}" ]]; then
			CONFIGURE_ARGS+=(-A "$WINDOWS_ARCH")
		fi
		;;
	*)
		if command -v ninja >/dev/null 2>&1; then
			CONFIGURE_ARGS+=(-G Ninja)
		fi
		;;
esac
if [[ "$IOS" -eq 1 ]]; then
	if [[ "$HOST" != "Darwin" ]]; then
		echo "--ios needs a Mac with Xcode." >&2
		exit 2
	fi
	BUILD_DIR="$BUILD_DIR-ios"
	# Godot 4's own floor on iOS.
	CONFIGURE_ARGS+=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0)
	# godot-cpp 4.4 looks Cocoa up for every Apple build and stops when the
	# iOS SDK has none; it links it on macOS only.
	CONFIGURE_ARGS+=(-DCOCOA_LIBRARY=unused-on-ios)
	# By path: with Ninja the SDK's bare name reaches the compiler as it is.
	CONFIGURE_ARGS+=(-DCMAKE_OSX_SYSROOT="$(xcrun --sdk iphoneos --show-sdk-path)")
elif [[ "$HOST" == "Darwin" && -z "$ANDROID_ABI" ]]; then
	# One library for both Mac architectures.
	CONFIGURE_ARGS+=("-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
fi
if [[ -n "$GODOT_CPP_PATH" ]]; then
	CONFIGURE_ARGS+=(-DPERFETTO_TRACE_GODOT_CPP_PATH="$GODOT_CPP_PATH")
fi
if [[ -n "$SDK_PATH" ]]; then
	CONFIGURE_ARGS+=(-DPERFETTO_TRACE_SDK_PATH="$SDK_PATH")
fi

if [[ -n "$ANDROID_ABI" ]]; then
	case "$ANDROID_ABI" in
		arm64-v8a|x86_64) ;;
		*) echo "Unsupported Android ABI '$ANDROID_ABI'." >&2; exit 2 ;;
	esac
	NDK="${ANDROID_NDK_HOME:-}"
	if [[ -z "$NDK" ]]; then
		SDK_ROOT="${ANDROID_HOME:-$HOME/Android/Sdk}"
		# A missing SDK or ndk directory should reach the diagnostic below.
		NDK="$(find "$SDK_ROOT/ndk" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1)" || NDK=""
	fi
	if [[ -z "$NDK" || ! -f "$NDK/build/cmake/android.toolchain.cmake" ]]; then
		echo "No Android NDK found. Set ANDROID_NDK_HOME." >&2
		exit 2
	fi
	BUILD_DIR="$BUILD_DIR-android-$ANDROID_ABI"
	CONFIGURE_ARGS+=(
		-DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake"
		-DANDROID_ABI="$ANDROID_ABI"
		# Godot 4's own floor.
		-DANDROID_PLATFORM=android-24
	)
fi

if [[ "$CLEAN" -eq 1 ]]; then
	rm -rf "$BUILD_DIR"
fi

cmake "${CONFIGURE_ARGS[@]}" -B "$BUILD_DIR"
cmake --build "$BUILD_DIR" --parallel "$JOBS" --config "$BUILD_TYPE"

echo
echo "Built libraries in addons/perfetto_trace/bin:"
ls -1 "$REPO_ROOT/addons/perfetto_trace/bin"
