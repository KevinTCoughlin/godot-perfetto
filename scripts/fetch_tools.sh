#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Downloads Perfetto's prebuilt tools for the tests into .cache/tools, pinned
# by checksum to the same release as the SDK the library is built with:
# trace_processor_shell everywhere, and on Linux traced and perfetto too.
# Prints the directory.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="v59.1"

case "$(uname -s)-$(uname -m)" in
	Linux-x86_64) ARCHIVE="linux-amd64"; SHA256="7deb8c2572c6ae7ec80cd719d388041079827b0c44a1659694d5d88faa4f501e" ;;
	Darwin-arm64) ARCHIVE="mac-arm64"; SHA256="91b2cb63c706526a2c067c219115f9f044fa8467459868757bae15c97906037f" ;;
	MINGW*-x86_64|MSYS*-x86_64) ARCHIVE="windows-amd64"; SHA256="f7ce9e3f43cb2c0c0525e79861054aa1a50a800bb88023b990d767247c80ac88" ;;
	*) echo "No pinned Perfetto tools for $(uname -s) $(uname -m)." >&2; exit 2 ;;
esac

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

# Extracts zip $1 into directory $2. The Windows runner image no longer ships
# unzip, so fall back to PowerShell there (paths converted for it by cygpath).
extract_zip() {
	if command -v unzip >/dev/null 2>&1; then
		unzip -q -o "$1" -d "$2"
	elif command -v pwsh >/dev/null 2>&1 && command -v cygpath >/dev/null 2>&1; then
		# shellcheck disable=SC2016 # PowerShell expands $env:, not bash
		ZIP_IN="$(cygpath -w "$1")" ZIP_OUT="$(cygpath -w "$2")" \
			pwsh -NoProfile -NonInteractive -Command \
			'$ErrorActionPreference = "Stop"; Expand-Archive -Force -LiteralPath $env:ZIP_IN -DestinationPath $env:ZIP_OUT'
	else
		echo "Need unzip (or PowerShell on Windows) to extract $1." >&2
		exit 1
	fi
}

DEST="$REPO_ROOT/.cache/tools"
if [[ ! -e "$DEST/$ARCHIVE/trace_processor_shell" && ! -e "$DEST/$ARCHIVE/trace_processor_shell.exe" ]]; then
	mkdir -p "$DEST"
	ZIP="$DEST/$ARCHIVE-$VERSION.zip"
	ZIP_PART="$ZIP.partial.$$"
	trap 'rm -f "$ZIP_PART"' EXIT
	curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 \
		-o "$ZIP_PART" "https://github.com/google/perfetto/releases/download/$VERSION/$ARCHIVE.zip"
	mv -f "$ZIP_PART" "$ZIP"
	trap - EXIT
	if [[ "$(sha256_of "$ZIP")" != "$SHA256" ]]; then
		echo "Checksum mismatch for $ARCHIVE.zip" >&2
		rm -f "$ZIP"
		exit 1
	fi
	extract_zip "$ZIP" "$DEST"
	rm -f "$ZIP" "$DEST/$ARCHIVE"/*.pdb
	chmod +x "$DEST/$ARCHIVE"/*
fi
echo "$DEST/$ARCHIVE"
