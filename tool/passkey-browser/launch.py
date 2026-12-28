"""Start Chromium for the current Hermes X11 screen. No credential handling."""

import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def listening_sockets():
    """Only live Unix stream listeners count. Never open an RFB connection."""
    listeners = set()
    with open("/proc/net/unix", errors="surrogateescape") as table:
        for line in table:
            fields = line.rstrip("\n").split(maxsplit=7)
            if (
                len(fields) == 8
                and fields[7].endswith("/bot-desktop/rfb.sock")
                and fields[4] == "0001"
                and int(fields[3], 16) & 0x10000  # SO_ACCEPTCON
            ):
                listeners.add(Path(fields[7]))
    return listeners


def screen(home, display):
    match = re.fullmatch(r":([0-9]+)(?:\.0)?", display)
    if not match:
        raise ValueError("Launch this from a Hermes agent screen.")
    root = home / ".hermes"
    desktops = [root / "bot-desktop", *(root / "profiles").glob("*/bot-desktop")]
    live = listening_sockets()
    matches = []
    for path in desktops:
        if path.is_symlink() or path.parent.is_symlink():
            continue
        try:
            if (
                path / "rfb.sock" in live
                and (path / "rfb.sock").is_socket()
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
        # A minimal XFCE session may omit Snap's bin directory from PATH.
        chrome = shutil.which("/snap/bin/chromium")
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
    env.pop("WAYLAND_DISPLAY", None)
    env.pop("CHROMIUM_FLAGS", None)
    if chrome.startswith("/snap/"):
        # snapd uses the systemd user bus to track its application scope.
        # The private XFCE bus started by Hermes has no systemd manager.
        runtime = Path("/run/user") / str(os.getuid())
        if (runtime / "bus").is_socket():
            env["XDG_RUNTIME_DIR"] = str(runtime)
            env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={runtime}/bus"
    # Always launch a fixed local page. No supplied URLs, extension installs,
    # automation ports, browser policy edits or access to personal profiles.
    command = [
        chrome,
        f"--user-data-dir={profile}",
        "--ozone-platform=x11",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-sync",
        # Snap's per-user init script can prepend a debugging port. An empty
        # value clears it for this profile. Zero would allocate a random port.
        "--remote-debugging-port=",
        "--new-window",
        page.as_uri(),
    ]
    os.execve(command[0], command, env)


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
