# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import summarize


class SummarizeArgsTest(unittest.TestCase):
    def test_exact_baseline_tolerance_is_allowed(self):
        def summary(ms):
            return {"frames": {"median_ms": ms, "p99_ms": ms}, "slices": {}}

        self.assertEqual(summarize.regressions(summary(3.6), summary(3.0), 20), [])
        self.assertEqual(len(summarize.regressions(summary(3.600001), summary(3.0), 20)), 2)

    def test_processor_filename_in_current_directory_is_not_a_path_lookup(self):
        with tempfile.TemporaryDirectory() as folder:
            previous = Path.cwd()
            try:
                os.chdir(folder)
                executable = Path("local-processor.exe")
                executable.touch()
                executable.chmod(0o755)
                for given, env in ((executable.name, ""), (None, executable.name)):
                    with self.subTest(given=given), patch.dict(os.environ, {"TRACE_PROCESSOR": env}):
                        self.assertEqual(Path(summarize.find_shell(given)), Path.cwd() / executable)
            finally:
                os.chdir(previous)

    def test_invalid_explicit_processor_path_does_not_fall_back(self):
        with tempfile.TemporaryDirectory() as folder:
            fallback = Path(folder) / "fallback.exe"
            fallback.touch()
            fallback.chmod(0o755)
            with patch.dict(os.environ, {"TRACE_PROCESSOR": str(fallback)}):
                self.assertEqual(summarize.find_shell(None), str(fallback))
                for given in ("", str(Path(folder) / "missing.exe"), folder):
                    with self.subTest(given=given):
                        with self.assertRaises(SystemExit) as result:
                            summarize.find_shell(given)
                        self.assertIn("--trace-processor", str(result.exception))
                        self.assertIn(repr(given), str(result.exception))

    def test_json_output_cannot_overwrite_the_input_trace(self):
        with tempfile.TemporaryDirectory() as folder:
            trace = Path(folder) / "game.pftrace"
            trace.write_bytes(b"recorded trace")
            alias = trace.with_name("summary.json")
            os.link(trace, alias)
            for output in (trace, alias):
                with self.subTest(output=output.name):
                    argv = ["summarize.py", str(trace), "--json", str(output)]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        patch.object(sys, "stdout"),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                        patch.object(summarize, "query", return_value=[]),
                    ):
                        with self.assertRaises(SystemExit) as exit_result:
                            summarize.main()
                    self.assertEqual(exit_result.exception.code, 2)
                    self.assertIn("--json output must not be the input trace", stderr.getvalue())
                    find_shell.assert_not_called()
                    self.assertEqual(trace.read_bytes(), b"recorded trace")

    def test_json_output_cannot_overwrite_the_baseline(self):
        for hard_link in (False, True):
            with self.subTest(hard_link=hard_link), tempfile.TemporaryDirectory() as folder:
                baseline = Path(folder) / "baseline.json"
                original = b'{"frames":null,"slices":{}}\n'
                baseline.write_bytes(original)
                output = baseline
                if hard_link:
                    output = baseline.with_name("summary.json")
                    os.link(baseline, output)
                argv = ["summarize.py", __file__, "--baseline", str(baseline), "--json", str(output)]
                stderr = io.StringIO()
                with (
                    patch.object(sys, "argv", argv),
                    patch.object(sys, "stdout"),
                    contextlib.redirect_stderr(stderr),
                    patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                    patch.object(summarize, "query", return_value=[]),
                ):
                    with self.assertRaises(SystemExit) as exit_result:
                        summarize.main()
                self.assertEqual(exit_result.exception.code, 2)
                self.assertIn("--json output must not be the baseline", stderr.getvalue())
                find_shell.assert_not_called()
                self.assertEqual(baseline.read_bytes(), original)

    def test_reports_unwritable_json_output_as_argument_error(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            blocked_parent = directory / "regular-file"
            blocked_parent.touch()
            for output in (directory, directory / "missing" / "summary.json", blocked_parent / "summary.json"):
                with self.subTest(output=output):
                    argv = ["summarize.py", __file__, "--json", str(output)]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        patch.object(sys, "stdout"),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell", return_value="fake-shell"),
                        patch.object(summarize, "query", return_value=[]),
                    ):
                        with self.assertRaises(SystemExit) as result:
                            summarize.main()
                    self.assertEqual(result.exception.code, 2)
                    self.assertIn("--json output", stderr.getvalue())
                    self.assertIn(repr(str(output)), stderr.getvalue())

    def test_rejects_an_explicitly_empty_baseline_path(self):
        argv = ["summarize.py", __file__, "--baseline", ""]
        stderr = io.StringIO()
        with (
            patch.object(sys, "argv", argv),
            patch.object(sys, "stdout"),
            contextlib.redirect_stderr(stderr),
            patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
            patch.object(summarize, "query", return_value=[]),
        ):
            with self.assertRaises(SystemExit) as result:
                summarize.main()
        self.assertEqual(result.exception.code, 2)
        self.assertIn("--baseline path must not be empty", stderr.getvalue())
        find_shell.assert_not_called()

    def test_rejects_an_explicitly_empty_json_output_path(self):
        argv = ["summarize.py", __file__, "--json", ""]
        stderr = io.StringIO()
        with (
            patch.object(sys, "argv", argv),
            patch.object(sys, "stdout"),
            contextlib.redirect_stderr(stderr),
            patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
            patch.object(summarize, "query", return_value=[]),
        ):
            with self.assertRaises(SystemExit) as result:
                summarize.main()
        self.assertEqual(result.exception.code, 2)
        self.assertIn("--json path must not be empty", stderr.getvalue())
        find_shell.assert_not_called()

    def test_rejects_an_explicitly_empty_frame_name(self):
        argv = ["summarize.py", __file__, "--frame", ""]
        stderr = io.StringIO()
        with (
            patch.object(sys, "argv", argv),
            patch.object(sys, "stdout"),
            contextlib.redirect_stderr(stderr),
            patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
            patch.object(summarize, "query", return_value=[]),
        ):
            with self.assertRaises(SystemExit) as result:
                summarize.main()
        self.assertEqual(result.exception.code, 2)
        self.assertIn("--frame name must not be empty", stderr.getvalue())
        find_shell.assert_not_called()

    def test_reports_unreadable_baseline_as_argument_error(self):
        with tempfile.TemporaryDirectory() as folder:
            for baseline in (Path(folder) / "missing.json", Path(folder)):
                with self.subTest(baseline=baseline):
                    argv = ["summarize.py", __file__, "--baseline", str(baseline)]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell") as find_shell,
                    ):
                        with self.assertRaises(SystemExit) as result:
                            summarize.main()
                    self.assertEqual(result.exception.code, 2)
                    self.assertIn("--baseline could not be read", stderr.getvalue())
                    self.assertIn(baseline.name, stderr.getvalue())
                    find_shell.assert_not_called()

    def test_rejects_truncated_baseline(self):
        with tempfile.TemporaryDirectory() as folder:
            baseline = Path(folder) / "baseline.json"
            baseline.write_text('{"slices":', encoding="utf-8")
            argv = ["summarize.py", __file__, "--baseline", str(baseline)]
            stderr = io.StringIO()
            with patch.object(sys, "argv", argv), contextlib.redirect_stderr(stderr):
                with self.assertRaises(SystemExit) as result:
                    summarize.main()
            self.assertEqual(result.exception.code, 2)
            self.assertIn("--baseline must contain valid JSON", stderr.getvalue())

    def test_rejects_baseline_without_a_slice_mapping(self):
        with tempfile.TemporaryDirectory() as folder:
            baseline = Path(folder) / "baseline.json"
            for payload in (None, [], {}, {"slices": []}):
                with self.subTest(payload=payload):
                    baseline.write_text(json.dumps(payload), encoding="utf-8")
                    argv = ["summarize.py", __file__, "--baseline", str(baseline)]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        patch.object(sys, "stdout"),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                        patch.object(summarize, "query", return_value=[]),
                    ):
                        with self.assertRaises(SystemExit) as exit_result:
                            summarize.main()
                    self.assertEqual(exit_result.exception.code, 2)
                    self.assertIn("--baseline must contain a 'slices' object", stderr.getvalue())
                    find_shell.assert_not_called()

    def test_rejects_negative_max_over_before_opening_trace(self):
        argv = ["summarize.py", __file__, "--frame", "frame", "--max-over", "-1"]
        frames = [dict(n="1", over="0", p50="1000000", p99="1000000", longest="1000000")]
        stderr = io.StringIO()
        with (
            patch.object(sys, "argv", argv),
            patch.object(sys, "stdout"),
            contextlib.redirect_stderr(stderr),
            patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
            patch.object(summarize, "query", side_effect=[[], [], frames, []]),
        ):
            with self.assertRaises(SystemExit) as exit_result:
                summarize.main()
        self.assertEqual(exit_result.exception.code, 2)
        self.assertIn("--max-over must be nonnegative", stderr.getvalue())
        find_shell.assert_not_called()

    def test_rejects_negative_worst_before_opening_trace(self):
        argv = ["summarize.py", __file__, "--frame", "frame", "--worst", "-1"]
        stderr = io.StringIO()
        with (
            patch.object(sys, "argv", argv),
            patch.object(sys, "stdout"),
            contextlib.redirect_stderr(stderr),
            patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
            patch.object(summarize, "query", return_value=[]),
        ):
            with self.assertRaises(SystemExit) as exit_result:
                summarize.main()
        self.assertEqual(exit_result.exception.code, 2)
        self.assertIn("--worst must be nonnegative", stderr.getvalue())
        find_shell.assert_not_called()

    def test_zero_max_over_allows_no_over_budget_frames(self):
        argv = ["summarize.py", __file__, "--frame", "frame", "--max-over", "0"]
        for over in (0, 1):
            with self.subTest(over=over):
                duration = "20000000" if over else "1000000"
                frames = [dict(n="1", over=str(over), p50=duration, p99=duration, longest=duration)]
                with (
                    patch.object(sys, "argv", argv),
                    patch.object(sys, "stdout"),
                    patch.object(summarize, "find_shell", return_value="fake-shell"),
                    patch.object(summarize, "query", side_effect=[[], [], frames, []]),
                ):
                    self.assertEqual(summarize.main(), over)

    def test_rejects_nonfinite_frame_budget_before_opening_trace(self):
        for budget in ("nan", "inf", "-inf", "1e308"):
            with self.subTest(budget=budget):
                argv = ["summarize.py", __file__, "--frame", "frame", f"--budget-ms={budget}"]
                stderr = io.StringIO()
                with (
                    patch.object(sys, "argv", argv),
                    patch.object(sys, "stdout"),
                    contextlib.redirect_stderr(stderr),
                    patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                    patch.object(summarize, "query", return_value=[]),
                ):
                    with self.assertRaises(SystemExit) as exit_result:
                        summarize.main()
                self.assertEqual(exit_result.exception.code, 2)
                self.assertIn("--budget-ms must be finite when converted to nanoseconds", stderr.getvalue())
                find_shell.assert_not_called()

    def test_rejects_nonfinite_tolerance_in_baseline_check(self):
        with tempfile.TemporaryDirectory() as folder:
            baseline = Path(folder) / "baseline.json"
            baseline.write_text(
                json.dumps({"slices": {"game/update": {"count": 5, "median_ms": 1}}}),
                encoding="utf-8",
            )
            slices = [dict(
                category="game", name="update", n="5", total="10000000",
                p50="2000000", p95="2000000", longest="2000000",
            )]
            for tolerance in ("nan", "inf", "-inf"):
                with self.subTest(tolerance=tolerance):
                    argv = ["summarize.py", __file__, "--baseline", str(baseline), f"--tolerance={tolerance}"]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        patch.object(sys, "stdout"),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                        patch.object(summarize, "query", side_effect=[slices, []]),
                    ):
                        with self.assertRaises(SystemExit) as exit_result:
                            summarize.main()
                        self.assertEqual(exit_result.exception.code, 2)
                        self.assertIn("--tolerance must be finite", stderr.getvalue())
                        find_shell.assert_not_called()

    def test_rejects_nonpositive_frame_budget_before_opening_trace(self):
        for budget in ("0", "-1", "-16.7"):
            with self.subTest(budget=budget):
                argv = ["summarize.py", __file__, "--frame", "frame", f"--budget-ms={budget}"]
                stderr = io.StringIO()
                with (
                    patch.object(sys, "argv", argv),
                    patch.object(sys, "stdout"),
                    contextlib.redirect_stderr(stderr),
                    patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                    patch.object(summarize, "query", return_value=[]),
                ):
                    with self.assertRaises(SystemExit) as exit_result:
                        summarize.main()
                self.assertEqual(exit_result.exception.code, 2)
                self.assertIn("--budget-ms must be positive", stderr.getvalue())
                find_shell.assert_not_called()

    def test_rejects_negative_tolerance_before_opening_trace(self):
        for tolerance in ("-0.1", "-10", "-100"):
            with self.subTest(tolerance=tolerance):
                argv = ["summarize.py", __file__, f"--tolerance={tolerance}"]
                stderr = io.StringIO()
                with (
                    patch.object(sys, "argv", argv),
                    patch.object(sys, "stdout"),
                    contextlib.redirect_stderr(stderr),
                    patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                    patch.object(summarize, "query", return_value=[]),
                ):
                    with self.assertRaises(SystemExit) as exit_result:
                        summarize.main()
                self.assertEqual(exit_result.exception.code, 2)
                self.assertIn("--tolerance must be nonnegative", stderr.getvalue())
                find_shell.assert_not_called()

    def test_reports_non_utf8_baseline_as_argument_error(self):
        with tempfile.TemporaryDirectory() as folder:
            baseline = Path(folder) / "binary.perfetto-trace"
            baseline.write_bytes(b"\xff\xfe\x00\x01")
            argv = ["summarize.py", __file__, "--baseline", str(baseline)]
            stderr = io.StringIO()
            with (
                patch.object(sys, "argv", argv),
                contextlib.redirect_stderr(stderr),
                patch.object(summarize, "find_shell") as find_shell,
            ):
                with self.assertRaises(SystemExit) as result:
                    summarize.main()
            self.assertEqual(result.exception.code, 2)
            self.assertIn("--baseline could not be read", stderr.getvalue())
            find_shell.assert_not_called()

    def test_rejects_malformed_baseline_metrics_before_opening_trace(self):
        invalid_payloads = [
            ("non_object_frames", '{"frames": [], "slices": {}}'),
            ("missing_frame_p99", '{"frames": {"median_ms": 1.0}, "slices": {}}'),
            ("nonfinite_frame_median", '{"frames": {"median_ms": NaN, "p99_ms": 1.0}, "slices": {}}'),
            ("bool_frame_median", '{"frames": {"median_ms": true, "p99_ms": 1.0}, "slices": {}}'),
            ("negative_frame_p99", '{"frames": {"median_ms": 1.0, "p99_ms": -0.5}, "slices": {}}'),
            ("non_object_slice", '{"slices": {"game/update": "bad"}}'),
            ("missing_slice_median", '{"slices": {"game/update": {"count": 5}}}'),
            ("bool_slice_count", '{"slices": {"game/update": {"count": true, "median_ms": 1.0}}}'),
            ("negative_slice_count", '{"slices": {"game/update": {"count": -1, "median_ms": 1.0}}}'),
            ("nonfinite_slice_median", '{"slices": {"game/update": {"count": 5, "median_ms": Infinity}}}'),
            ("negative_slice_median", '{"slices": {"game/update": {"count": 5, "median_ms": -1.0}}}'),
            ("out_of_range_frame_median", json.dumps({
                "frames": {"median_ms": 10**309, "p99_ms": 1}, "slices": {},
            })),
            ("out_of_range_slice_median", json.dumps({
                "slices": {"game/update": {"count": 5, "median_ms": 10**309}},
            })),
        ]
        with tempfile.TemporaryDirectory() as folder:
            baseline = Path(folder) / "baseline.json"
            for label, raw in invalid_payloads:
                with self.subTest(label=label):
                    baseline.write_text(raw, encoding="utf-8")
                    argv = ["summarize.py", __file__, "--baseline", str(baseline)]
                    stderr = io.StringIO()
                    with (
                        patch.object(sys, "argv", argv),
                        patch.object(sys, "stdout"),
                        contextlib.redirect_stderr(stderr),
                        patch.object(summarize, "find_shell", return_value="fake-shell") as find_shell,
                        patch.object(summarize, "query", return_value=[]),
                    ):
                        with self.assertRaises(SystemExit) as result:
                            summarize.main()
                    self.assertEqual(result.exception.code, 2)
                    self.assertIn("--baseline", stderr.getvalue())
                    find_shell.assert_not_called()
