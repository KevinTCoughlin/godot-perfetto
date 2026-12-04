#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Downloads Perfetto's prebuilt Linux tools (trace_processor_shell, traced,
# perfetto) for the tests, into .cache/tools, pinned by checksum to the same
# release as the SDK the library is built with. Prints the directory.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="v59.1"

case "$(uname -m)" in
	x86_64) ARCHIVE="linux-amd64"; SHA256="7deb8c2572c6ae7ec80cd719d388041079827b0c44a1659694d5d88faa4f501e" ;;
	*) echo "No pinned Perfetto tools for $(uname -m)." >&2; exit 2 ;;
esac

DEST="$REPO_ROOT/.cache/tools"
if [[ ! -x "$DEST/$ARCHIVE/trace_processor_shell" ]]; then
	mkdir -p "$DEST"
	ZIP="$DEST/$ARCHIVE-$VERSION.zip"
	curl --fail --silent --show-error --location --retry 3 \
		-o "$ZIP" "https://github.com/google/perfetto/releases/download/$VERSION/$ARCHIVE.zip"
	echo "$SHA256  $ZIP" | sha256sum --check --quiet
	unzip -q -o "$ZIP" -d "$DEST"
	rm -f "$ZIP"
	chmod +x "$DEST/$ARCHIVE/trace_processor_shell" "$DEST/$ARCHIVE/traced" "$DEST/$ARCHIVE/perfetto"
fi
echo "$DEST/$ARCHIVE"
