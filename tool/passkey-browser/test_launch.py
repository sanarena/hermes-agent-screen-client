"""Regression tests for the XFCE entry point. Uses only synthetic screens."""

import os
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import launch


class LauncherTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        (self.home / ".local/share/hermes-passkey-browser").mkdir(
            parents=True, mode=0o700
        )
        self.default = self.display(self.home / ".hermes", "37")
        self.other = self.display(self.home / ".hermes/profiles/work", "38")
        if sys.platform != "linux":
            listeners = patch.object(
                launch, "listening_sockets", side_effect=lambda: self.listeners
            )
            listeners.start()
            self.addCleanup(listeners.stop)
        self.listeners = {d / "rfb.sock" for d in (self.default, self.other)}

    def display(self, root, number):
        d = root / "bot-desktop"
        d.mkdir(parents=True)
        s = socket.socket(socket.AF_UNIX)
        self.addCleanup(s.close)
        s.bind(str(d / "rfb.sock"))
        s.listen(1)
        (d / "Xauthority").touch()
        (d / "display").write_text(number)
        return d

    def test_stopped_profile_does_not_shadow_running_one(self):
        stale = self.home / ".hermes/profiles/old screen/bot-desktop"
        stale.mkdir(parents=True)
        (stale / "display").write_text("37")
        (stale / "Xauthority").touch()
        with socket.socket(socket.AF_UNIX) as old:
            old.bind(str(stale / "rfb.sock"))
        self.assertTrue((stale / "rfb.sock").is_socket())
        self.assertEqual(launch.screen(self.home, ":37"), self.default)
        (stale / "display").write_text("39")
        with self.assertRaises(ValueError):
            launch.screen(self.home, ":39")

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

    @unittest.skipUnless(sys.platform == "linux", "Host installer targets Linux XFCE")
    def test_installer_uses_each_desktops_data_home(self):
        alternate = self.other / "xdg/My data"
        (self.other / "env").write_text(f"XDG_DATA_HOME={alternate}\n")
        menus = [self.default / "xdg/.local-share", alternate]
        script = Path(__file__).with_name("install.sh")
        for _ in range(2):
            subprocess.run(
                ["sh", str(script)],
                env=dict(os.environ, HOME=str(self.home)),
                check=True,
                stdout=subprocess.DEVNULL,
            )
        for folder in menus:
            shortcut = folder / "applications/hermes-passkeys.desktop"
            self.assertIn("X-Hermes-Passkeys=true", shortcut.read_text())
        self.assertFalse(
            (self.home / ".local/share/applications/hermes-passkeys.desktop").exists()
        )

    def test_snap_installed_outside_session_path(self):
        with (
            patch(
                "launch.shutil.which", side_effect=[None, None, "/snap/bin/chromium"]
            ),
            patch("launch.os.execve") as run,
        ):
            launch.launch(self.home, self.default)
            self.assertEqual(run.call_args.args[0], "/snap/bin/chromium")
            self.assertIn("/snap/chromium/common/", run.call_args.args[1][-1])

    def test_snap_keeps_agent_display_and_isolates_launch_settings(self):
        private = "unix:path=/tmp/agent-bus"
        with (
            patch.dict(
                os.environ,
                {
                    "DISPLAY": ":37",
                    "WAYLAND_DISPLAY": "wayland-0",
                    "DBUS_SESSION_BUS_ADDRESS": private,
                    "CHROMIUM_FLAGS": "unused",
                },
            ),
            patch.object(Path, "is_socket", return_value=True),
            patch("launch.shutil.which", return_value="/snap/bin/chromium"),
            patch("launch.os.execve") as run,
        ):
            launch.launch(self.home, self.default)
            _, args, env = run.call_args.args
            self.assertEqual(env["DISPLAY"], ":37")
            self.assertEqual(env["XAUTHORITY"], str(self.default / "Xauthority"))
            self.assertEqual(
                env["DBUS_SESSION_BUS_ADDRESS"],
                f"unix:path=/run/user/{os.getuid()}/bus",
            )
            self.assertNotIn("WAYLAND_DISPLAY", env)
            self.assertNotIn("CHROMIUM_FLAGS", env)
            self.assertIn("--remote-debugging-port=", args)
            self.assertIn("--ozone-platform=x11", args)
            self.assertEqual(os.environ["DBUS_SESSION_BUS_ADDRESS"], private)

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
