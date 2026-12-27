"""Authenticated, demand-driven snapshots. No background workers or control leases."""
import hashlib
import os
import subprocess
import threading
import time
from collections import OrderedDict
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, HTTPException, Response
from pydantic import BaseModel, Field

router = APIRouter()
helper = Path(__file__).resolve().parents[1] / "thumbnail"
lock = threading.Lock()
cache = OrderedDict()


class Preview(BaseModel):
    profile: str = Field(min_length=1, max_length=255)
    known: Optional[str] = Field(default=None, max_length=64)
    refresh: bool = False


def target(name):
    from hermes_constants import get_default_hermes_root
    if "/" in name or name in (".", "..") or "\0" in name:
        raise HTTPException(400, "Invalid profile")
    root = Path(get_default_hermes_root())
    home = root if name == "default" else root / "profiles" / name
    d = home / "bot-desktop"
    sock = d / "rfb.sock"
    auth = d / "Xauthority"
    if home.is_symlink() or d.is_symlink() or sock.is_symlink() or auth.is_symlink():
        raise FileNotFoundError
    if not sock.is_socket() or not auth.is_file() or (d / "display").is_symlink():
        raise FileNotFoundError
    number = (d / "display").read_text().strip().lstrip(":")
    if not number.isascii() or not number.isdecimal() or len(number) > 6:
        raise FileNotFoundError
    st = sock.stat()
    return (str(sock), st.st_ino, st.st_ctime_ns, auth.stat().st_mtime_ns, number)


def capture(key):
    path, _, _, _, number = key
    # Match the listening UNIX socket. Old display files can refer to a
    # recycled display number. Never connect to a real desktop or start VNC.
    with open("/proc/net/unix", "rb") as sockets:
        if not any(row.split(maxsplit=7)[3:5] == [b"00010000", b"0001"]
                   and row.rstrip().endswith(b" " + os.fsencode(path)) for row in sockets):
            raise FileNotFoundError
    env = {"DISPLAY": ":" + number, "XAUTHORITY": str(Path(path).with_name("Xauthority")),
           "PATH": "/usr/bin:/bin", "LANG": "C"}
    proc = subprocess.run([str(helper)], env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5)
    if proc.returncode or not proc.stdout.startswith(b"\xff\xd8") or len(proc.stdout) > 262144:
        raise HTTPException(503, "Preview unavailable")
    return proc.stdout


@router.post("/image")
def preview(body: Preview):
    # Serialize capture per host. A queued request reuses the result and
    # no work runs when the library is hidden on all devices.
    if not lock.acquire(timeout=2):
        raise HTTPException(503, "Busy")
    try:
        try:
            key = target(body.profile)
            now = time.monotonic()
            old = cache.get(key)
            if old is None or now - old[0] >= (3 if body.refresh else old[1]):
                data = capture(key)
                if key != target(body.profile):
                    raise FileNotFoundError
                tag = hashlib.sha256(data).hexdigest()
                period = min(36, old[1] + 12) if old and tag == old[2] else 12
                cache[key] = (time.monotonic(), period, tag, data)
                if len(cache) > 32:
                    cache.popitem(last=False)
            cache.move_to_end(key)
            stamp, period, tag, data = cache[key]
        except (OSError, ValueError, subprocess.TimeoutExpired):
            raise HTTPException(404, "Screen unavailable")
    finally:
        lock.release()
    elapsed = max(0, int(time.monotonic() - stamp))
    headers = {"Cache-Control": "private, no-store", "X-Preview-Id": tag,
               "X-Preview-Age": str(elapsed), "X-Preview-After": str(max(1, period-elapsed))}
    if body.known == tag:
        return Response(status_code=204, headers=headers)
    return Response(content=data, media_type="image/jpeg", headers=headers)
