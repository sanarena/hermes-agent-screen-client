"""Private, temporary Xvnc display with GTK hand, text, resize and custom cursors."""

import os
import secrets
import select
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

GTK = """
import gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk, Gdk, GdkPixbuf
window=Gtk.Window()
row=Gtk.Box()
window.add(row)
for name in ['default','pointer','text','se-resize','custom','hide']:
    cell=Gtk.EventBox()
    cell.set_size_request(100,200)
    row.pack_start(cell,True,True,0)
    cell.set_name(name)
window.show_all()
for cell in row.get_children():
    display=cell.get_display()
    if cell.get_name()=='custom':
        pix=GdkPixbuf.Pixbuf.new(GdkPixbuf.Colorspace.RGB,True,8,19,23)
        pix.fill(0x20c06080)
        cursor=Gdk.Cursor.new_from_pixbuf(display,pix,5,7)
    elif cell.get_name()=='hide':
        cursor=Gdk.Cursor.new_for_display(display,Gdk.CursorType.BLANK_CURSOR)
    else:
        cursor=Gdk.Cursor.new_from_name(display,cell.get_name())
    cell.get_window().set_cursor(cursor)
Gdk.Display.get_default().sync()
print('ready',flush=True)
Gtk.main()
"""
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp)
    auth = path / "Xauthority"
    auth.touch(mode=0o600)
    sock = str(path / "rfb.sock")
    display = ":" + str(
        next(
            i
            for i in range(880, 980)
            if not Path(f"/tmp/.X11-unix/X{i}").exists()
            and not Path(f"/tmp/.X{i}-lock").exists()
        )
    )
    os.environ.update(
        DISPLAY=display, XAUTHORITY=str(auth), GDK_BACKEND="x11", NO_AT_BRIDGE="1"
    )
    sp.run(["xauth", "add", display, ".", secrets.token_hex(16)], check=True)
    server = sp.Popen(
        [
            shutil.which("Xtigervnc") or "Xvnc",
            display,
            "-rfbport",
            "-1",
            "-rfbunixpath",
            sock,
            "-rfbunixmode",
            "0600",
            "-SecurityTypes",
            "None",
            "-geometry",
            "600x200",
            "-auth",
            str(auth),
            "-nolisten",
            "tcp",
        ],
        stdout=sp.DEVNULL,
        stderr=sp.DEVNULL,
    )
    app = None
    try:
        for i in range(600):
            if Path(sock).is_socket():
                break
            if server.poll() is not None:
                raise RuntimeError("Xvnc exited")
            time.sleep(0.05)
        app = sp.Popen([sys.executable, "-c", GTK], stdout=sp.PIPE)
        assert app.stdout.readline().strip() == b"ready"
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(sock)
            while True:
                ready, _, _ = select.select([s, 0], [], [], 20)
                if not ready:
                    break
                if s in ready:
                    data = s.recv(65536)
                    if not data:
                        break
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                if 0 in ready:
                    data = os.read(0, 65536)
                    if not data:
                        break
                    s.sendall(data)
    finally:
        for p in (app, server):
            if p is not None:
                p.terminate()
                p.wait(timeout=10)
