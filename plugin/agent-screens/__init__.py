"""Signal outstanding human requests across the gateway and dashboard processes."""

import re
from pathlib import Path


def marker(request_id):
    from hermes_constants import get_hermes_home

    if not isinstance(request_id, str) or not re.fullmatch("[a-f0-9]{32}", request_id):
        return None
    directory = Path(get_hermes_home()) / ".screen-attention"
    if directory.is_symlink():
        return None
    return directory / request_id


def requested(request_id=None, **_):
    try:
        path = marker(request_id)
        if path is not None:
            path.parent.mkdir(mode=0o700, exist_ok=True)
            path.touch(mode=0o600, exist_ok=False)
    except OSError:
        pass


def resolved(request_id=None, **_):
    try:
        path = marker(request_id)
        if path is not None:
            path.unlink(missing_ok=True)
    except OSError:
        pass


def register(ctx):
    ctx.register_hook("on_human_input_request", requested)
    ctx.register_hook("on_human_input_resolved", resolved)
