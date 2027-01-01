"""Opt-in adapter for the native JSONL callback in Smart Picker.

Only managed workers have an isolated gateway channel. Optional history
contains filtered viewer records only. No raw frames or separate listener.
"""
import functools
import inspect
import json
import queue
import re
import sys
import threading
import uuid
import weakref

_MAX_LINE = 128 * 1024
_LIMIT = 8192
_QUEUE = 24
_LOCK = threading.Lock()
_OWNERS = weakref.WeakKeyDictionary()
_MASK = '[Sensitive value hidden]'
_NAME = re.compile(r'^[A-Za-z0-9_.:/-]{1,100}$')
# Match a value or a credential source, not a feature name like "token count".
_KEY = (r'(?:authorization|(?:set[-_])?cookie|passw(?:or)?d|passphrase|secret|credentials?|'
        r'token|(?:api|private|access|client|session|secret)[_-]?key|session[_-]?id|'
        r'(?:access|refresh|id|auth|api|session)[_-]?token)')
_FIELD = re.compile(_KEY + r'$', re.I)
_SOURCE = re.compile(
    r'''(?ix)(?:^|[/\s"'=])(?:\.env(?!\.(?:example|sample|template)\b)\b|\.ssh/|\.gnupg/|\.aws/|
       id_rsa\b|id_ed25519\b|\.netrc\b)|\.pem\b|
       (?:^|[\s;&|])(?:printenv|env\s*$)|\b(?:keychain|bitwarden|sshpass)\b''')
_OPAQUE = re.compile(
    r'''(?i)-----BEGIN [\w ]*PRIVATE KEY|(?:<|")/?(?:think|thinking|reasoning|analysis)[>"]''')
_LINE = re.compile(
    _KEY + r'''["']?[ \t]*[:=]|--''' + _KEY + r'''(?:[ \t]+|$)|\bbearer(?:[ \t]+\S+|[ \t]*$)|
        \b(?:sk-|gh[pousr]_|github[_-]pat[_-]|xox[baprs]-|AKIA)[a-z0-9_-]{10,}|
        ://[^/\s]{1,256}@|[?&](?:key|code|sig|signature|x-amz-signature|x-goog-signature)=|
        \b(?:curl|wget)\b[^\n]{0,256}\s(?:-u|--user\b|-b\s)|
        \b(?:mysql|mysqldump|mariadb)\b[^\n]{0,256}\s-p\S+|
        \beyJ[\w-]{8,}\.[\w-]+\.[\w-]+''', re.I | re.X | re.M)
_CONTINUATION = re.compile(r'(?:[:=]\s*[|>]?\s*|\b[Bb][Ee][Aa][Rr][Ee][Rr]\s*|--[\w-]+\s*|\\)$')


def _redact(text):
    """Keep adjacent diagnostics. Multiline secrets cannot be split safely."""
    if _OPAQUE.search(text):
        return _MASK
    if not _LINE.search(text):
        return text
    lines = text.split('\n')
    for i, line in enumerate(lines):
        if not _LINE.search(line):
            continue
        if line.count('"') % 2 or line.count("'") % 2 or _CONTINUATION.search(line):
            return _MASK
        lines[i] = _MASK
    return '\n'.join(lines)


# No environment maps, system messages, headers, attachments, or raw frames.
_FIELDS = frozenset('command cmd script path file_path filepath filename cwd workdir directory pattern '
                    'glob offset limit start_line end_line old_string new_string oldString newString '
                    'old_text new_text content text patch diff patchText action query url description '
                    'replace_all timeout changes operation args'.split())
_NOTES = {
    'kanban_comment': ('body',), 'kanban_complete': ('summary', 'result'),
    'kanban_request_review': ('summary',), 'kanban_heartbeat': ('note',),
    'kanban_block': ('reason',), 'kanban_request_changes': ('reason',),
}


def _visible(record):
    return (isinstance(record, dict) and not any(record.get(k) for k in (
        'hidden', 'is_hidden', 'internal', 'synthetic', 'ignored', 'is_compaction_summary'))
        and record.get('display_kind') in (None, 'text', 'message', 'assistant')
        and record.get('role') in (None, 'assistant')
        and record.get('channel') in (None, 'commentary', 'final'))


