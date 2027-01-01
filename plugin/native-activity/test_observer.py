"""Run with python3 -B test_observer.py. Uses only synthetic native events."""
import importlib.util
import json
from pathlib import Path
import statistics
import threading
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('observer', Path(__file__).with_name('__init__.py'))
observer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(observer)


def event(kind, **fields):
    return json.dumps(dict(type=kind, **fields))


class Agent:
    def __init__(self):
        self.events = []
        self.session_id = 's'

    def tool_start_callback(self, *args):
        self.events.append(('start', *args))

    def tool_complete_callback(self, *args):
        self.events.append(('end', *args))


class Checks(unittest.TestCase):
    def setUp(self):
        self.agent = Agent()
        self.calls = observer._Calls(self.agent.tool_start_callback, self.agent.tool_complete_callback)
        observer._OWNERS[self.agent] = 's'
        self.enterContext(patch.object(observer, '_agent', return_value=self.agent))

    def test_scoped_calls(self):
        def send(role, block, session='root'):
            self.calls.observe(event(role, message={'content': [block]}, session_id=session))
        send('assistant', dict(type='thinking', text='skip'))
        send('assistant', dict(type='tool_use', id='abc', name='Edit', input={'file_path': 'file.txt',
             'old_string': 'old', 'new_string': 'new'}))
        send('user', dict(type='tool_result', tool_use_id='abc', content='skip'), 'other')
        send('user', dict(type='tool_result', tool_use_id='abc', content=[dict(type='text', text='edited')]))
        start, end = self.agent.events
        self.assertEqual(start[1:4], end[1:4])
        self.assertEqual(start[3]['new_string'], 'new')
        self.assertEqual(json.loads(end[4]), {'output': 'edited'})
        self.assertNotIn('skip', repr(self.agent.events))

    def test_providers_and_masking(self):
        for kind in ['started', 'completed']:
            self.calls.observe(event('item.' + kind, item=dict(id='1', type='command_execution',
                       command='git status -- app', aggregated_output='unchanged', exit_code=0)))
        self.calls.observe(event('tool_use', part={'type': 'tool', 'callID': '2', 'tool': 'read',
            'state': {'status': 'completed', 'input': {'path': '/tmp/.env'}, 'output': 'skip'}}))
        self.calls.observe(event('tool_use', part={'type': 'tool', 'callID': '3', 'tool': 'bash',
            'state': {'status': 'error', 'input': {'command': 'run --token skip'}, 'error': 'skip'}}))
        self.calls.observe(event('item.completed', item=dict(type='file_change',
                                changes=[dict(kind='edit', path='src/a')])))
        self.assertEqual(len(self.agent.events), 8)
        text = repr(self.agent.events)
        self.assertIn('git status -- app', text)
        self.assertIn('unchanged', text)
        self.assertIn('src/a', text)
        self.assertNotIn('skip', text)
        self.assertNotIn('/tmp/.env', text)

    def test_mask_token_prefixes_in_results(self):
        for separator in ('_', '-'):
            value = separator.join(('github', 'pat', 'syntheticvalue'))
            self.calls.begin('read', 'Read', {'path': 'sample.txt'})
            self.calls.end('read', value)
            self.assertEqual(json.loads(self.agent.events[-1][4])['output'], observer._MASK)

    def test_normal_commands_and_results_survive(self):
        examples = [
            "rg 'token|password|credential' tests",
            'git log -pHEAD -- tests/password_reset.py',
            'find src -name "*.dart" -print',
            'curl "https://example.test/items?page=1&sort=date"',
            'head .env.example',
        ]
        result = 'cookie banner OK\nToken count 52\n' + 'a4' * 32
        for cmd in examples:
            self.calls.begin('tool', 'Bash', {'command':cmd})
            self.calls.end('tool',result)
            self.assertEqual(self.agent.events[-2][3]['command'],cmd)
            self.assertEqual(json.loads(self.agent.events[-1][4])['output'],result)

    def test_preserve_adjacent_lines_and_protect_echoes(self):
        self.assertEqual(observer._redact("test passed\nDB_PASSWORD=dummy\nexit 0"),
                         "test passed\n" + observer._MASK + "\nexit 0")
        for example in ('token: |\ndummy', 'password="one\ndummy"', '--token\ndummy',
                        'curl -u dummy https://example.test', 'mysql -pdummy'):
            self.assertNotIn('dummy', observer._redact(example))
        self.calls.begin('tool','Bash',{'command':'client --token dummy','cwd':'project'})
        self.calls.end('tool','dummy')
        self.assertEqual(self.agent.events[-2][3]['cwd'],'project')
        self.assertNotIn('dummy',repr(self.agent.events))

    def test_unchanged_if_monitor_fails(self):
        def run(*, on_event):
            return on_event('example')
        wrapped = observer._wrap(run)
        with patch.object(observer, '_Observer', side_effect=RuntimeError):
            self.assertEqual(wrapped(on_event=str.upper), 'EXAMPLE')
        with patch.object(observer._Observer, 'offer', side_effect=ValueError):
            self.assertEqual(wrapped(on_event=str.upper), 'EXAMPLE')
        with self.assertRaisesRegex(ValueError, 'upstream'):
            wrapped(on_event=lambda _: (_ for _ in ()).throw(ValueError('upstream')))
        self.agent.session_id = 'other'
        original = str.upper
        self.assertIs(observer._wrap(lambda *, on_event: on_event)(on_event=original), original)

    def test_saturated(self):
        pause = threading.Event()
        started = threading.Event()
        def slow(_):
            started.set()
            pause.wait(4)
        self.calls.observe = slow
        sink = observer._Observer(self.calls)
        try:
            sink.offer('ignored')
            self.assertTrue(started.wait(1))
            now = time.monotonic()
            for _ in range(5000):
                sink.offer('ignored')
            self.assertLess(time.monotonic() - now, 1)
            self.assertEqual(sink.lines.qsize(), observer._QUEUE)
        finally:
            sink.closed = True
            pause.set()

    def test_only_visible_native_messages_ride_actual_calls(self):
        for line in [
            event('text', part={'type': 'text', 'text': 'First', 'sessionID': 'root'}),
            event('text', part={'type': 'text', 'text': 'skip', 'sessionID': 'other'}),
            event('text', part={'type': 'reasoning', 'text': 'skip'}),
            event('assistant', message={'content': [{'type': 'thinking', 'text': 'skip'},
                {'type': 'text', 'text': 'skip', 'hidden': True},
                {'type': 'text', 'text': 'Second'}]}),
            event('assistant', parent_tool_use_id='child', message={'content': 'skip'}),
            event('assistant', message={'role': 'user', 'content': 'skip'}),
            event('assistant', message={'content': 'password=skip'}),
            event('assistant', message={'content': '<analysis>skip</analysis>'}),
            event('item.completed', item={'type': 'reasoning', 'text': 'skip'}),
            event('item.completed', item={'type': 'agent_message', 'text': 'Third'}),
            event('item.completed', item={'type': 'agent_message', 'text': 'Third'}),
            json.dumps({'event': 'step_update', 'step_update': {'step_type': 'agent_response',
                       'state': 'DONE', 'response': 'Fourth'}}),
        ]:
            self.calls.observe(line)
        self.assertEqual(self.agent.events, [])
        for i in range(10):
            self.calls.begin(str(i), 'Read', {'path': 'a.txt'})
            self.calls.end(str(i), 'data')
        self.assertEqual(len(self.agent.events), 20)
        for i, record in enumerate(self.agent.events[::2]):
            self.assertEqual(record[3].get('_screenrobin_messages'),
                             ['First', 'Second', 'Third', 'Fourth'] if i in (0, 8) else None)
        self.assertNotIn('skip', repr(self.agent.events))

    def test_task_notes_are_scoped_and_limited(self):
        self.calls.begin('1', 'mcp_tool_use', {'name': 'hermes-tools_kanban_comment',
                         'arguments': {'body': 'Note', 'headers': 'skip'}})
        self.calls.begin('2', 'mcp__hermes-tools__kanban_complete', {'summary': 'Done', 'result': 'password=skip'})
        self.calls.begin('3', 'http', {'body': 'skip', 'summary': 'skip'})
        self.assertEqual(self.agent.events[0][3]['body'], 'Note')
        self.assertEqual(self.agent.events[1][3]['summary'], 'Done')
        self.assertNotIn('skip', repr(self.agent.events))
        for i in range(20):
            self.calls.say(str(i) + 'x'*5000)
        self.assertLessEqual(sum(map(len, self.calls.messages)), 4096)

    def test_retained_history_is_filtered_and_paginated(self):
        import sys
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            history = observer._History('abc')
            history._open_at(home)
            self.calls.history = history
            self.calls.say('Checking the example.')
            self.calls.say('<think>skip</think>')
            for i in range(75):
                self.calls.begin(str(i), 'terminal', {'command': 'read ' + str(i)})
                self.calls.end(str(i), 'password=skip')
            history.close()
            self.assertFalse(history.disabled)
            files = list((home / 'screenrobin-history').glob('*.sqlite'))
            self.assertEqual(len(files), 1)
            self.assertEqual(files[0].stat().st_mode & 0o077, 0)
            self.assertNotIn(b'skip', files[0].read_bytes())
            api = Path(__file__).parent / 'dashboard/plugin_api.py'
            spec = importlib.util.spec_from_file_location('history_api', api)
            module = importlib.util.module_from_spec(spec)
            from unittest.mock import MagicMock
            with patch.dict(sys.modules, {'fastapi': MagicMock()}):
                spec.loader.exec_module(module)
            data = []
            cursor = 0
            while True:
                batch, cursor = module._page(home, 'abc', cursor)
                self.assertLessEqual(len(batch), 32)
                data.extend(batch)
                if cursor is None:
                    break
            self.assertEqual(len(data), 76)
            self.assertEqual(data[-1]['message'], 'Checking the example.')
            self.assertEqual(data[0]['args'], {'command': 'read 74'})
            self.assertTrue(all(row['result'] for row in data[:-1]))
            self.assertEqual(module._page(home, 'other', 0), ([], None))

    def test_history_failure_does_not_change_live_events(self):
        history = observer._History('test')
        self.calls.history = history
        with patch.object(history, '_open', side_effect=OSError):
            self.calls.begin('1','Read',{'path':'sample'})
            self.calls.end('1','sample')
        self.assertTrue(history.disabled)
        self.assertEqual(len(self.agent.events), 2)

    def test_cost(self):
        data = [event('text', part={'type': 'text', 'text': 'sample'}) for _ in range(5000)]
        def read(*, on_event):
            return [on_event(x) for x in data]
        wrapped = observer._wrap(read)
        def run(fn):
            now = time.monotonic_ns()
            result = fn(on_event=len)
            duration = time.monotonic_ns() - now
            self.assertEqual(result, list(map(len, data)))
            return duration
        baseline = statistics.median(run(read) for _ in range(7))
        monitored = statistics.median(run(wrapped) for _ in range(7))
        print('Median added time per offered line (µs)', round((monitored-baseline)/len(data)/1e3, 2))


if __name__ == '__main__':
    unittest.main()
