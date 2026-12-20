# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

import contextlib
import io
import sys
import unittest
from unittest.mock import patch

from scripts import summarize


class SummarizeArgsTest(unittest.TestCase):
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
