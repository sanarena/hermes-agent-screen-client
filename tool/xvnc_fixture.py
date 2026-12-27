"""Run via SSH stdio only. Create a disposable Xvnc and GTK entry, never attach to an existing display."""
import base64, json, os, pathlib, secrets, select, socket, subprocess, sys, tempfile, time

with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(tmp)
    d = root / 'bot-desktop'
    d.mkdir()
    sock = d / 'rfb.sock'
    auth = d / 'Xauthority'
    auth.touch(mode=0o600)
    display = str(next(n for n in range(880, 980) if not os.path.exists(f'/tmp/.X11-unix/X{n}') and not os.path.exists(f'/tmp/.X{n}-lock')))
    os.environ.update(DISPLAY=':'+display, XAUTHORITY=str(auth), NO_AT_BRIDGE='1', GDK_BACKEND='x11')
    (d / 'display').write_text(display)
    (d / 'lease.json').write_text(json.dumps(dict(holder='human',viewer_id='test-viewer')))
    subprocess.run(['xauth','add',':'+display,'.',secrets.token_hex(16)],check=True)
    import shutil
    server=shutil.which("Xtigervnc") or "Xvnc"
    xvnc = subprocess.Popen([server,':'+display,'-rfbport','-1','-rfbunixpath',str(sock),'-rfbunixmode','0600',
        '-SecurityTypes','None','-AlwaysShared','-SendCutText=0','-geometry','800x600','-auth',str(auth),'-nolisten','tcp'],
        stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    entry = None
    try:
        for i in range(100):
            if sock.exists():break
            time.sleep(.05)
        if xvnc.poll() is not None:raise RuntimeError('Test Xvnc did not start')
        entry=subprocess.Popen([sys.executable,'-c','''import gi
gi.require_version("Gtk","3.0")
from gi.repository import Gtk, GdkX11
w=Gtk.Window(title="HermesFixture")
e=Gtk.Entry()
w.add(e)
w.show_all()
e.grab_focus()
print(w.get_window().get_xid(),flush=True)
Gtk.main()'''],stdout=subprocess.PIPE)
        wid=entry.stdout.readline().strip().decode()
        assert wid.isdigit()
        time.sleep(.25)
        subprocess.run(['xdotool','windowfocus',wid],timeout=20,check=True,stdout=subprocess.DEVNULL)
        (root/"media.py").write_bytes(base64.b64decode(sys.argv[2]))
        mod={"__file__":str(root/"clip.py")}
        exec(base64.b64decode(sys.argv[1]).replace(b"stderr=subprocess.DEVNULL, start_new_session",b"stderr=None, start_new_session"),mod)
        target=('default', display, 'test-viewer')
        mod['paste']('Hello π',target,root)
        subprocess.run(['xdotool','key','ctrl+a'],check=True)
        assert mod['copy'](target,root)['text']=='Hello π'
        try:mod['copy'](('default',display,'different'),root)
        except PermissionError:pass
        else:raise AssertionError('Viewer mismatch accepted')
        print('Isolated clipboard round trip and ownership check passed',file=sys.stderr)
        import zlib,struct
        def chunk(name,payload):
            return struct.pack(">I",len(payload))+name+payload+struct.pack(">I",zlib.crc32(name+payload))
        png=b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",2,1,8,2,0,0,0))+chunk(b"IDAT",zlib.compress(b"\0\xff\0\0\0\xff\0"))+chunk(b"IEND",b"")
        mod["paste_media"](png,target,root)
        read=subprocess.run(["/usr/bin/python3","-I",str(root/"media.py"),"read"],capture_output=True,timeout=5)
        assert read.stdout==b"png\n"+png,(read.returncode,read.stderr[:200],len(read.stdout))
        print("Verified remote PNG clipboard bytes",file=sys.stderr)
        for ext,source in (("wav","anullsrc=r=8000:cl=mono"),("mp4","color=c=red:s=64x64:r=5")):
            path=root/("silent."+ext)
            subprocess.run(["ffmpeg","-v","error","-f","lavfi","-i",source,"-t","0.4","-threads","1",str(path)],check=True,timeout=12)
            data=path.read_bytes()
            mod["paste_media"](data,target,root)
            read=subprocess.run(["/usr/bin/python3","-I",str(root/"media.py"),"read"],capture_output=True,timeout=8)
            assert read.stdout==ext.encode()+b"\n"+data,(read.returncode,read.stderr[:120])
            print("Verified remote",ext,"clipboard bytes",file=sys.stderr)
        events=subprocess.Popen(["stdbuf","-oL","xev","-root","-event","button"],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        time.sleep(.1)
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(str(sock))
            while True:
                ready=select.select([s,0],[],[],12)[0]
                if not ready:break
                if s in ready:
                    data=s.recv(65536)
                    if not data:break
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                if 0 in ready:
                    data=os.read(0,65536)
                    if not data:break
                    s.sendall(data)
        time.sleep(.12)
        events.terminate()
        report=events.communicate(timeout=2)[0].decode()
        import re
        clicks=[int(n) for n in re.findall(r"button (\d+),",report)]
        print("Remote X11 button press/release sequence",clicks,file=sys.stderr)
        assert clicks==[3,3,4,4,5,5,6,6,7,7]
    finally:
        if entry:entry.terminate();entry.wait()
        xvnc.terminate()
        xvnc.wait()
