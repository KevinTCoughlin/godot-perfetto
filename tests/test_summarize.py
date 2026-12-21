import subprocess
import sys
import unittest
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


class FrameSummaryTest(unittest.TestCase):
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
