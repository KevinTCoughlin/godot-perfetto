import os
import sqlite3
import subprocess
import sys
import unittest
from contextlib import closing
from unittest.mock import patch

from scripts import summarize


class QueryTest(unittest.TestCase):
    def test_passes_dash_prefixed_trace_as_a_filename(self):
        output = subprocess.CompletedProcess(["shell"], 0, stdout=b"name\n", stderr=b"")
        with patch.object(summarize.subprocess, "run", return_value=output) as run:
            summarize.query("shell", "-capture.pftrace", "select name from slice")

        command = run.call_args.args[0]
        self.assertEqual(command[-1], os.path.join(".", "-capture.pftrace"))

    def test_reports_processor_launch_error(self):
        failure = OSError("Exec format error")
        with patch.object(summarize.subprocess, "run", side_effect=failure):
            with self.assertRaises(SystemExit) as result:
                summarize.query("local-shell", "trace", "select name from slice")

        self.assertEqual(
            str(result.exception),
            "Could not run trace_processor_shell 'local-shell': Exec format error",
        )

    def test_reports_processor_failure_with_non_utf8_stderr(self):
        failure = subprocess.CompletedProcess(["shell"], 1, stderr=b"cannot open caf\xe9\n")
        with patch.object(summarize.subprocess, "run", return_value=failure):
            with self.assertRaises(SystemExit) as result:
                summarize.query("shell", "trace", "select name from slice")

        self.assertEqual(str(result.exception), "trace_processor_shell failed:\ncannot open caf\ufffd")

    def test_replaces_non_utf8_bytes_in_stdout(self):
        output = subprocess.CompletedProcess(["shell"], 0, stdout=b"name\r\ncaf\xe9\r\n", stderr=b"")
        with patch.object(summarize.subprocess, "run", return_value=output):
            rows = summarize.query("shell", "trace", "select name from slice")

        self.assertEqual([row["name"] for row in rows], ["caf\ufffd"])

    def test_preserves_line_endings_in_csv_fields(self):
        csv_output = 'name\r\n"load\rscene"\r\n"load\nscene"\r\n"load\r\nscene"\r\n'
        run = subprocess.run

        def fake_processor(_command, **kwargs):
            script = f"import sys; sys.stdout.buffer.write({csv_output.encode()!r})"
            return run([sys.executable, "-c", script], **kwargs)

        with patch.object(summarize.subprocess, "run", side_effect=fake_processor):
            rows = summarize.query("shell", "trace", "select name from slice")

        self.assertEqual([row["name"] for row in rows], ["load\rscene", "load\nscene", "load\r\nscene"])


class CounterSummaryTest(unittest.TestCase):
    def test_same_name_with_different_units_keeps_separate_ranges(self):
        with closing(sqlite3.connect(":memory:")) as db:
            db.row_factory = sqlite3.Row
            db.executescript("""
                create table counter_track(id integer, name text, unit text, type text);
                create table counter(track_id integer, value real);
                insert into counter_track values
                    (1, 'latency', 'ms', 'process_counter_track_event'),
                    (2, 'latency', 'ns', 'process_counter_track_event');
                insert into counter values (1, 2), (1, 4), (2, 1000);
            """)

            def query(_shell, _trace, sql):
                if "from counter c" not in sql:
                    return []
                return [{key: str(value) for key, value in dict(row).items()} for row in db.execute(sql)]

            with (
                patch("sys.argv", ["summarize.py", __file__]),
                patch("sys.stdout"),
                patch.object(summarize, "find_shell", return_value="shell"),
                patch.object(summarize, "query", side_effect=query),
                patch.object(summarize, "table") as table,
            ):
                self.assertEqual(summarize.main(), 0)

        table.assert_called_once_with(
            ["name", "unit", "samples", "min", "mean", "max"],
            [["latency", "ms", "2", "2", "3", "4"], ["latency", "ns", "1", "1000", "1000", "1000"]],
            left=2,
        )


class FrameSummaryTest(unittest.TestCase):
    def test_frame_exactly_at_decimal_budget_is_allowed(self):
        argv = ["summarize.py", __file__, "--frame", "frame", "--budget-ms", "16.06", "--max-over", "0"]
        with closing(sqlite3.connect(":memory:")) as db:
            db.row_factory = sqlite3.Row
            db.execute("create table slice(category text, name text, dur integer)")
            db.execute("insert into slice values ('game', 'frame', 16060000)")
            db.create_function("percentile", 2, lambda duration, percent: duration)

            def query(_shell, _trace, sql):
                if "as over" not in sql:
                    return []
                return [{key: str(value) for key, value in dict(row).items()} for row in db.execute(sql)]

            with (
                patch("sys.argv", argv),
                patch("sys.stdout"),
                patch.object(summarize, "find_shell", return_value="shell"),
                patch.object(summarize, "query", side_effect=query),
            ):
                self.assertEqual(summarize.main(), 0)

    def test_zero_worst_skips_breakdown_but_still_checks_frame_budget(self):
        argv = ["summarize.py", __file__, "--frame", "frame", "--worst", "0", "--max-over", "0"]
        frames = [dict(n="1", over="1", p50="20000000", p99="20000000", longest="20000000")]
        with (
            patch("sys.argv", argv),
            patch("sys.stdout"),
            patch.object(summarize, "find_shell", return_value="shell"),
            patch.object(summarize, "query", side_effect=[[], [], frames, []]) as query,
        ):
            self.assertEqual(summarize.main(), 1)
        self.assertEqual(query.call_count, 3)

    def test_literal_null_child_name(self):
        frames = [dict(n="1", over="0", p50="2000000", p99="2000000", longest="2000000")]
        children = [dict(id="1", at="0", dur="2000000", child="[NULL]", child_total="1000000", child_n="1")]
        with (
            patch("sys.argv", ["summarize.py", __file__, "--frame", "frame"]),
            patch.object(summarize, "find_shell", return_value="shell"),
            patch.object(summarize, "query", side_effect=[[], [], frames, children]),
            patch("builtins.print") as output,
        ):
            self.assertEqual(summarize.main(), 0)
            output.assert_called_with("  2.000 ms at 0.000 s: [NULL] 1.000")
