"""Opt-in adapter for the native JSONL callback in Smart Picker.

Only managed workers have an isolated gateway channel. No subprocess, file
logging, independent listener, credentials, or remote endpoint is needed.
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
_SECRET = re.compile(
    r'''(?ix)
    (?:authorization|bearer|set-cookie|cookie|password|passwd|passphrase|secret|credential|token|
       api[_-]?key|private[_-]?key|access[_-]?key|session[_-]?key|client[_-]?key)\b
    |(?:sk-|gh[pousr]_|github[_-]pat[_-]|xox[baprs]-|AKIA)[a-z0-9_-]{10,}
    |://[^/\s]{1,256}@|[?&][^\s=]{1,120}=|(?:^|\s)-p\S+|(?:mysql|sshpass|curl)\b[^\n]{0,100}-[pu]\s+
    |(?:\.env\b|\.ssh/|\.gnupg/|\.aws/|id_rsa|id_ed25519|\.netrc|\.pem\b)
    |-----BEGIN|(?:^|[\s"'])[\w+]{64,}(?:[\s"']|$)
    |(?:<|")/?(?:think|thinking|reasoning|analysis)[>"]
    '''
)
_NAME = re.compile(r'^[A-Za-z0-9_.:/-]{1,100}$')
_MASK = '[Sensitive value hidden]'
# No environment maps, system messages, headers, attachments, or raw frames.
_FIELDS = frozenset('command cmd script path file_path filepath filename cwd workdir directory pattern '
                    'glob offset limit start_line end_line old_string new_string oldString newString '
                    'old_text new_text content text patch diff patchText action query url description '
                    'replace_all timeout changes operation args'.split())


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
    if _SECRET.search(name) or re.search(r'(?i)credential|vault|bitwarden|password|keychain|secret|login|unlock|authenticat',name):
        return 'protected', {'details': _MASK}, True
    args = args if isinstance(args, dict) else {}
    entries = {}
    remaining = _LIMIT
    for key, value in args.items():
        if _SECRET.search(key):
            return name, {'details': _MASK}, True
        if key not in _FIELDS or not isinstance(value, (str, int, float, bool)):
            continue
        if _SECRET.search(str(value)):
            return name, {'details': _MASK}, True
        if remaining <= 0:
            entries['truncated'] = True
            break
        if isinstance(value, str) and len(value) > remaining:
            entries['truncated'] = True
            value = value[:remaining]
        entries[key] = value
        remaining -= len(str(value))
    return name, entries, False


class _Calls:
    def __init__(self, start, complete):
        self.start, self.complete = start, complete
        self.prefix = uuid.uuid4().hex[:16]
        self.pending = {}
        self.counter = 0
        self.session = None

    def begin(self, key, name, args):
        if not isinstance(key, str) or not key or len(key) > 256 or key in self.pending:
            return
        if not isinstance(name, str) or not _NAME.fullmatch(name) or name.startswith('_'):
            return
        if len(self.pending) >= 64:
            self.pending.pop(next(iter(self.pending)))
        self.counter += 1
        name, fields, masked = _fields(name, args)
        identity = (f'native-{self.prefix}-{self.counter}', 'native.' + name, fields)
        self.pending[key] = (identity, masked)
        self.start(*identity)

    def end(self, key, output, failed=False, code=None):
        call = self.pending.pop(key, None)
        if not call:
            return
        identity, masked = call
        value = _plain(output)
        if masked or _SECRET.search(value):
            value = _MASK
        result = {'error' if failed else 'output': value[:_LIMIT]}
        if len(value) > _LIMIT:
            result['truncated'] = True
        if type(code) is int:
            result['exit_code'] = code
        self.complete(*identity, json.dumps(result, ensure_ascii=False))

    def observe(self, line):
        event = json.loads(line)
        if not isinstance(event, dict) or event.get('parent_tool_use_id'):
            return
        kind = event.get('type')
        part = event.get('part') or {}
        session = event.get('session_id') or event.get('sessionID') or part.get('sessionID')
        if session:
            if self.session and self.session != session:
                return
            self.session = session
        if kind in ('assistant', 'user'):
            content = (event.get('message') or {}).get('content')
            if not isinstance(content, list):
                return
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
            if tool == 'command_execution':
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
                observer = _Observer(_Calls(agent.tool_start_callback, agent.tool_complete_callback))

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
