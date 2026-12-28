"""Start Chromium for the current Hermes X11 screen. No credential handling."""

import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def screen(home, display):
    match = re.fullmatch(r":([0-9]+)(?:\.0)?", display)
    if not match:
        raise ValueError("Launch this from a Hermes agent screen.")
    root = home / ".hermes"
    desktops = [root / "bot-desktop", *(root / "profiles").glob("*/bot-desktop")]
    matches = []
    for path in desktops:
        if path.is_symlink() or path.parent.is_symlink():
            continue
        try:
            if (
                (path / "rfb.sock").is_socket()
                and (path / "Xauthority").is_file()
                and (path / "display").read_text().strip().lstrip(":") == match[1]
            ):
                matches.append(path)
        except OSError:
            continue
    if len(matches) != 1:
        raise ValueError("Open the browser on a running Hermes agent screen.")
    return matches[0]


def private_dir(parent, name):
    path = parent / name
    path.mkdir(mode=0o700, exist_ok=True)
    if (
        path.is_symlink()
        or path.stat().st_uid != os.getuid()
        or path.stat().st_mode & 0o077
    ):
        raise ValueError("The browser data directory must be private.")
    return path


def launch(home, desktop):
    chrome = shutil.which("chromium") or shutil.which("google-chrome")
    if not chrome:
        raise ValueError("Chromium or Google Chrome is required.")
    # Snap Chromium can only see selected paths, including its own common data.
    base = (
        home / "snap/chromium/common"
        if chrome.startswith("/snap/")
        else home / ".local/share"
    )
    base.mkdir(parents=True, exist_ok=True)
    data = private_dir(base, "hermes-passkey-browser")
    key = hashlib.sha256(str(desktop.parent).encode()).hexdigest()[:24]
    profile = private_dir(data, key)
    page = data / "start.html"
    source = Path(__file__).with_name("start.html")
    if source.resolve() != page.resolve():
        if page.is_symlink():
            raise ValueError("Unexpected setup page link.")

        with tempfile.NamedTemporaryFile(dir=data, delete=False) as copy:
            copy.write(source.read_bytes())
        os.replace(copy.name, page)
    env = dict(os.environ, XAUTHORITY=str(desktop / "Xauthority"))
    # Always launch a fixed local page. No supplied URLs, extension installs,
    # automation ports, browser policy edits or access to personal profiles.
    os.execve(
        chrome,
        [
            chrome,
            f"--user-data-dir={profile}",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-sync",
            "--new-window",
            page.as_uri(),
        ],
        env,
    )


if __name__ == "__main__":
    try:
        home = Path.home()
        launch(home, screen(home, os.environ.get("DISPLAY", "")))
    except (ValueError, OSError) as exc:
        print(exc, file=sys.stderr)
        if shutil.which("notify-send"):
            subprocess.run(
                ["notify-send", "Hermes Passkey Browser", str(exc)], check=False
            )
        sys.exit(1)
