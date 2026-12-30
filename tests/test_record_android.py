# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT = REPO_ROOT / "scripts" / "record_android.sh"
FAKE_ADB = REPO_ROOT / "tests" / "fake_adb.sh"
BASH = "/bin/bash" if os.path.exists("/bin/bash") else (shutil.which("bash") or "bash")


class RecordAndroidDurationTest(unittest.TestCase):
    def _run(self, work: Path, *args: str) -> tuple[subprocess.CompletedProcess[str], Path]:
        config = work / "android.pbtxt"
        out = work / "android.perfetto-trace"
        env = os.environ.copy()
        env["ADB"] = str(FAKE_ADB)
        env["FAKE_ADB_CONFIG"] = str(config)
        result = subprocess.run(
            [BASH, str(SCRIPT), "-o", str(out), *args],
            capture_output=True,
            text=True,
            env=env,
        )
        return result, config

    def test_rejects_unexpected_positional_arguments_before_recording(self) -> None:
        for args in (("stray", "-t", "1"), ("--", "stray")):
            with self.subTest(args=args), tempfile.TemporaryDirectory() as tmp:
                result, config = self._run(Path(tmp), *args)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("Unexpected argument: stray", result.stderr)
                self.assertFalse(config.exists(), "no config should be sent to adb")

    def test_rejects_an_explicitly_empty_device_serial(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result, config = self._run(Path(tmp), "-s", "")
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("Device serial (-s) must not be empty.", result.stderr)
            self.assertFalse(config.exists(), "no config should be sent to adb")

    def test_leading_zero_durations_are_parsed_as_decimal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            for seconds, expected_ms in (("08", "8000"), ("010", "10000")):
                with self.subTest(seconds=seconds):
                    result, config = self._run(work, "-t", seconds)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(f"\nduration_ms: {expected_ms}\n", "\n" + config.read_text() + "\n")

    def test_rejects_nonpositive_nonnumeric_overflow_and_injected_durations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            marker = work / "injected"
            bad_values = (
                "",
                "0",
                "000",
                "-5",
                "abc",
                "10s",
                "4294968",
                "99999999999999999999",
                f"CATEGORIES[$(touch {marker})]",
            )
            for value in bad_values:
                with self.subTest(value=value):
                    config = work / "android.pbtxt"
                    config.unlink(missing_ok=True)
                    result, _ = self._run(work, "-t", value)
                    self.assertEqual(result.returncode, 2, f"{value}: stdout={result.stdout!r} stderr={result.stderr!r}")
                    self.assertFalse(config.exists(), f"{value} should fail before invoking adb")
                    self.assertFalse(marker.exists(), f"{value} must not execute shell commands")

    def test_rejects_missing_or_commented_game_anchor_for_categories(self) -> None:
        cases = (
            (
                "preexisting_category_without_game",
                'track_event_config {\n      enabled_categories: "frames"\n}\n',
                ("-g", "frames", "-g", "ai"),
            ),
            (
                "regex_dot_match_without_game",
                'track_event_config {\n      enabled_categories: "axb"\n}\n',
                ("-g", "a.b"),
            ),
            (
                "commented_game_only",
                'track_event_config {\n      # enabled_categories: "game"\n}\n',
                ("-g", "ai"),
            ),
        )
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            for label, cfg_text, extra_args in cases:
                with self.subTest(label=label):
                    custom_cfg = work / f"{label}.pbtxt"
                    custom_cfg.write_text(cfg_text, newline="\n")
                    sent_cfg = work / "android.pbtxt"
                    sent_cfg.unlink(missing_ok=True)
                    result, _ = self._run(work, "-c", str(custom_cfg), *extra_args)
                    self.assertEqual(
                        result.returncode,
                        2,
                        f"{label}: stdout={result.stdout!r} stderr={result.stderr!r}",
                    )
                    self.assertFalse(sent_cfg.exists(), f"{label} should fail before invoking adb")

    def test_inserts_categories_after_active_game_anchor_not_comment(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            custom_cfg = work / "custom.pbtxt"
            custom_cfg.write_text(
                'data_sources {\n'
                '  config {\n'
                '    track_event_config {\n'
                '      # enabled_categories: "game"\n'
                '      enabled_categories: "game"\n'
                '    }\n'
                '  }\n'
                '}\n',
                newline="\n",
            )
            result, sent_cfg = self._run(work, "-c", str(custom_cfg), "-g", "ai", "-g", "physics")
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = [line.strip() for line in sent_cfg.read_text().splitlines()]
            active_idx = lines.index('enabled_categories: "game"')
            self.assertEqual(lines[active_idx + 1], 'enabled_categories: "ai"')
            self.assertEqual(lines[active_idx + 2], 'enabled_categories: "physics"')

    def test_replaces_indented_or_spaced_duration_ms_lines(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            custom_cfg = work / "custom.pbtxt"
            custom_cfg.write_text(
                "# duration_ms: 99999\n"
                "  duration_ms: 10000\n"
                "duration_ms : 20000\n"
                'data_sources { config { name: "track_event" } }\n',
                newline="\n",
            )
            result, sent_cfg = self._run(work, "-c", str(custom_cfg), "-t", "5")
            self.assertEqual(result.returncode, 0, result.stderr)
            active_durations = [
                line.strip()
                for line in sent_cfg.read_text().splitlines()
                if line.lstrip().startswith("duration_ms")
            ]
            self.assertEqual(active_durations, ["duration_ms: 5000"])
            self.assertIn("# duration_ms: 99999", sent_cfg.read_text())

    def test_failed_or_empty_pull_removes_remote_and_does_not_clobber_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            out = work / "existing.perfetto-trace"
            out.write_bytes(b"previous-good-trace")
            rm_log = work / "removed.log"
            failing_adb = work / "failing_adb.sh"
            failing_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'case "${1:-}" in\n'
                '  get-serialno) echo "fake-device" ;;\n'
                "  shell)\n"
                '    if [[ "${2:-}" == "perfetto" ]]; then cat >/dev/null; exit 0; fi\n'
                '    if [[ "${2:-}" == "rm" ]]; then echo "$4" >>"$RM_LOG"; exit 0; fi\n'
                "    ;;\n"
                "  exec-out)\n"
                '    if [[ "$PULL_MODE" == "empty" ]]; then exit 0; fi\n'
                '    printf "partial"\n'
                "    exit 1\n"
                "    ;;\n"
                "esac\n",
                newline="\n",
            )
            failing_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(failing_adb)
            env["RM_LOG"] = str(rm_log)
            for mode in ("partial", "empty"):
                with self.subTest(mode=mode):
                    env["PULL_MODE"] = mode
                    rm_log.unlink(missing_ok=True)
                    result = subprocess.run(
                        [BASH, str(SCRIPT), "-o", str(out), "-t", "2"],
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    if mode == "empty":
                        self.assertIn("Downloaded trace is empty", result.stderr)
                    self.assertEqual(out.read_bytes(), b"previous-good-trace")
                    self.assertEqual(list(work.glob("existing.perfetto-trace.tmp.*")), [])
                    self.assertTrue(rm_log.exists(), "remote trace must be removed on pull failure")
                    self.assertIn("/data/misc/perfetto-traces/godot-perfetto-", rm_log.read_text())

    def test_failed_get_serialno_aborts_before_recording_or_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            out = work / "trace.perfetto-trace"
            call_log = work / "adb_calls.log"
            failing_adb = work / "no_device_adb.sh"
            failing_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'echo "$*" >>"$CALL_LOG"\n'
                'if [[ "${1:-}" == "get-serialno" ]]; then\n'
                '  echo "error: no devices/emulators found" >&2\n'
                "  exit 1\n"
                "fi\n"
                "exit 0\n",
                newline="\n",
            )
            failing_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(failing_adb)
            env["CALL_LOG"] = str(call_log)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-o", str(out), "-t", "2", "-p", "com.example.game"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("Recording on ", result.stdout)
            calls = call_log.read_text().splitlines()
            self.assertEqual(calls, ["get-serialno"], f"unexpected adb calls after get-serialno failure: {calls}")

    def test_dash_prefixed_output_and_config_paths_succeed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            cfg = work / "-custom.pbtxt"
            cfg.write_text('data_sources { config { name: "track_event" } }\n', newline="\n")
            sent_cfg = work / "sent.pbtxt"
            env = os.environ.copy()
            env["ADB"] = str(FAKE_ADB)
            env["FAKE_ADB_CONFIG"] = str(sent_cfg)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-c", "-custom.pbtxt", "-o", "-trace.perfetto-trace", "-t", "2"],
                cwd=work,
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 0, f"stdout={result.stdout!r} stderr={result.stderr!r}")
            out = work / "-trace.perfetto-trace"
            self.assertTrue(out.exists(), "dash-prefixed output trace must be written")
            self.assertIn("fake trace", out.read_text())
            self.assertEqual(list(work.glob("-trace.perfetto-trace.tmp.*")), [])

    def test_failed_pull_with_dash_prefixed_output_cleans_temp_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            failing_adb = work / "failing_adb.sh"
            failing_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'case "${1:-}" in\n'
                '  get-serialno) echo "fake-device" ;;\n'
                "  shell)\n"
                '    if [[ "${2:-}" == "perfetto" ]]; then cat >/dev/null; exit 0; fi\n'
                "    exit 0\n"
                "    ;;\n"
                "  exec-out)\n"
                '    printf "partial"\n'
                "    exit 1\n"
                "    ;;\n"
                "esac\n",
                newline="\n",
            )
            failing_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(failing_adb)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-o", "-trace.perfetto-trace", "-t", "2"],
                cwd=work,
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(list(work.glob("-trace.perfetto-trace.tmp.*")), [])
            self.assertFalse((work / "-trace.perfetto-trace").exists())

    def test_rejects_empty_output_path_before_invoking_adb(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            call_log = work / "adb_calls.log"
            stub_adb = work / "stub_adb.sh"
            stub_adb.write_text(
                "#!/usr/bin/env bash\n"
                'echo "$*" >>"$CALL_LOG"\n'
                "exit 0\n",
                newline="\n",
            )
            stub_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(stub_adb)
            env["CALL_LOG"] = str(call_log)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-o", "", "-t", "2"],
                cwd=work,
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 2, f"stdout={result.stdout!r} stderr={result.stderr!r}")
            self.assertFalse(call_log.exists(), "empty -o must fail before invoking adb")

    def test_rejects_directory_output_path_before_invoking_adb(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            outdir = work / "traces"
            outdir.mkdir()
            call_log = work / "adb_calls.log"
            stub_adb = work / "stub_adb.sh"
            stub_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'echo "$*" >>"$CALL_LOG"\n'
                'case "${1:-}" in\n'
                '  get-serialno) echo "fake-device" ;;\n'
                "  shell)\n"
                '    if [[ "${2:-}" == "perfetto" ]]; then cat >/dev/null; fi\n'
                "    ;;\n"
                '  exec-out) printf "fake trace\\n" ;;\n'
                "esac\n",
                newline="\n",
            )
            stub_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(stub_adb)
            env["CALL_LOG"] = str(call_log)
            for label, target in (
                ("existing_dir", str(outdir)),
                ("existing_dir_trailing_slash", f"{outdir}/"),
                ("missing_dir_trailing_slash", f"{work / 'missing'}/"),
            ):
                with self.subTest(label=label):
                    call_log.unlink(missing_ok=True)
                    result = subprocess.run(
                        [BASH, str(SCRIPT), "-o", target, "-t", "2"],
                        cwd=work,
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertEqual(
                        result.returncode,
                        2,
                        f"{label}: stdout={result.stdout!r} stderr={result.stderr!r}",
                    )
                    self.assertFalse(call_log.exists(), f"{label} must fail before invoking adb")
                    self.assertEqual(list(outdir.iterdir()), [], f"{label} must not leave files in output dir")

    def test_rejects_missing_or_unwritable_output_parent_before_invoking_adb(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            regular_file = work / "not-a-dir"
            regular_file.write_text("file", encoding="utf-8")
            readonly_dir = work / "readonly"
            readonly_dir.mkdir()
            readonly_dir.chmod(0o555)
            call_log = work / "adb_calls.log"
            stub_adb = work / "stub_adb.sh"
            stub_adb.write_text(
                "#!/usr/bin/env bash\n"
                'echo "$*" >>"$CALL_LOG"\n'
                "exit 0\n",
                newline="\n",
            )
            stub_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(stub_adb)
            env["CALL_LOG"] = str(call_log)
            cases = [
                ("missing_parent", str(work / "missing" / "trace.perfetto-trace")),
                ("file_as_parent", str(regular_file / "trace.perfetto-trace")),
            ]
            if not os.access(readonly_dir, os.W_OK):
                cases.append(("readonly_parent", str(readonly_dir / "trace.perfetto-trace")))
            try:
                for label, target in cases:
                    with self.subTest(label=label):
                        call_log.unlink(missing_ok=True)
                        result = subprocess.run(
                            [BASH, str(SCRIPT), "-o", target, "-t", "2"],
                            cwd=work,
                            capture_output=True,
                            text=True,
                            env=env,
                        )
                        self.assertEqual(
                            result.returncode,
                            2,
                            f"{label}: stdout={result.stdout!r} stderr={result.stderr!r}",
                        )
                        self.assertFalse(call_log.exists(), f"{label} must fail before invoking adb")
            finally:
                readonly_dir.chmod(0o755)

    def test_failed_recorder_skips_app_restart(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            out = work / "trace.perfetto-trace"
            call_log = work / "adb_calls.log"
            stub_adb = work / "failing_recorder_adb.sh"
            stub_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'echo "$*" >>"$CALL_LOG"\n'
                'case "${1:-}" in\n'
                '  get-serialno) echo "fake-device" ;;\n'
                "  shell)\n"
                '    if [[ "${2:-}" == "perfetto" ]]; then\n'
                "      cat >/dev/null\n"
                '      echo "perfetto failed" >&2\n'
                "      exit 1\n"
                "    fi\n"
                "    ;;\n"
                "esac\n"
                "exit 0\n",
                newline="\n",
            )
            stub_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(stub_adb)
            env["CALL_LOG"] = str(call_log)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-o", str(out), "-t", "2", "-p", "com.example.game"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertNotEqual(result.returncode, 0)
            calls = call_log.read_text().splitlines()
            self.assertFalse(
                any("force-stop" in line or "monkey" in line for line in calls),
                f"must not restart app when perfetto already exited: {calls}",
            )

    def test_failed_launch_says_so(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            out = work / "trace.perfetto-trace"
            call_log = work / "adb_calls.log"
            stub_adb = work / "no_such_package_adb.sh"
            # What monkey does for a package that is not installed.
            stub_adb.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'echo "$*" >>"$CALL_LOG"\n'
                'case "${1:-}" in\n'
                '  get-serialno) echo "fake-device" ;;\n'
                "  shell)\n"
                '    case "${2:-}" in\n'
                "      perfetto) cat >/dev/null; exec sleep 30 ;;\n"
                '      monkey) echo "** No activities found to run, monkey aborted."; exit 252 ;;\n'
                "    esac\n"
                "    ;;\n"
                "esac\n"
                "exit 0\n",
                newline="\n",
            )
            stub_adb.chmod(0o755)
            env = os.environ.copy()
            env["ADB"] = str(stub_adb)
            env["CALL_LOG"] = str(call_log)
            result = subprocess.run(
                [BASH, str(SCRIPT), "-o", str(out), "-t", "30", "-p", "com.example.typo"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("Could not start com.example.typo", result.stderr)
            self.assertIn("No activities found to run", result.stderr)
            self.assertFalse(out.exists(), "no trace should be written")
            self.assertIn("shell rm -f", call_log.read_text(), "the device's trace file should be removed")


if __name__ == "__main__":
    unittest.main()
