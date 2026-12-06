#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
#
# Stands in for adb when scripts/run_tests.sh runs scripts/record_android.sh
# with no device: the config the script sends is kept in $FAKE_ADB_CONFIG,
# and the "trace" it pulls back is a line of text.

set -euo pipefail

case "${1:-}" in
	get-serialno) echo "fake-device" ;;
	exec-out) echo "fake trace" ;;
	shell)
		if [[ "${2:-}" == "perfetto" ]]; then
			cat >"$FAKE_ADB_CONFIG"
		fi
		;;
	*) echo "fake adb: unexpected $*" >&2; exit 1 ;;
esac
