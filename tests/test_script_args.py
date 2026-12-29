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
BUILD_SCRIPT = REPO_ROOT / "scripts" / "build.sh"
FUZZ_SCRIPT = REPO_ROOT / "scripts" / "fuzz.sh"
PACKAGE_SCRIPT = REPO_ROOT / "scripts" / "package.sh"
BASH = "/bin/bash" if os.path.exists("/bin/bash") else (shutil.which("bash") or "bash")


class ScriptOptionArgsTest(unittest.TestCase):
    def test_build_sh_rejects_missing_option_arguments(self) -> None:
        for flag in ("-t", "--target", "-j", "--jobs", "--godot-cpp", "--sdk"):
            with self.subTest(flag=flag):
                result = subprocess.run(
                    [BASH, str(BUILD_SCRIPT), flag],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(f"Missing argument for {flag}.", result.stderr)
                self.assertNotIn("unbound variable", result.stderr)

    def test_build_sh_reports_missing_android_ndk_directory(self) -> None:
        with tempfile.TemporaryDirectory() as sdk:
            env = dict(os.environ, ANDROID_HOME=sdk, ANDROID_NDK_HOME="")
            result = subprocess.run(
                [BASH, str(BUILD_SCRIPT), "--android"],
                capture_output=True,
                text=True,
                env=env,
            )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("No Android NDK found. Set ANDROID_NDK_HOME.", result.stderr)

    def test_fuzz_sh_rejects_missing_sdk_argument(self) -> None:
        result = subprocess.run(
            [BASH, str(FUZZ_SCRIPT), "--sdk"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("Missing argument for --sdk.", result.stderr)
        self.assertNotIn("unbound variable", result.stderr)

    def test_package_sh_rejects_unknown_or_extra_arguments(self) -> None:
        for args, expected in (
            (("1.0.0", "--reqiure-all"), "Unexpected argument: --reqiure-all"),
            (("1.0.0", "--bogus"), "Unexpected argument: --bogus"),
            (("1.0.0", ""), "Unexpected argument: "),
            (("1.0.0", "--require-all", "extra"), "Unexpected argument: extra"),
        ):
            with self.subTest(args=args):
                result = subprocess.run(
                    [BASH, str(PACKAGE_SCRIPT), *args],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(expected, result.stderr)
                self.assertNotIn("Not built:", result.stderr)
                self.assertNotIn("No libraries", result.stderr)


if __name__ == "__main__":
    unittest.main()
