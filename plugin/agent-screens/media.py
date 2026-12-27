"""One-shot GTK helper on the chosen virtual X11 display. No network listener."""
import os
import sys
import tempfile
from pathlib import Path
from urllib.parse import unquote, urlsplit

import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk","3.0")
from gi.repository import Gdk, GLib, Gtk

LIMIT = 24 * 1024 * 1024
MIMES = {"png":"image/png", "jpg":"image/jpeg", "gif":"image/gif", "webp":"image/webp",
         "mp4":"video/mp4", "mov":"video/quicktime", "m4a":"audio/mp4",
         "wav":"audio/wav", "mp3":"audio/mpeg"}
atom = lambda name: Gdk.Atom.intern(name, False)
selection = Gdk.SELECTION_CLIPBOARD


def identify(data):
    if data.startswith(b"\x89PNG\r\n\x1a\n"): return "png"
    if data.startswith(b"\xff\xd8\xff"): return "jpg"
    if data.startswith((b"GIF87a", b"GIF89a")): return "gif"
    if data.startswith(b"RIFF"):
        return {b"WAVE":"wav", b"WEBP":"webp"}.get(data[8:12])
    if data[4:8] == b"ftyp":
        brand = data[8:12]
        if brand == b"qt  ": return "mov"
        if brand in (b"M4A ",b"M4B "): return "m4a"
        if brand in (b"isom",b"iso2",b"mp41",b"mp42",b"avc1",b"M4V ",b"MSNV"): return "mp4"
    if data.startswith((b"ID3",b"\xff\xfb",b"\xff\xf3",b"\xff\xf2")): return "mp3"
    return None


def offer(data):
    kind = identify(data)
    if not kind or len(data)>LIMIT: sys.exit(2)
    # Supply both a MIME representation for editors and a short-lived file
    # representation for desktop file managers. Keep the directory user-only.
    with tempfile.TemporaryDirectory(prefix="hermes-media-") as directory:
        path=Path(directory)/("Clipboard."+kind)
        path.write_bytes(data)
        uri=path.as_uri().encode()
        targets={MIMES[kind]:data, "text/uri-list":uri+b"\r\n",
                 "x-special/gnome-copied-files":b"copy\n"+uri}
        if kind in ("jpg","webp","gif"):
            # Convert only on demand. Prefer the original encoded bytes.
            targets["image/png"]=None
        owner=Gtk.Invisible.new()
        owner.realize()
        def provide(widget, out, info, time):
            name=out.get_target().name()
            if name=="TARGETS":
                return
            if name in targets:
                value=targets[name]
                if value is None:
                    from gi.repository import GdkPixbuf
                    fmt,w,h=GdkPixbuf.Pixbuf.get_file_info(str(path))
                    if not fmt or w*h>16000000:return
                    pix=GdkPixbuf.Pixbuf.new_from_file(str(path))
                    out.set_pixbuf(pix)
                else:
                    out.set(out.get_target(),8,value)
        def lost(*args):
            Gtk.main_quit()
            return True
        owner.connect("selection-get",provide)
        owner.connect("selection-clear-event",lost)
        for i,name in enumerate(targets):
            Gtk.selection_add_target(owner,selection,atom(name),i)
        if not Gtk.selection_owner_set(owner,selection,Gdk.CURRENT_TIME):
            sys.exit(3)
        Gdk.Display.get_default().sync()
        print("ready",flush=True)
        sys.stdout.close()
        GLib.timeout_add_seconds(600,lost)
        Gtk.main()


def selected_file(item):
    parsed=urlsplit(item)
    if parsed.scheme!="file" or parsed.netloc not in ("","localhost"):return
    path=Path(unquote(parsed.path))
    if not path.is_absolute() or path.is_symlink():return
    real=path.resolve(strict=True)
    # Never accept a path from the client. Only transfer a regular media file
    # selected in the remote file manager in a user-visible location.
    if not real.is_relative_to(Path.home()) and not (
            real.parent.parent==Path(tempfile.gettempdir()) and real.parent.name.startswith("hermes-media-")):
        return
    if any(part.startswith(".") for part in real.parts) or not real.is_file():return
    if real.stat().st_size>LIMIT:sys.exit(4)
    with real.open("rb") as source:
        return source.read(LIMIT+1)


def read():
    cb=Gtk.Clipboard.get(selection)
    ok,targets=cb.wait_for_targets()
    if not ok:sys.exit(5)
    names=[a.name() for a in targets]
    for name in ["text/uri-list","image/png","image/gif","image/webp","image/jpeg",
                 "video/mp4","video/quicktime","audio/wav","audio/mp4","audio/mpeg"]:
        if name not in names:continue
        content=cb.wait_for_contents(atom(name))
        if not content:continue
        if name=="text/uri-list":
            items=content.get_uris()
            if not items or len(items)!=1:continue
            data=selected_file(items[0])
        else:
            if content.get_length()>LIMIT:sys.exit(4)
            data=content.get_data()
        if not data:continue
        if len(data)>LIMIT:sys.exit(4)
        kind=identify(data)
        if kind:
            sys.stdout.buffer.write(kind.encode()+b"\n"+data)
            return
    value=cb.wait_for_text()
    if not value:sys.exit(5)
    text=value.encode("utf-8")
    if len(text)>262144:sys.exit(4)
    sys.stdout.buffer.write(b"text\n"+text)


if __name__=="__main__":
    if sys.argv[1]=="offer":offer(sys.stdin.buffer.read(LIMIT+1))
    else:read()
