# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT = REPO_ROOT / "scripts" / "record_android.sh"
FAKE_ADB = REPO_ROOT / "tests" / "fake_adb.sh"


class RecordAndroidDurationTest(unittest.TestCase):
    def _run(self, work: Path, *args: str) -> tuple[subprocess.CompletedProcess[str], Path]:
        config = work / "android.pbtxt"
        out = work / "android.perfetto-trace"
        env = os.environ.copy()
        env["ADB"] = str(FAKE_ADB)
        env["FAKE_ADB_CONFIG"] = str(config)
        result = subprocess.run(
            ["/bin/bash", str(SCRIPT), "-o", str(out), *args],
            capture_output=True,
            text=True,
            env=env,
        )
        return result, config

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


if __name__ == "__main__":
    unittest.main()
