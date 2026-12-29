"""Integration check with a test-only X display, lease and home."""

import base64
import os
import runpy
import socket
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path.home() / ".hermes/hermes-agent"))
import hermes_bootstrap  # noqa: F401
from bots.desktop import lease
from fastapi import FastAPI
from fastapi.testclient import TestClient

api = runpy.run_path("dashboard/plugin_api.py")
app = FastAPI()
app.include_router(api["router"])
client = TestClient(app)
with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as sock:
    root = Path(tmp)
    paths = api["workspace"].paths
    legacy = root / "Downloads/Hermes Screens/previous"
    legacy.mkdir(parents=True)
    assert paths(root, "previous") == legacy
    assert (legacy / "Inbox").is_dir() and (legacy / "Outbox").is_dir()
    current = root / "Downloads/ScreenRobin/previous"
    current.mkdir(parents=True)
    assert paths(root, "previous") == current
    d = root / "bot-desktop"
    d.mkdir()
    sock.bind(str(d / "rfb.sock"))
    num = os.environ["DISPLAY"][1:]
    (d / "display").write_text(num)
    (d / "Xauthority").symlink_to(os.environ["XAUTHORITY"])
    api["clip"]._root = lambda: root
    hooks = {}

    class Context:
        def register_hook(self, name, fn):
            hooks[name] = fn

    runpy.run_path("__init__.py")["register"](Context())
    with (
        patch("hermes_constants.get_hermes_home", return_value=root),
        patch.object(api["clip"], "screens", return_value=[("default", d)]),
    ):
        rid = "abc1" * 8
        hooks["on_human_input_request"](request_id=rid, prompt="private")
        assert client.get("/status").json()["waiting"] == ["default"]
        assert (root / ".screen-attention" / rid).read_bytes() == b""
        hooks["on_human_input_resolved"](request_id=rid)
        assert not client.get("/status").json()["waiting"]
    lease.acquire("qa-viewer", profile_key=tmp)

    def post(op, route="/workspace", status=200, **body):
        result = client.post(
            route,
            json=dict(
                profile="default", display=num, viewer_id="qa-viewer", op=op, **body
            ),
        )
        assert result.status_code == status, (op, result.status_code, result.text[:70])
        return result.json()

    with patch.object(Path, "home", return_value=root):
        epoch = lease.get(tmp).epoch
        released = post("", "/away", epoch=epoch)["lease"]
        assert released["holder"] == "agent"
        assert (
            post("", "/resume", epoch=released["epoch"])["lease"]["holder"] == "human"
        )
        post("", "/resume", epoch=released["epoch"], status=409)
        released = post("", "/away", epoch=lease.get(tmp).epoch)["lease"]
        lease.acquire("second-viewer", profile_key=tmp)
        post("", "/resume", epoch=released["epoch"])
        assert lease.get(tmp).viewer_id == "second-viewer"
        post("receive", status=409)
        lease.acquire("qa-viewer", profile_key=tmp)
        post("publish", data="Workspace test π")
        time.sleep(0.25)
        assert post("clipboard", token="test")["text"] == "Workspace test π"
        payload = os.urandom(690000)
        post("send", entries=[{"name": "../bad", "size": 1}], status=400)
        batch = post(
            "send",
            entries=[
                {"name": "test/subfolder", "size": -1},
                {"name": "test/a", "size": len(payload)},
                {"name": "empty", "size": 0},
            ],
        )
        token = batch["token"]
        post("finish", token=token, status=400)
        for offset in range(0, len(payload), 524288):
            post(
                "write",
                token=token,
                index=1,
                offset=offset,
                data=base64.b64encode(payload[offset : offset + 524288]).decode(),
            )
        post("finish", token=token)
        dest = root / "Downloads/ScreenRobin/default"
        folder = next((dest / "Inbox").iterdir())
        assert (folder / "test/a").read_bytes() == payload and (
            folder / "empty"
        ).stat().st_size == 0
        (folder / "test").rename(dest / "Outbox/test")
        batch = post("receive")
        ix = next(i for i, e in enumerate(batch["entries"]) if e["name"] == "test/a")
        received = b"".join(
            base64.b64decode(
                post("read", token=batch["token"], index=ix, offset=offset)["data"]
            )
            for offset in (0, 524288)
        )
        assert received == payload
        post("finish", token=batch["token"])
        token = post("send", entries=[{"name": "canceled", "size": 333}])["token"]
        post("cancel", token=token)
        assert not list((dest / "Inbox").glob(".part-*"))
        print(
            "PASS hand-back, return, contention, replay, clipboard, transfer, traversal, cancel"
        )
