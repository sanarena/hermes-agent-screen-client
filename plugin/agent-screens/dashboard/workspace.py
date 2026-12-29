"""Operations restricted to the human viewer of a single live desktop."""

import base64
import hashlib
import json
import os
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from fastapi import HTTPException
from pydantic import Field

LIMIT = 512 * 1024 * 1024
CHUNK = 512 * 1024
transfers = {}
returns = {}
guard = threading.RLock()


def attention(live):
    """Only share profile names. Never return chat bodies or approval contents."""
    waiting = set()
    for name, directory in live:
        folder = directory.parent / ".screen-attention"
        try:
            if folder.is_symlink() or not folder.is_dir():
                continue
            for marker in folder.iterdir():
                if (
                    len(marker.name) != 32
                    or any(ch not in "abcdef0123456789" for ch in marker.name)
                    or marker.is_symlink()
                ):
                    continue
                if time.time() - marker.stat().st_mtime > 3600:
                    marker.unlink(missing_ok=True)
                else:
                    waiting.add(name)
        except OSError:
            continue
    server = sys.modules.get("tui_gateway.server")
    requests = sys.modules.get("tui_gateway.server_requests")
    if not server or not requests or not hasattr(server, "_sessions"):
        return sorted(waiting)
    try:
        with server._sessions_lock:
            rows = [(sid, s.get("profile_home")) for sid, s in server._sessions.items()]
        for sid, home in rows:
            if requests.pending_kind(sid):
                waiting.add(
                    (server.profile_name_for_home(home) if home else None)
                    or server._current_profile_name()
                )
        return sorted(waiting)
    except (AttributeError, TypeError, ValueError):
        return sorted(waiting)


def safe(name):
    parts = name.split("/")
    if (
        len(parts) > 32
        or len(name.encode()) > 2048
        or any(
            not p
            or p.startswith(".")
            or len(p.encode()) > 255
            or any(ord(c) < 32 or c in ":\\" for c in p)
            for p in parts
        )
    ):
        raise ValueError("Unsafe filename")
    return name


def paths(root, profile):
    # Keep existing Inbox and Outbox folders in place on upgraded hosts.
    name = safe(profile)
    downloads = root / "Downloads"
    folder = "ScreenRobin"
    if not (downloads / folder / name).exists() and (
        downloads / "Hermes Screens" / name
    ).exists():
        folder = "Hermes Screens"
    for part in ("Downloads", folder, name):
        root = root / part
        root.mkdir(exist_ok=True, mode=0o700)
        if root.is_symlink() or not root.is_dir():
            raise ValueError("Folder unavailable")
    for part in ["Outbox", "Inbox"]:
        d = root / part
        d.mkdir(exist_ok=True, mode=0o700)
        if d.is_symlink() or not d.is_dir():
            raise ValueError("Folder unavailable")
    return root


def files(root):
    entries = []
    total = 0

    def visit(folder):
        nonlocal total
        for p in folder.iterdir():
            if p.name.startswith(".") or p.is_symlink():
                continue
            if len(entries) >= 1024:
                raise ValueError("Too many files")
            name = safe(p.relative_to(root).as_posix())
            if p.is_dir():
                entries.append({"name": name, "size": -1})
                visit(p)
            elif p.is_file():
                size = p.stat().st_size
                total += size
                if total > LIMIT:
                    raise ValueError("Too large")
                entries.append({"name": name, "size": size})

    visit(root)
    return entries


def remove(key):
    task = transfers.pop(key, None)
    if task and task["send"]:
        shutil.rmtree(task["root"], ignore_errors=True)


def expire(key):
    with guard:
        task = transfers.get(key)
        if not task:
            return
        if task["until"] <= time.monotonic():
            remove(key)
        else:
            schedule(key)


def schedule(key):
    timer = threading.Timer(125, expire, args=(key,))
    timer.daemon = True
    timer.start()


