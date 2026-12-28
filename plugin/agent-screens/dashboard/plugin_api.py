"""Mounted behind the existing Hermes sign-in. No separate listener."""
import importlib.util
import threading
from pathlib import Path

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, Field

spec = importlib.util.spec_from_file_location("agent_screens_clip", Path(__file__).resolve().parents[1] / "clip.py")
clip = importlib.util.module_from_spec(spec)
spec.loader.exec_module(clip)
router = APIRouter()
clipboard_lock = threading.Lock()


class Target(BaseModel):
    profile: str = Field(min_length=1, max_length=255)
    display: str = Field(pattern=r"^[0-9]{1,6}$")
    viewer_id: str = Field(min_length=1, max_length=256)


class Paste(Target):
    text: str = Field(min_length=1, max_length=clip.MAX_BYTES)


@router.get("/cpu")
def cpu():
    """Aggregate counters only. No process names, sleeping or background worker."""
    try:
        with open("/proc/stat", encoding="ascii") as stats:
            ticks = [int(value) for value in stats.readline().split()[1:9]]
        # Exclude guest fields already counted in user and nice ticks.
        total = sum(ticks)
        return {"busy": total - ticks[3] - ticks[4], "total": total}
    except (OSError, ValueError, IndexError):
        return {}


@router.get("/status")
def status():
    live=clip.screens()
    return {"screens": [name for name, _ in live], "waiting": workspace.attention(live), "workspace": 1, "attention": True}


def transfer(body):
    try:
        target = (body.profile, body.display, body.viewer_id)
        with clipboard_lock:
            if isinstance(body, Paste):
                return clip.paste(body.text, target)
            return clip.copy(target)
    except PermissionError:
        raise HTTPException(409, "Screen control changed. Take over again.")
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except Exception:
        raise HTTPException(500, "Clipboard unavailable. Check Xvnc, xsel, xprop and xdotool.")


@router.post("/copy")
def copy(body: Target):
    return transfer(body)


@router.post("/paste")
def paste(body: Paste):
    return transfer(body)


from fastapi import Header, Request, Response
from starlette.concurrency import run_in_threadpool


@router.post("/copy-any")
def copy_any(body: Target):
    try:
        with clipboard_lock:
            profile, kind, data = clip.copy_any((body.profile, body.display, body.viewer_id))
        return Response(data, media_type="application/octet-stream",
                        headers={"Cache-Control":"no-store", "X-Screen-Type":kind, "X-Screen-Profile":profile})
    except PermissionError:
        raise HTTPException(409, "Control changed. Take over again.")
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except Exception:
        raise HTTPException(500, "Remote clipboard unavailable.")


@router.post("/paste-media")
async def paste_media(request: Request, x_screen_profile: str = Header(),
                      x_screen_display: str = Header(), x_screen_viewer: str = Header()):
    data = bytearray()
    async for chunk in request.stream():
        if len(chunk)+len(data)>clip.MAX_MEDIA:
            raise HTTPException(413, "Media limit is 24 MB.")
        data.extend(chunk)
    def paste_bytes():
        with clipboard_lock:
            return clip.paste_media(data,(x_screen_profile, x_screen_display, x_screen_viewer))
    try:
        return await run_in_threadpool(paste_bytes)
    except PermissionError:
        raise HTTPException(409, "Control changed. Take over again.")
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    except Exception:
        raise HTTPException(500, "Media paste failed.")

spec = importlib.util.spec_from_file_location("agent_screens_workspace", Path(__file__).with_name("workspace.py"))
workspace = importlib.util.module_from_spec(spec)
spec.loader.exec_module(workspace)
workspace.mount(router, Target, clip, clipboard_lock)
