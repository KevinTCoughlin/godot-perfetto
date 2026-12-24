import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

from scripts import summarize


class QueryTest(unittest.TestCase):
    def test_preserves_line_endings_in_csv_fields(self):
        csv_output = 'name\r\n"load\rscene"\r\n"load\nscene"\r\n"load\r\nscene"\r\n'
        run = subprocess.run

        def fake_processor(_command, **kwargs):
            script = f"import sys; sys.stdout.buffer.write({csv_output.encode()!r})"
            return run([sys.executable, "-c", script], **kwargs)

        with patch.object(summarize.subprocess, "run", side_effect=fake_processor):
            rows = summarize.query("shell", "trace", "select name from slice")

        self.assertEqual([row["name"] for row in rows], ["load\rscene", "load\nscene", "load\r\nscene"])

    def test_dash_prefixed_trace_path_is_not_passed_as_an_option(self):
        run = subprocess.run

        def fake_processor(command, **kwargs):
            script = (
                "import getopt, os, sys; "
                "opts, args = getopt.gnu_getopt(sys.argv[1:], 'q:'); "
                "assert len(args) == 1 and not args[0].startswith('-'), f'bad args: {sys.argv[1:]}'; "
                "assert os.path.samefile(args[0], '-dash.perfetto-trace'), f'wrong trace: {args[0]}'; "
                "sys.stdout.write('ok\\n1\\n')"
            )
            return run([sys.executable, "-c", script, *command[1:]], **kwargs)

        with tempfile.TemporaryDirectory() as folder:
            previous = Path.cwd()
            try:
                os.chdir(folder)
                trace = Path("-dash.perfetto-trace")
                trace.write_bytes(b"trace")
                with patch.object(summarize.subprocess, "run", side_effect=fake_processor):
                    rows = summarize.query("shell", trace.name, "select 1")
            finally:
                os.chdir(previous)

        self.assertEqual(rows, [{"ok": "1"}])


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