def _plain(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return '\n'.join(part['text'] for part in value if isinstance(part, dict)
                         and part.get('type') == 'text' and isinstance(part.get('text'), str))
    if isinstance(value, dict):
        return json.dumps({k: value[k] for k in ('output', 'stdout', 'stderr', 'error', 'text', 'diff')
                           if isinstance(value.get(k), str)}, ensure_ascii=False)
    return ''


def _fields(name, args):
    if _FIELD.search(name) or re.search(r'(?i)credential|vault|bitwarden|password|keychain|secret|login|unlock|authenticat',name):
        return 'protected', {'details': _MASK}, True
    args = args if isinstance(args, dict) else {}
    notes = next((fields for tool, fields in _NOTES.items()
                  if name == tool or name.endswith(('_' + tool, '/' + tool, '.' + tool))), ())
    entries = {}
    remaining = _LIMIT
    protect_result = False
    for key, value in args.items():
        if _FIELD.search(key):
            protect_result = True
            continue
        if (key not in _FIELDS and key not in notes) or not isinstance(value, (str, int, float, bool)):
            continue
        if isinstance(value, str):
            safe = _MASK if _SOURCE.search(value) else _redact(value)
            if safe != value:
                # A result can echo an input without its key or flag.
                protect_result = True
                value = safe
        if remaining <= 0:
            protect_result = True
            entries['truncated'] = True
            break
        if isinstance(value, str) and len(value) > remaining:
            entries['truncated'] = True
            value = value[:remaining]
        entries[key] = value
        remaining -= len(str(value))
    return name, entries, protect_result


class _History:
    """One local file per session, used only by the observer thread."""
    def __init__(self, session):
        self.session = session
        self.db = None
        self.disabled = False

    def _open(self):
        from pathlib import Path
        from hermes_constants import get_hermes_home
        if not Path(__file__).resolve().with_name('retain-history').is_file():
            self.disabled = True
            return
        self._open_at(get_hermes_home())

    def _open_at(self, home):
        import hashlib
        from pathlib import Path
        import sqlite3
        import os
        directory = Path(home) / 'screenrobin-history'
        directory.mkdir(mode=0o700, exist_ok=True)
        if directory.is_symlink() or directory.stat().st_mode & 0o077:
            self.disabled = True
            return
        path = directory / (hashlib.sha256(self.session.encode()).hexdigest() + '.sqlite')
        if path.is_symlink():
            self.disabled = True
            return
        os.close(os.open(path, os.O_CREAT | os.O_WRONLY | getattr(os, 'O_NOFOLLOW', 0), 0o600))
        self.db = sqlite3.connect(path, timeout=.1, isolation_level=None)
        self.db.execute('PRAGMA journal_mode=WAL')
        self.db.execute('PRAGMA synchronous=NORMAL')
        self.db.execute('CREATE TABLE IF NOT EXISTS activity (seq INTEGER PRIMARY KEY AUTOINCREMENT, '
                        'call_id TEXT UNIQUE, body TEXT NOT NULL)')

    def save(self, call_id, record):
        if self.disabled:
            return
        try:
            if self.db is None:
                self._open()
            if self.db is not None:
                self.db.execute('INSERT OR REPLACE INTO activity(call_id,body) VALUES (?,?)',
                                (call_id, json.dumps(record, ensure_ascii=False)))
        except Exception:
            # A full disk or unavailable store must never break live delivery.
            self.disabled = True

    def close(self):
        if self.db is not None:
            self.db.close()


class _Calls:
    def __init__(self, start, complete, history=None):
        self.history = history
        self.start, self.complete = start, complete
        self.prefix = uuid.uuid4().hex[:16]
        self.pending = {}
        self.counter = 0
        self.session = None
        self.messages = []
        self.next_message = 0

    def say(self, value, *records):
        # Never route native commentary through the agent's answer stream.
        if not isinstance(value, str) or not all(map(_visible, records)):
            return
        text = value.strip()
        if not text or _OPAQUE.search(text):
            return
        text = _redact(text)
        if text == _MASK:
            return
        if len(text) > 4096:
            text = text[:4095] + '…'
        if self.messages and text == self.messages[-1]:
            return
        if self.history:
            self.history.save(None, {'message': text})
        self.messages.append(text)
        while len(self.messages) > 6 or sum(map(len, self.messages)) > 4096:
            self.messages.pop(0)
        self.next_message = self.counter + 1

    def begin(self, key, name, args):
        if not isinstance(key, str) or not key or len(key) > 256 or key in self.pending:
            return
        if name in ('mcp_tool_use', 'call_mcp_tool') and isinstance(args, dict):
            inner = args.get('name') or args.get('ToolName')
            params = args.get('arguments') or args.get('Arguments')
            if isinstance(inner, str) and isinstance(params, dict):
                name, args = inner, params
        if not isinstance(name, str) or not _NAME.fullmatch(name) or name.startswith('_'):
            return
        if len(self.pending) >= 64:
            self.pending.pop(next(iter(self.pending)))
        self.counter += 1
        name, fields, masked = _fields(name, args)
        # Carry a bounded snapshot on the next real viewer event. Refresh it
        # occasionally so a late viewer can recover text after a replay gap.
        if self.messages and self.counter >= self.next_message:
            fields['_screenrobin_messages'] = list(self.messages)
            self.next_message = self.counter + 8
        identity = (f'native-{self.prefix}-{self.counter}', 'native.' + name, fields)
        self.pending[key] = (identity, masked)
        self.start(*identity)
        self.record(identity)

    def record(self, identity, result=None, failed=False):
        if self.history:
            call_id, name, args = identity
            self.history.save(call_id, {
                'tool_id': call_id, 'name': name,
                'args': {k: v for k,v in args.items() if k != '_screenrobin_messages'},
                'result': result, 'is_error': bool(failed),
            })

    def end(self, key, output, failed=False, code=None):
        call = self.pending.pop(key, None)
        if not call:
            return
        identity, masked = call
        value = _plain(output)
        value = _MASK if masked else _redact(value)
        result = {'error' if failed else 'output': value[:_LIMIT]}
        if len(value) > _LIMIT:
            result['truncated'] = True
        if type(code) is int:
            result['exit_code'] = code
        self.complete(*identity, json.dumps(result, ensure_ascii=False))
        self.record(identity, result, failed)

    def observe(self, line):
        event = json.loads(line)
        if not isinstance(event, dict) or event.get('parent_tool_use_id'):
            return
        kind = event.get('type')
        part = event.get('part') or {}
        session = (event.get('session_id') or event.get('sessionID') or part.get('sessionID')
                   or event.get('thread_id') or event.get('conversation_id')
                   or (event.get('step_update') or {}).get('conversation_id'))
        if session:
            if self.session and self.session != session:
                return
            self.session = session
        if kind == 'text' and part.get('type') in (None, 'text'):
            self.say(part.get('text'), event, part)
        elif kind in ('assistant', 'user'):
            message = event.get('message') or {}
            content = message.get('content')
            if kind == 'assistant' and isinstance(content, str):
                self.say(content, event, message)
            if not isinstance(content, list):
                return
            if kind == 'assistant':
                for block in content[:32]:
                    if isinstance(block, dict) and block.get('type') == 'text':
                        self.say(block.get('text'), event, message, block)
            for block in content[:32]:
                if not isinstance(block, dict):
                    continue
                if kind == 'assistant' and block.get('type') == 'tool_use':
                    self.begin(block.get('id'), block.get('name'), block.get('input'))
                if kind == 'user' and block.get('type') == 'tool_result':
                    self.end(block.get('tool_use_id'), block.get('content'), block.get('is_error'))
        elif kind in ('item.started', 'item.completed'):
            item = event.get('item') or {}
            key = item.get('id')
            tool = item.get('type')
            if tool == 'agent_message' and kind == 'item.completed':
                self.say(item.get('text'), event, item)
            elif tool == 'command_execution':
                self.begin(key, 'terminal', {'command': item.get('command')})
                if kind == 'item.completed':
                    code = item.get('exit_code')
                    self.end(key, item.get('aggregated_output'), code not in (0, None) or item.get('status') == 'failed', code)
            elif tool == 'file_change' and kind == 'item.completed':
                for i, change in enumerate((item.get('changes') or [])[:24]):
                    token = f'{key}-{i}'
                    self.begin(token, 'file_change', {'path': change.get('path'), 'action': change.get('kind')})
                    self.end(token, item.get('status'), item.get('status') == 'failed')
            elif tool == 'mcp_tool_call':
                self.begin(key, item.get('tool'), item.get('arguments'))
                if kind == 'item.completed':
                    self.end(key, item.get('error') or (item.get('result') or {}).get('content'), bool(item.get('error')))
        elif kind in ('tool_use', 'tool_result') or part.get('type') == 'tool':
            state = part.get('state') or {}
            if state.get('status') == 'pending':
                return
            key = part.get('callID') or part.get('id') or event.get('tool_call_id') or event.get('id')
            if not key and state.get('status') in ('completed', 'error'):
                key = 'single'
            self.begin(key, part.get('tool') or part.get('name') or event.get('tool'),
                       part.get('input') or part.get('arguments') or state.get('input') or event.get('input'))
            if state.get('status') in ('completed', 'error') or kind == 'tool_result':
                metadata = state.get('metadata') or {}
                code = (metadata.get('metadata') or metadata).get('exit')
                self.end(key, state.get('output') or state.get('error') or part.get('output'),
                         state.get('status') == 'error' or code not in (0, None), code)
        elif event.get('event') == 'step_update':
            body = event.get('step_update') or {}
            if body.get('step_type') == 'agent_response' and body.get('state') == 'DONE':
                self.say(body.get('response') or body.get('text'), event, body)
                return
            if body.get('step_type') != 'tool' or body.get('state') not in ('DONE', 'ERROR'):
                return
            info = body.get('tool_info') or {}
            params = info.get('parameters') or {}
            aliases = {'CommandLine': 'command', 'TargetFile': 'path', 'AbsolutePath': 'path', 'Path': 'path'}
            self.begin('step', info.get('name') or body.get('tool_name'),
                       {aliases.get(k, k): v for k, v in params.items()})
            self.end('step', info.get('output') or body.get('output'), body['state'] == 'ERROR')


class _Observer:
    """No decoding, waiting, I/O or viewer callbacks on the provider's reader."""
    def __init__(self, calls):
        self.calls = calls
        self.lines = queue.Queue(_QUEUE)
        self.closed = False
        threading.Thread(target=self._consume, name='native-activity', daemon=True).start()

    def offer(self, line):
        if not self.closed and isinstance(line, str) and len(line) <= _MAX_LINE:
            try:
                self.lines.put_nowait(line)
            except queue.Full:
                pass

    def _consume(self):
        try:
            self._drain()
        finally:
            if self.calls.history:
                self.calls.history.close()

    def _drain(self):
        while True:
            try:
                line = self.lines.get(timeout=0.25)
            except queue.Empty:
                if self.closed:
                    return
                continue
            try:
                self.calls.observe(line)
            except Exception:
                # A malformed or unsupported record cannot fail the turn.
                pass
            finally:
                del line
                self.lines.task_done()
            if self.closed and self.lines.empty():
                return


def _agent():
    from agent.subagent_lifecycle import get_active_subagent_parent
    return get_active_subagent_parent()


def _wrap(original):
    @functools.wraps(original)
    def communicate(*args, **kwargs):
        observer = None
        try:
            agent = _agent()
            callback = kwargs.get('on_event')
            with _LOCK:
                session = _OWNERS.get(agent) if agent is not None else None
            if session and callable(callback) and session == agent.session_id:
                observer = _Observer(_Calls(agent.tool_start_callback, agent.tool_complete_callback, _History(session)))

                def relay(line):
                    result = callback(line)
                    try:
                        observer.offer(line)
                    except Exception:
                        pass
                    return result

                kwargs['on_event'] = relay
        except Exception:
            pass
        try:
            return original(*args, **kwargs)
        finally:
            if observer is not None:
                observer.closed = True
    communicate._sr_native = True
    return communicate


def _enable(session_id=None, **_):
    try:
        # Managed-worker display callbacks are separate from the model's tools.
        # Do not publish through CLI / messaging delivery callbacks.
        agent = _agent()
        if not session_id or getattr(agent, 'session_id', None) != session_id:
            return
        for cb in (agent.tool_start_callback, agent.tool_complete_callback):
            if not inspect.unwrap(cb).__code__.co_filename.endswith('/agent/managed_worker.py'):
                return
        client = sys.modules.get('smart_picker_chat_client')
        native = getattr(client, 'native', None)
        with _LOCK:
            original = getattr(native, '_communicate', None)
            if not callable(original):
                return
            if not getattr(original, '_sr_native', False):
                if 'on_event' not in inspect.signature(original).parameters:
                    return
                native._communicate = _wrap(original)
            _OWNERS[agent] = session_id
    except Exception:
        return


def register(ctx):
    ctx.register_hook('pre_api_request', _enable)
