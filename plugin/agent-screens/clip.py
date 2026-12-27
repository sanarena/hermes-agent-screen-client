"""Based on Armin’s screen-clipboard 1.1.0 (MIT). Bind each action to the
specific profile, display and current Hermes viewer, including after waits.
"""
from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path

MAX_BYTES = 256 * 1024            # Xvnc -MaxCutText and the bridge's cut-text cap: same bound
# Focused apps where Ctrl+C would interrupt and Ctrl+V types a control character: they copy/paste with Shift added.
TERMINALS = ("terminal", "xterm", "konsole", "kitty", "alacritty", "tilix", "terminator", "urxvt", "wezterm", "foot",
             "st-256color")


def _root() -> Path:
    from hermes_constants import get_default_hermes_root
    return Path(get_default_hermes_root())


def _live_sockets() -> set:
    """rfb.sock paths of the Xvnc processes running now. The display files in the screen folders go stale (several
    profiles' folders name the same number), so a folder counts only while its own Xvnc runs."""
    live = set()
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            if Path(f"/proc/{pid}/comm").read_bytes().strip() != b"Xvnc":
                continue
            args = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            if args and args[0].endswith(b"Xvnc"):
                path = Path(args[args.index(b"-rfbunixpath") + 1].decode())
                if args[1].decode() == ":" + _display_of(path.parent):
                    live.add(str(path))
        except (OSError, ValueError, IndexError):
            continue
    return live


def screens(root=None, live=None) -> list[tuple[str, Path]]:
    """(name, bot-desktop dir) of every screen that is running: the default profile's and each profile's own."""
    root = Path(root) if root else _root()
    live = _live_sockets() if live is None else live
    candidates = [("default", root / "bot-desktop")]
    profiles = root / "profiles"
    if profiles.is_dir():
        candidates += [(p.name, p / "bot-desktop") for p in sorted(profiles.iterdir()) if p.is_dir()]
    return [(name, d) for name, d in candidates
            if (d / "display").is_file() and (d / "Xauthority").is_file() and str(d / "rfb.sock") in live]


def _display_of(d: Path) -> str:
    try:
        return (d / "display").read_text().strip().lstrip(":")
    except OSError:
        return ""


def _env(d: Path) -> dict:
    display = (d / "display").read_text().strip().lstrip(":")
    if not display.isdigit():
        raise RuntimeError(f"screen display number unreadable: {display!r}")
    return {**os.environ, "DISPLAY": f":{display}", "XAUTHORITY": str(d / "Xauthority")}


def _run(args, env, **kw):
    return subprocess.run(args, env=env, timeout=5, **kw)


def _in_terminal(env) -> bool:
    for cmd in ("getwindowfocus", "getactivewindow"):
        wid = _run(["xdotool", cmd], env, capture_output=True, text=True).stdout.strip()
        if not wid.isdigit():
            continue
        out = _run(["xprop", "-id", wid, "WM_CLASS"], env, capture_output=True, text=True).stdout
        if "=" in out:
            return any(term in out.split("=", 1)[1].lower() for term in TERMINALS)
    raise ValueError("Click the destination window in the screen first.")


def _need_screen(root, target):
    profile, display, viewer = target
    base = Path(root) if root else _root()
    if not profile or profile in (".","..") or "/" in profile or not display.isdigit():
        raise PermissionError("Invalid screen")
    home = base if profile=="default" else base/"profiles"/profile
    directory = home/"bot-desktop"
    if directory.is_symlink() or home.is_symlink():
        raise PermissionError("Invalid screen")
    # Validate the target's live socket without scanning every process on each key.
    if _display_of(directory)==display and (directory/"rfb.sock").is_socket() and (directory/"Xauthority").is_file():
        name=profile
        lease = json.loads((directory / "lease.json").read_text())
        if viewer and lease.get("holder") == "human" and lease.get("viewer_id") == viewer:
            return name, directory
    raise PermissionError("Viewer does not control this screen.")