def getchunk(root, entry, start):
    flags = os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open(root, flags | os.O_DIRECTORY)
    try:
        parts = entry["name"].split("/")
        for part in parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        with os.fdopen(os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=fd), "rb") as f:
            st = os.fstat(f.fileno())
            if (
                not stat.S_ISREG(st.st_mode)
                or st.st_size != entry["size"]
                or st.st_nlink != 1
            ):
                raise ValueError("File changed")
            f.seek(start)
            return f.read(CHUNK)
    finally:
        os.close(fd)


def exchange(body, identity, base):
    op = body.op
    if op in ("send", "receive"):
        if len(transfers) >= 12:
            raise HTTPException(429, "Too many transfers")
        sending = op == "send"
        entries = body.entries if sending else files(base / "Outbox")
        if not entries:
            return {"entries": []}
        names = set()
        total = 0
        for e in entries:
            if (
                set(e) != {"name", "size"}
                or not isinstance(e["name"], str)
                or type(e["size"]) != int
                or e["size"] < -1
            ):
                raise ValueError()
            name = safe(e["name"])
            if name in names:
                raise ValueError()
            names.add(name)
            total += max(0, e["size"])
        if total > LIMIT:
            raise ValueError()
        token = secrets.token_urlsafe(24)
        root = (
            Path(tempfile.mkdtemp(dir=base / "Inbox", prefix=".part-"))
            if sending
            else base / "Outbox"
        )
        transfers[token] = {
            "identity": identity,
            "send": sending,
            "root": root,
            "entries": entries,
            "offsets": {},
            "until": time.monotonic() + 120,
        }
        schedule(token)
        return {"token": token, "entries": entries}
    task = transfers.get(body.token)
    if not task or task["identity"] != identity or task["until"] < time.monotonic():
        raise PermissionError()
    task["until"] = time.monotonic() + 120
    if op == "cancel":
        remove(body.token)
        return {}
    root = task["root"]
    if root.is_symlink():
        raise ValueError()
    if op == "finish":
        if task["send"]:
            for index, e in enumerate(task["entries"]):
                if e["size"] > 0 and task["offsets"].get(index) != e["size"]:
                    raise ValueError()
                f = root / e["name"]
                if f.resolve() != f:
                    raise ValueError()
                f.parent.mkdir(parents=True, exist_ok=True)
                if e["size"] == -1:
                    f.mkdir(exist_ok=True)
                if e["size"] == 0:
                    f.touch(exist_ok=False)
            root.rename(
                base
                / "Inbox"
                / (
                    "Transfer "
                    + time.strftime("%Y%m%d-%H%M%S")
                    + "-"
                    + secrets.token_hex(4)
                )
            )
        del transfers[body.token]
        return {}
    if body.index >= len(task["entries"]):
        raise ValueError()
    entry = task["entries"][body.index]
    if body.offset >= entry["size"]:
        raise ValueError()
    if op == "read" and not task["send"]:
        data = getchunk(root, entry, body.offset)
        if not data:
            raise ValueError()
        return {"data": base64.b64encode(data).decode("ascii")}
    if op != "write" or not task["send"]:
        raise ValueError()
    chunk = base64.b64decode(body.data, validate=True)
    if not 0 < len(chunk) <= min(CHUNK, entry["size"] - body.offset):
        raise ValueError()
    pos = task["offsets"].get(body.index, 0)
    if pos != body.offset:
        raise ValueError()
    path = root / entry["name"]
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.resolve() != path:
        raise ValueError()
    flags = (
        os.O_WRONLY
        | os.O_NOFOLLOW
        | os.O_NONBLOCK
        | (os.O_APPEND if pos else os.O_CREAT | os.O_EXCL)
    )
    with os.fdopen(os.open(path, flags, 0o600), "ab") as f:
        st = os.fstat(f.fileno())
        if not stat.S_ISREG(st.st_mode) or st.st_size != pos or st.st_nlink != 1:
            raise ValueError()
        f.write(chunk)
    task["offsets"][body.index] = pos + len(chunk)
    return {}


