"""Read only the scoped profile's retained display data for an existing session."""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3

from fastapi import APIRouter, HTTPException, Query, Request, Response

router = APIRouter()


def _page(home, sid, before):
    directory = Path(home) / 'screenrobin-history'
    path = directory / (hashlib.sha256(sid.encode()).hexdigest() + '.sqlite')
    if directory.is_symlink() or path.is_symlink() or not path.is_file():
        return [], None
    with closing(sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=.5)) as db:
        rows = db.execute('SELECT seq, body FROM activity WHERE seq < ? ORDER BY seq DESC LIMIT 33',
                          (before or 2**63 - 1,)).fetchall()
    return [json.loads(body) for _, body in rows[:32]], rows[31][0] if len(rows) > 32 else None


@router.get('/history')
def history(request: Request, response: Response, session_id: str = Query(min_length=1, max_length=512),
            owner: str = Query(min_length=1, max_length=255), before: int = Query(0, ge=0, le=2**63-1)):
    # This is a dashboard-wide reader, like the session inspector. Only the
    # authenticated dashboard session may read across profiles. Profile-bound
    # grants and hosted plugin requests must stay in their own home.
    from hermes_constants import get_hermes_home, hermes_home_key
    from hermes_cli.web_server import _require_token
    from hermes_cli.web_server_cron import _cron_profile_home
    from hermes_cli.web_routers.sessions import _history_session_id, _profile_store
    _require_token(request)
    profile, home = _cron_profile_home(owner)
    if hermes_home_key(home) != hermes_home_key(get_hermes_home()) and not getattr(request.state, 'session', None):
        raise HTTPException(403, 'Profile access required')
    with _profile_store(profile, read_only=True) as store:
        sid, target = _history_session_id(store, session_id, profile)
        if sid != session_id:
            raise HTTPException(404, 'Unknown session')
    try:
        rows, cursor = _page(home, target, before)
    except (OSError, sqlite3.Error, ValueError):
        raise HTTPException(503, 'History temporarily unavailable') from None
    response.headers['Cache-Control'] = 'private, no-store'
    return {'session_id': session_id, 'profile': profile, 'records': rows, 'before': cursor}
