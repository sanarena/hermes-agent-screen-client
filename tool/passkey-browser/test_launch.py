"""Regression tests for the XFCE entry point. Uses only synthetic screens."""

import socket
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import launch


class LauncherTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        (self.home / ".local/share/hermes-passkey-browser").mkdir(
            parents=True, mode=0o700
        )
        self.default = self.display(self.home / ".hermes", "37")
        self.other = self.display(self.home / ".hermes/profiles/work", "38")

    def display(self, root, number):
        d = root / "bot-desktop"
        d.mkdir(parents=True)
        s = socket.socket(socket.AF_UNIX)
        self.addCleanup(s.close)
        s.bind(str(d / "rfb.sock"))
        (d / "Xauthority").touch()
        (d / "display").write_text(number)
        return d

    def test_only_matching_display(self):
        self.assertEqual(launch.screen(self.home, ":37"), self.default)
        self.assertEqual(launch.screen(self.home, ":38.0"), self.other)
        for display in ["", ":0", "outside:37", ":38.1"]:
            with self.assertRaises(ValueError):
                launch.screen(self.home, display)
        (self.other / "display").write_text(":37")
        with self.assertRaises(ValueError):
            launch.screen(self.home, ":37")

    def test_refuse_linked_directory(self):
        (self.home / "unsafe").symlink_to(self.other)
        with self.assertRaises(ValueError):
            launch.private_dir(self.home, "unsafe")

    def test_profiles_are_separate_and_reusable(self):
        for exe in ["/snap/bin/chromium", "/usr/bin/chromium"]:
            with (
                patch("launch.shutil.which", return_value=exe),
                patch("launch.os.execve") as run,
            ):
                profiles = []
                for d in [self.default, self.other, self.default]:
                    launch.launch(self.home, d)
                    executable, arguments, env = run.call_args.args
                    self.assertEqual(executable, exe)
                    self.assertEqual(env["XAUTHORITY"], str(d / "Xauthority"))
                    self.assertIn("--disable-sync", arguments)
                    self.assertTrue(arguments[-1].endswith("/start.html"))
                    profile = Path(arguments[1].removeprefix("--user-data-dir="))
                    self.assertEqual(profile.stat().st_mode & 0o777, 0o700)
                    profiles.append(profile)
                self.assertEqual(profiles[0], profiles[2])
                self.assertNotEqual(profiles[0], profiles[1])


if __name__ == "__main__":
    unittest.main()