def mount(router, Target, clip, clipboard_lock):
    class Action(Target):
        op: str = Field(default="", max_length=16)
        epoch: int = 0
        token: str = Field(default="", max_length=64)
        entries: list[dict] = Field(default_factory=list, max_length=1024)
        index: int = Field(default=0, ge=0)
        offset: int = Field(default=0, ge=0)
        data: str = Field(default="", max_length=700000)

    def verify(body):
        target = body.profile, body.display, body.viewer_id
        _name, d = clip._need_screen(None, target)
        lease = json.loads((d / "lease.json").read_text())
        if lease.get("holder") != "human" or lease.get("viewer_id") != body.viewer_id:
            raise PermissionError()
        return target, d, lease["epoch"]

    @router.post("/away")
    def away(body: Action):
        from bots.desktop import lease

        try:
            with guard:
                target, d, epoch = verify(body)
                if epoch != body.epoch:
                    raise PermissionError()
                current = lease.release(
                    body.viewer_id, profile_key=str(d.parent), epoch=epoch
                )
                if current.holder == lease.AGENT and current.epoch == epoch + 1:
                    returns[target[:2]] = (
                        hashlib.sha256(body.viewer_id.encode()).digest(),
                        d,
                        current.epoch,
                        (d / "rfb.sock").stat().st_ino,
                        time.monotonic(),
                    )
                return {"lease": lease.public_view(current)}
        except (OSError, ValueError, PermissionError, KeyError):
            raise HTTPException(409, "Control changed")

    @router.post("/resume")
    def resume(body: Action):
        from bots.desktop import lease

        try:
            with guard:
                key = body.profile, body.display
                hashed, d, epoch, inode, stamp = returns[key]
                if (
                    not secrets.compare_digest(
                        hashed, hashlib.sha256(body.viewer_id.encode()).digest()
                    )
                    or epoch != body.epoch
                    or time.monotonic() - stamp > 86400
                    or d.is_symlink()
                    or d.parent.is_symlink()
                    or (d / "rfb.sock").stat().st_ino != inode
                    or clip._display_of(d) != body.display
                ):
                    raise PermissionError()
                del returns[key]

                # Hermes' normal acquire is last-writer-wins. Check inside the
                # same lock as its transition to avoid evicting another viewer.
                def acquire_if_unchanged(current):
                    if current.holder != lease.AGENT or current.epoch != epoch:
                        return False
                    current.holder = lease.HUMAN
                    current.viewer_id = body.viewer_id
                    current.since = time.time()
                    current.reason = ""
                    return True

                current = lease._transition(str(d.parent), acquire_if_unchanged)
                return {"lease": lease.public_view(current)}
        except (OSError, ValueError, PermissionError, KeyError):
            raise HTTPException(409, "Control changed")

    @router.post("/workspace")
    def workspace(body: Action):
        try:
            target, d, epoch = verify(body)
            if body.op in ("clipboard", "publish"):
                with clipboard_lock:
                    env = clip._env(d)
                    if body.op == "publish":
                        data = body.data.encode()
                        if not data or len(data) > 262144:
                            raise ValueError()
                        verify(body)
                        subprocess.run(
                            ["setsid", "xsel", "--input", "--clipboard"],
                            input=data,
                            env=env,
                            check=True,
                            timeout=3,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL,
                        )
                    else:
                        data = subprocess.run(
                            ["xsel", "--output", "--clipboard"],
                            env=env,
                            capture_output=True,
                            timeout=3,
                        ).stdout
                        if len(data) > 262144:
                            data = b""
                    if verify(body)[2] != epoch:
                        raise PermissionError()
                    tag = hashlib.sha256(data).hexdigest()
                    return {
                        "tag": tag,
                        "text": data.decode("utf-8", "replace")
                        if body.op == "clipboard" and body.token and tag != body.token
                        else "",
                    }
            with guard:
                base = paths(Path.home(), body.profile)
                if body.op == "folder":
                    subprocess.Popen(
                        ["xdg-open", str(base / "Outbox")],
                        env=clip._env(d),
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    return {}
                answer = exchange(body, (*target, epoch), base)
                if verify(body)[2] != epoch:
                    raise PermissionError()
                return answer
        except PermissionError:
            raise HTTPException(409, "Screen control changed")
        except (ValueError, KeyError, OSError, subprocess.SubprocessError):
            raise HTTPException(400, "Transfer unavailable")
