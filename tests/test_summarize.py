import unittest
from unittest.mock import patch

from scripts import summarize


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
