#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Packs addons/perfetto_trace, with the libraries scripts/build.sh has built,
# into dist/godot-perfetto-VERSION.zip: the folder a game copies in.
#
#   scripts/package.sh VERSION [--require-all]
#
# The zip also carries the licenses of what the libraries contain (the
# Perfetto SDK and godot-cpp), taken from a build tree, so at least one build
# must have run here (or PERFETTO_LICENSE and GODOT_CPP_LICENSE name the
# files). --require-all fails unless every library named in
# perfetto_trace.gdextension is present.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-}"
REQUIRE_ALL=0
if [[ -z "$VERSION" || "$VERSION" == -* ]]; then
	sed -n '6,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
	exit 2
fi
shift
if [[ "${1:-}" == "--require-all" ]]; then
	REQUIRE_ALL=1
	shift
fi
if [[ $# -gt 0 ]]; then
	printf 'Unexpected argument: %s\n' "$1" >&2
	sed -n '6,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
	exit 2
fi

ADDON="$REPO_ROOT/addons/perfetto_trace"
missing=0
while IFS= read -r library; do
	if [[ ! -f "$REPO_ROOT/$library" ]]; then
		echo "Not built: $library" >&2
		missing=$((missing + 1))
	fi
done < <(sed -n 's|.*"res://\(addons/perfetto_trace/bin/[^"]*\)".*|\1|p' "$ADDON/perfetto_trace.gdextension")
if [[ "$missing" -gt 0 && "$REQUIRE_ALL" -eq 1 ]]; then
	echo "$missing libraries are missing." >&2
	exit 1
fi
shopt -s nullglob
LIBRARIES=("$ADDON"/bin/*.so "$ADDON"/bin/*.dll "$ADDON"/bin/*.dylib)
shopt -u nullglob
if [[ "${#LIBRARIES[@]}" -eq 0 ]]; then
	echo "No libraries in addons/perfetto_trace/bin: run scripts/build.sh first." >&2
	exit 1
fi

find_first() {
	find "$REPO_ROOT" -maxdepth 4 -path "$1" -print -quit 2>/dev/null
}
GODOT_CPP_LICENSE="${GODOT_CPP_LICENSE:-$(find_first '*/build-*/_deps/godot-cpp-src/LICENSE.md')}"
PERFETTO_LICENSE="${PERFETTO_LICENSE:-$(find_first '*/build-*/_deps/perfetto_sdk-src/LICENSE')}"
if [[ -z "$PERFETTO_LICENSE" && -f "$REPO_ROOT/.cache/sdk/LICENSE" ]]; then
	PERFETTO_LICENSE="$REPO_ROOT/.cache/sdk/LICENSE"
fi
if [[ -z "$GODOT_CPP_LICENSE" || -z "$PERFETTO_LICENSE" ]]; then
	echo "The Perfetto SDK's and godot-cpp's license files were not found in a build tree." >&2
	exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf -- "$STAGE"' EXIT
OUT_ADDON="$STAGE/addons/perfetto_trace"
mkdir -p "$OUT_ADDON/bin" "$OUT_ADDON/licenses"
cp "$ADDON"/perfetto_trace.gdextension "$ADDON"/perfetto_trace.gdextension.uid \
	"$ADDON"/*.gd "$ADDON"/*.gd.uid "$ADDON"/plugin.cfg "$ADDON"/LICENSE "$ADDON"/README.md \
	"$OUT_ADDON/"
cp "$ADDON"/bin/.gdignore "${LIBRARIES[@]}" "$OUT_ADDON/bin/"
cp "$PERFETTO_LICENSE" "$OUT_ADDON/licenses/perfetto-LICENSE.txt"
cp "$GODOT_CPP_LICENSE" "$OUT_ADDON/licenses/godot-cpp-LICENSE.md"
cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$OUT_ADDON/licenses/"
printf '%s\n' "$VERSION" >"$OUT_ADDON/VERSION"

mkdir -p "$REPO_ROOT/dist"
ZIP="$REPO_ROOT/dist/godot-perfetto-$VERSION.zip"
rm -f "$ZIP"
# Sorted, with fixed times, so the same libraries give the same zip.
(cd "$STAGE" && find addons -exec touch -d '2026-01-01T00:00:00Z' {} + \
	&& find addons -type f | LC_ALL=C sort | TZ=UTC zip -q -X "$ZIP" -@)
(cd "$REPO_ROOT/dist" && sha256sum "$(basename "$ZIP")" >"$(basename "$ZIP").sha256")
echo "Wrote dist/$(basename "$ZIP") ($(wc -c <"$ZIP") bytes, $missing libraries not built)"
unzip -l "$ZIP" | sed -n '4,$p'
