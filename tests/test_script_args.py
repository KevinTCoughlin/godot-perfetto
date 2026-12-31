# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_SCRIPT = REPO_ROOT / "scripts" / "build.sh"
FUZZ_SCRIPT = REPO_ROOT / "scripts" / "fuzz.sh"
INSTALL_GODOT_SCRIPT = REPO_ROOT / "scripts" / "install_godot.sh"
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

    def test_install_godot_sh_rejects_invalid_release_tags_before_curl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            marker = work / "curl-called"
            fake_curl = work / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                'touch "$CURL_MARKER"\n'
                "exit 99\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            env = dict(os.environ, PATH=f"{work}:{os.environ['PATH']}", CURL_MARKER=str(marker))
            for bad_tag in ("../../evil-rc1", "foo/bar-stable", "4.8-dev1?x=1", "4.8-dev1#frag"):
                with self.subTest(bad_tag=bad_tag):
                    marker.unlink(missing_ok=True)
                    result = subprocess.run(
                        [BASH, str(INSTALL_GODOT_SCRIPT), bad_tag, str(work / "godot"), "x86_64"],
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn(f"Unsupported release tag '{bad_tag}'.", result.stderr)
                    self.assertFalse(marker.exists(), f"curl must not run for invalid tag {bad_tag!r}")

    def test_install_godot_sh_ignores_unzip_env_and_handles_crlf_uppercase_sha512(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            archive = "Godot_v4.8-stable_linux.x86_64"
            zip_path = work / f"{archive}.zip"
            with zipfile.ZipFile(zip_path, "w") as zf:
                zf.writestr(archive, "#!/bin/sh\necho fake-godot\n")
            digest = hashlib.sha512(zip_path.read_bytes()).hexdigest().upper()
            (work / "SHA512-SUMS.txt").write_bytes(f"{digest}  *{archive}.zip\r\n".encode("ascii"))
            fake_curl = work / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'out=""\n'
                'url=""\n'
                'while [[ $# -gt 0 ]]; do\n'
                '  case "$1" in\n'
                '    --output | -o) out="$2"; shift 2 ;;\n'
                '    *) url="$1"; shift ;;\n'
                "  esac\n"
                "done\n"
                'case "$url" in\n'
                f'  *SHA512-SUMS.txt) cp "{work}/SHA512-SUMS.txt" "$out" ;;\n'
                f'  *{archive}.zip) cp "{zip_path}" "$out" ;;\n'
                '  *) echo "unexpected curl url: $url" >&2; exit 22 ;;\n'
                "esac\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            for var, val in (("UNZIP", "-Z"), ("UNZIPOPT", "-l")):
                with self.subTest(env_var=var):
                    dest = work / f"godot-{var}"
                    env = dict(os.environ, PATH=f"{work}:{os.environ['PATH']}", **{var: val})
                    result = subprocess.run(
                        [BASH, str(INSTALL_GODOT_SCRIPT), "4.8", str(dest), "x86_64"],
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertTrue(dest.is_file() and os.access(dest, os.X_OK))

    def test_install_godot_sh_rejects_malformed_sha512_entry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            archive = "Godot_v4.8-stable_linux.x86_64"
            zip_path = work / f"{archive}.zip"
            with zipfile.ZipFile(zip_path, "w") as zf:
                zf.writestr(archive, "#!/bin/sh\necho fake-godot\n")
            (work / "SHA512-SUMS.txt").write_text(f"not-a-checksum  {archive}.zip\n", encoding="ascii")
            fake_curl = work / "curl"
            fake_curl.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'out=""\n'
                'url=""\n'
                'while [[ $# -gt 0 ]]; do\n'
                '  case "$1" in\n'
                '    --output | -o) out="$2"; shift 2 ;;\n'
                '    *) url="$1"; shift ;;\n'
                "  esac\n"
                "done\n"
                'case "$url" in\n'
                f'  *SHA512-SUMS.txt) cp "{work}/SHA512-SUMS.txt" "$out" ;;\n'
                f'  *{archive}.zip) cp "{zip_path}" "$out" ;;\n'
                '  *) echo "unexpected curl url: $url" >&2; exit 22 ;;\n'
                "esac\n",
                encoding="utf-8",
            )
            fake_curl.chmod(0o755)
            env = dict(os.environ, PATH=f"{work}:{os.environ['PATH']}")
            result = subprocess.run(
                [BASH, str(INSTALL_GODOT_SCRIPT), "4.8", str(work / "godot"), "x86_64"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("no entry", result.stderr)
            self.assertFalse((work / "godot").exists())

    def test_build_sh_rejects_empty_option_values_and_empty_android_abi(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stub_cmake = Path(tmp) / "cmake"
            stub_cmake.write_text("#!/bin/sh\necho cmake-called >&2\nexit 98\n", encoding="utf-8")
            stub_cmake.chmod(0o755)
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}")
            for flag in ("-t", "--target", "-j", "--jobs", "--godot-cpp", "--sdk"):
                for bad in ("", "--werror", "-h"):
                    with self.subTest(flag=flag, bad=bad):
                        result = subprocess.run(
                            [BASH, str(BUILD_SCRIPT), flag, bad],
                            capture_output=True,
                            text=True,
                            env=env,
                        )
                        self.assertEqual(result.returncode, 2, result.stderr)
                        self.assertIn(f"Missing argument for {flag}.", result.stderr)
            result = subprocess.run(
                [BASH, str(BUILD_SCRIPT), "--android", ""],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("Unsupported Android ABI ''.", result.stderr)

    def test_fuzz_sh_rejects_empty_sdk_flag_sdk_and_extra_targets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stub_curl = Path(tmp) / "curl"
            stub_curl.write_text("#!/bin/sh\necho curl-called >&2\nexit 99\n", encoding="utf-8")
            stub_curl.chmod(0o755)
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}")
            for bad in ("", "--help", "-h"):
                with self.subTest(sdk=bad):
                    result = subprocess.run(
                        [BASH, str(FUZZ_SCRIPT), "--sdk", bad],
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("Missing argument for --sdk.", result.stderr)
            for bad_args, expected in (
                (("track_event_fuzz", "extra_target"), "Unexpected argument: extra_target"),
                (("--bogus",), "Unknown option: --bogus"),
            ):
                with self.subTest(args=bad_args):
                    result = subprocess.run(
                        [BASH, str(FUZZ_SCRIPT), *bad_args],
                        capture_output=True,
                        text=True,
                        env=env,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn(expected, result.stderr)


if __name__ == "__main__":
    unittest.main()
