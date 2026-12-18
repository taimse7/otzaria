"""Regression checks for the local no-build gate; no SDK required."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import external_reader_preflight as preflight


class ChangedDartTests(unittest.TestCase):
    def test_includes_staged_unstaged_untracked_and_ignores_deleted(self):
        with tempfile.TemporaryDirectory() as root:
            previous = Path.cwd()
            try:
                os.chdir(root)
                preflight.git("init", "-q")
                for name in ("staged.dart", "unstaged.dart", "deleted.dart"):
                    Path(name).write_text("old")
                preflight.git("add", ".")
                base = preflight.git("write-tree").decode().strip()
                Path("staged.dart").write_text("new")
                preflight.git("add", "staged.dart")
                Path("unstaged.dart").write_text("new")
                Path("deleted.dart").unlink()
                Path("new file.dart").write_text("new")
                Path("ignored.txt").write_text("not Dart")
                self.assertEqual(preflight.changed_dart(base),
                                 ["new file.dart", "staged.dart", "unstaged.dart"])
            finally:
                os.chdir(previous)

    def test_missing_sdk_blocks_before_analyzer_or_tests(self):
        with tempfile.TemporaryDirectory() as root:
            previous = Path.cwd()
            try:
                os.chdir(root)
                preflight.git("init", "-q")
                Path("book.dart").write_text("old")
                preflight.git("add", ".")
                base = preflight.git("write-tree").decode().strip()
                Path("book.dart").write_text("new")
                with patch.object(sys, "argv", [
                    "preflight", "--base", base, "--flutter-sdk", "missing",
                    "--flutter-version", "3.50.1",
                ]), patch.object(preflight, "run", wraps=preflight.run) as run:
                    self.assertEqual(preflight.main(), 1)
                    run.assert_called_once_with(["git", "diff", "--check", base, "--"])
            finally:
                os.chdir(previous)

    def test_syntax_failure_stops_before_analyzer_or_tests(self):
        with tempfile.TemporaryDirectory() as root:
            previous = Path.cwd()
            try:
                os.chdir(root)
                sdk = Path("sdk/bin")
                sdk.mkdir(parents=True)
                suffix = ".bat" if sys.platform == "win32" else ""
                for tool in ("flutter", "dart"):
                    (sdk / f"{tool}{suffix}").touch()
                Path(".dart_tool").mkdir()
                Path(".dart_tool/package_config.json").touch()
                Path("test").mkdir()
                Path("test/book_test.dart").write_text("candidate")
                base = "a" * 40
                failed_command = subprocess.CalledProcessError(65, "dart format")
                with patch.object(sys, "argv", [
                    "preflight", "--base", base, "--flutter-sdk", "sdk",
                    "--flutter-version", "3.50.1",
                ]), patch.object(preflight, "git", side_effect=[
                    str(Path.cwd()).encode(), base.encode(),
                ]), patch.object(preflight, "changed_dart", return_value=["test/book_test.dart"]), \
                     patch.object(preflight.subprocess, "check_output",
                                  return_value=b'{"frameworkVersion":"3.50.1"}'), \
                     patch.object(preflight, "run", side_effect=[None, failed_command]) as run:
                    self.assertEqual(preflight.main(), 1)
                    self.assertEqual(run.call_count, 2)
                    self.assertEqual(run.call_args.args[0][1:],
                                     ["format", "--output=none", "./test/book_test.dart"])
            finally:
                os.chdir(previous)

    def test_failed_command_is_not_treated_as_success(self):
        with self.assertRaises(subprocess.CalledProcessError):
            preflight.run([sys.executable, "-c", "raise SystemExit(23)"])


if __name__ == "__main__":
    unittest.main()