def paste(text: str, target, root=None) -> dict:
    """Put ``text`` on the held screen's clipboard and press its paste key there."""
    if not isinstance(text, str) or not text:
        raise ValueError("Nothing to paste: your clipboard has no text.")
    if len(text.encode("utf-8")) > MAX_BYTES:
        raise ValueError("Text too long for the screen (at most 256 KB).")
    name, d = _need_screen(root, target)
    env = _env(d)
    # xsel reads all of stdin, then a forked child owns the clipboard until something else takes it; setsid keeps that
    # child alive after this request ends.
    _run(["setsid", "xsel", "--input", "--clipboard"], env, input=text.encode("utf-8"),
         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    _need_screen(root, target)
    # xsel forks before the child owns the selection. Wait for the exact bytes,
    # particularly on busy desktops, instead of pasting the previous clipboard.
    for delay in (.04,.08,.16,.32,.5):
        time.sleep(delay)
        if _run(["xsel","--output","--clipboard"],env,capture_output=True).stdout == text.encode("utf-8"):
            break
    else:
        raise ValueError("Screen clipboard did not update. Retry paste.")
    _need_screen(root, target)
    key = "ctrl+shift+v" if _in_terminal(env) else "ctrl+v"
    _need_screen(root, target)
    _run(["xdotool", "key", "--clearmodifiers", key], env, check=True)
    return {"screen": name, "chars": len(text), "pressed": key}


def copy(target, root=None) -> dict:
    """Press the held screen's copy key, then return its clipboard text."""
    name, d = _need_screen(root, target)
    env = _env(d)
    _need_screen(root, target)
    key = "ctrl+shift+c" if _in_terminal(env) else "ctrl+c"
    # Do not return old text if the target has no selection.
    _run(["xsel", "--clear", "--clipboard"], env, check=True, capture_output=True)
    _need_screen(root, target)
    _run(["xdotool", "key", "--clearmodifiers", key], env, check=True)
    for delay in (.06, .12, .24, .4):
        time.sleep(delay)
        _need_screen(root, target)
        out = _run(["xsel", "--output", "--clipboard"], env, capture_output=True)
        if out.stdout:
            break
    _need_screen(root, target)
    text = out.stdout.decode("utf-8", "replace")
    if len(text.encode("utf-8")) > MAX_BYTES:
        text = text.encode("utf-8")[:MAX_BYTES].decode("utf-8", "ignore")
    return {"screen": name, "text": text, "pressed": key}


MEDIA = str(Path(__file__).with_name("media.py"))
MAX_MEDIA = 24 * 1024 * 1024


def _gtk_env(directory):
    env = _env(directory)
    env.update(GDK_BACKEND="x11", NO_AT_BRIDGE="1", GTK_USE_PORTAL="0")
    return env


def paste_media(data, target, root=None):
    import select
    if not 0 < len(data) <= MAX_MEDIA:
        raise ValueError("Choose one image, video or audio file up to 24 MB.")
    name, directory = _need_screen(root, target)
    env = _gtk_env(directory)
    if _in_terminal(env):
        raise ValueError("Choose a media-capable app or file manager.")
    # X11 requires the owner to keep serving clipboard requests after paste.
    owner = subprocess.Popen(["/usr/bin/python3", "-I", MEDIA, "offer"], env=env,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        owner.stdin.write(data)
        owner.stdin.close()
        if not select.select([owner.stdout], [], [], 6)[0] or owner.stdout.readline() != b"ready\n":
            raise ValueError("Unsupported media or unavailable X clipboard.")
        owner.stdout.close()
        _need_screen(root, target)
        _run(["xdotool", "key", "--clearmodifiers", "ctrl+v"], env, check=True)
    except Exception:
        if owner.poll() is None: owner.terminate()
        owner.wait(timeout=2)
        raise
    import threading
    threading.Thread(target=owner.wait, daemon=True).start()
    return {"screen":name, "bytes":len(data)}


def copy_any(target, root=None):
    name, directory = _need_screen(root, target)
    env = _gtk_env(directory)
    key = "ctrl+shift+c" if _in_terminal(env) else "ctrl+c"
    _need_screen(root, target)
    _run(["xsel", "--clear", "--clipboard"], env, check=True, capture_output=True)
    _run(["xdotool", "key", "--clearmodifiers", key], env, check=True)
    for delay in (.05,.12,.3):
        time.sleep(delay)
        out=_run(["/usr/bin/python3", "-I", MEDIA, "read"],env,capture_output=True)
        _need_screen(root, target)
        if out.returncode==4:raise ValueError("Selection exceeds 24 MB of media or 256 KB of text.")
        if out.returncode==0 and out.stdout:
            kind,data=out.stdout.split(b"\n",1)
            return name,kind.decode("ascii"),data
    raise ValueError("Select text or a supported image, video or audio file first.")
