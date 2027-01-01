import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/activity_view.dart';
import 'package:hermes_screens/design.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/hermes_activity.dart';
import 'package:hermes_screens/library.dart';

const worker = <String, dynamic>{
  'kind': 'managed',
  'title': 'Compile sources',
  'profile': 'team A',
  'session_id': 'test',
  'work_id': 'first',
};
const event = <String, dynamic>{
  'type': 'tool.start',
  'seq': 1,
  'payload': {
    'tool_call_id': 't1',
    'name': 'terminal',
    'args': {'command': 'git status -- private-path'},
    'context': 'private-preview',
  },
};

class _Gateway implements Rpc {
  @override
  bool closed = false;
  int reads = 0;
  bool finish = false;
  @override
  Future<Json> call(
    String method,
    String profile, [
    Json extra = const {},
  ]) async {
    expectSync(method, 'session.events.since');
    expectSync(profile, 'team A');
    expectSync(extra['session_id'], 'test');
    reads++;
    if (finish) {
      return {
        'latest_seq': 2,
        'epoch': 'test',
        'events': [
          {
            'type': 'tool.complete',
            'seq': 2,
            'payload': {
              'name': 'terminal',
              'tool_id': 't1',
              'result': 'done',
              'is_error': false,
            },
          },
        ],
      };
    }
    return {
      'latest_seq': 1,
      'epoch': 'test',
      'events': [event],
    };
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Api extends Hermes {
  _Api() : super(Uri.parse('https://host.test:9120'), 'pin', {}, (_) async {});
  final rpc = _Gateway();
  List<Json> rows = [worker];
  final pages = <Json>[];
  int checks = 0, details = 0;
  Problem? error;
  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    expectSync(post, isFalse);
    expectSync(body, isNull);
    if (path == '/api/hermes/update/active-work') {
      checks++;
      if (error != null) throw error!;
      return {'active_work': rows};
    }
    if (path.startsWith('/api/profiles/sessions?')) {
      return {
        'sessions': [
          {
            'id': 'test',
            'profile': 'team A',
            'title': 'Earlier task',
            'ended_at': 100,
            'source': 'cron',
          },
        ],
      };
    }
    final uri = Uri.parse(path);
    expectSync(uri.queryParameters['profile'], 'team A');
    if (uri.path.endsWith('/messages/33')) {
      return {
        'session_id': 'test',
        'profile': 'team A',
        'message': {
          'id': 33,
          'role': 'tool',
          'tool_call_id': 'saved',
          'content': 'complete saved output',
        },
      };
    }
    if (uri.path.endsWith('/messages')) {
      expectSync(uri.queryParameters['inline_images'], 'false');
      if (pages.isNotEmpty) {
        return {
          'profile': 'team A',
          'session_id': 'test',
          ...pages.removeAt(0),
        };
      }
      return {
        'profile': 'team A',
        'session_id': 'test',
        'messages': [
          {'role': 'user', 'content': 'Compile the latest version'},
          {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 't1',
                'function': {'name': 'terminal'},
              },
              {
                'id': 't2',
                'function': {
                  'name': 'read_file',
                  'arguments': '{"path":"/private-dir/test.dart"}',
                },
              },
            ],
          },
        ],
      };
    }
    details++;
    expectSync(uri.path, '/api/sessions/test');
    return {
      'id': 'test',
      'profile': 'team A',
      'source': 'cron',
      'last_activity_description': 'Waiting for provider response',
      'tool_call_count': 4,
      'preview': 'private-preview',
    };
  }

  @override
  Future<Rpc> gateway() async => rpc;
}

Server _server(_Api api) {
  final s = Server('Example', api.url, 'pin', () {});
  s.api.close();
  s.api = api;
  s.locked = false;
  addTearDown(api.close);
  return s;
}

Widget page(Server s) => MaterialApp(
  theme: screensTheme,
  home: ActivityView(servers: {s: s.label}),
);

void main() {
  test('ordinary activity stays visible around sensitive lines', () {
    const title = 'Check password reset and cookie banner token count';
    expect(WorkItem({...worker, 'title': title}).title, title);
    const command = 'curl "https://example.test/items?page=1&sort=date"';
    expect(ToolText.parse({'command': command})?.command, command);
    const lines = 'running tests\nDB_PASSWORD=dummy\npassed';
    expect(
      ToolText.parse({'output': lines})?.display,
      'running tests\n[Sensitive value hidden]\npassed',
    );
    for (final sensitive in [
      'token: |\ndummy',
      '--token\ndummy',
      'password="one\ndummy"',
      'curl -u dummy https://example.test',
      'mysql -pdummy',
    ]) {
      expect(ToolText.parse(sensitive)?.display, isNot(contains('dummy')));
    }
  });

  testWidgets(
    'copy buttons copy only their own payload, without UI formatting',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1024, 800);
      addTearDown(t.view.reset);
      final clipboard = <String>[];
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add(call.arguments['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final api = _Api();
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      await t.tap(find.text('git status'));
      await t.pumpAndSettle();
      expect(clipboard, isEmpty);
      await t.tap(find.byTooltip('Copy command'));
      api.rpc.finish = true;
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Copy result'));
      await t.pumpAndSettle();
      expect(clipboard, ['git status -- private-path', 'done']);
      await t.pumpWidget(const SizedBox());
    },
  );

  test('command copying separates masked parameters and preserves spaces', () {
    final parsed = ToolText.parse({
      'cwd': '/tmp',
      'command': 'git diff  --stat "lib/*.dart"\n',
      'token': 'do-not-show',
    })!;
    expect(parsed.command, 'git diff  --stat "lib/*.dart"\n');
    expect(parsed.parameters, contains('/tmp'));
    expect(parsed.parameters, isNot(contains('git diff')));
    expect(parsed.parameters, isNot(contains('do-not-show')));
    expect(
      ToolText.parse({'cmd': 'run --password hidden'})!.command,
      '[Sensitive value hidden]',
    );
    expect(ToolText.parse({'cmd': 'whoami'}, limit: 4)!.command, isNull);
  });

  testWidgets('phone moves between tasks with fresh collapsed commands', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 680);
    addTearDown(t.view.reset);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(375, 780);
    addTearDown(t.view.reset);
    final api = _Api()
      ..rows = [
        worker,
        {...worker, 'work_id': 'other', 'title': 'Check build'},
      ];
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    await t.tap(find.text('Compile sources'));
    await t.pumpAndSettle();
    await t.tap(find.text('git status'));
    await t.pumpAndSettle();
    expect(find.textContaining('private-path'), findsOneWidget);
    await t.tap(find.byTooltip('Next task'));
    await t.pumpAndSettle();
    expect(find.text('Check build'), findsOneWidget);
    expect(find.textContaining('private-path'), findsNothing);
    await t.tap(find.byTooltip('Previous task'));
    await t.pumpAndSettle();
    expect(find.text('Compile sources'), findsOneWidget);
    expect(find.text('git status'), findsOneWidget);
    expect(find.textContaining('private-path'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a scrolled timeline holds its place and returns to new events', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1030, 560);
    addTearDown(t.view.reset);
    final api = _Api();
    api.pages.add({
      'messages': [
        {'role': 'user', 'content': 'Check changes'},
        {
          'role': 'assistant',
          'tool_calls': [
            for (int i = 0; i < 12; i++)
              {
                'id': 'old$i',
                'function': {
                  'name': 'read_file',
                  'arguments': {'path': '/tmp/file$i'},
                },
              },
          ],
        },
      ],
    });
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    final list = find.byKey(const ValueKey('steps'));
    await t.drag(list, const Offset(0, -230));
    await t.pumpAndSettle();
    final before = t.getTopLeft(find.text('file6'));
    api.rpc.finish = true;
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('file6')), before);
    await t.tap(find.text('New activity'));
    await t.pumpAndSettle();
    expect(find.text('New activity'), findsNothing);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.text('done'), findsNothing);
    await t.tap(find.text('git status'));
    await t.pumpAndSettle();
    expect(find.text('done'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  test('saved tool output is matched to its call and large results load by message ID', () async {
    final api = _Api();
    addTearDown(api.close);
    api.pages.add({
      'messages': [
        {'role': 'user', 'content': 'Try the edit'},
        {
          'role': 'assistant',
          'tool_calls': [
            {
              'id': 'saved',
              'function': {
                'name': 'patch',
                'arguments': {
                  'path': '/demo/app.dart',
                  'old_string': 'apple',
                  'new_string': 'pear',
                },
              },
            },
            {
              'id': 'other',
              'function': {
                'name': 'terminal',
                'arguments': {'command': 'pwd'},
              },
            },
          ],
        },
        {'role': 'tool', 'id': 42, 'tool_call_id': 'other', 'content': '/demo'},
        {
          'role': 'tool',
          'id': 33,
          'tool_call_id': 'saved',
          'content': 'partial',
          'content_truncated': true,
        },
      ],
    });
    final work = WorkItem(worker);
    final data = await WorkDetails.load(api, work);
    expect(data.tools.first.output?.text, '/demo');
    final patch = data.tools.last;
    expect(patch.input?.text, contains('/demo/app.dart'));
    expect(patch.input?.text, contains('new_string  pear'));
    expect(patch.output?.truncated, isTrue);
    expect((await patch.readResult(api, work)).text, 'complete saved output');
    final wrong = WorkStep(
      'other',
      WorkStepState.recorded,
      key: 'other',
      resultId: 33,
    );
    await expectLater(wrong.readResult(api, work), throwsFormatException);
  });

  test('sensitive arguments are masked and partial responses are labelled', () {
    final parsed = ToolText.parse({
      'token': 'private-value',
      'path': '/demo/path',
      'command': 'run --password private-value',
    });
    expect(parsed?.text, isNot(contains('private-value')));
    expect(parsed?.text, contains('/demo/path'));
    expect(
      ToolText.parse('{"output":"abc","truncated":true}')?.truncated,
      true,
    );
  });

  test(
    'collapsed worker summary drops private data and resets for the next turn',
    () async {
      final feed = WorkFeed(summaryOnly: true);
      final item = WorkItem(worker);
      await feed.read(
        item,
        (_) async => {
          'epoch': 'e',
          'latest_seq': 1,
          'events': [event],
        },
      );
      expect(feed.latestTool?.description, 'terminal  ·  git status');
      expect(feed.latestTool?.input, isNull);
      await feed.read(
        item,
        (_) async => {
          'epoch': 'e',
          'latest_seq': 2,
          'events': [
            {
              'seq': 2,
              'type': 'tool.complete',
              'payload': {'tool_id': 't1', 'result': 'private-output'},
            },
          ],
        },
      );
      expect(feed.latestTool?.output, isNull);
      expect(feed.latestTool?.state, WorkStepState.completed);
      await feed.read(
        item,
        (_) async => {
          'epoch': 'e',
          'latest_seq': 3,
          'events': [
            {'seq': 3, 'type': 'message.start'},
          ],
        },
      );
      expect(feed.latestTool, isNull);
    },
  );
  testWidgets('expanded live command receives its result in place', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(900, 1200);
    addTearDown(t.view.reset);

    final api = _Api();
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    expect(find.text('Expand tools'), findsNothing);
    expect(find.text('Compile sources'), findsNWidgets(2));
    expect(find.textContaining('private-'), findsNothing);
    await t.tap(find.text('git status'));
    await t.pumpAndSettle();
    expect(find.textContaining('git status -- private-path'), findsOneWidget);
    expect(find.textContaining('Awaiting a result'), findsOneWidget);
    api.rpc.finish = true;
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(find.text('done'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    expect(find.textContaining('git status -- private-path'), findsOneWidget);
    expect(find.textContaining('private-preview'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'recent sessions show saved calls and expand on tap without live polling',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(375, 780);
      addTearDown(t.view.reset);
      final api = _Api()..rows = [];
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      await t.tap(find.text('Recent'));
      await t.pumpAndSettle();
      await t.tap(find.text('Earlier task'));
      await t.pumpAndSettle();
      expect(find.text('Read'), findsOneWidget);
      expect(find.textContaining('/private-dir'), findsNothing);
      await t.tap(find.text('Read'));
      await t.pumpAndSettle();
      expect(find.textContaining('/private-dir/test.dart'), findsOneWidget);
      expect(api.rpc.reads, 0);
      await t.pumpWidget(const SizedBox());
    },
  );

  test(
    'latest task and visible reply stay paired across page boundaries',
    () async {
      final api = _Api();
      addTearDown(api.close);
      api.pages.addAll([
        {
          'messages': [
            {
              'role': 'assistant',
              'display_content': 'Testing now',
              'content': 'raw',
            },
            {'role': 'assistant', 'display_kind': 'hidden', 'content': 'skip'},
            {'role': 'tool', 'content': 'result'},
            {
              'role': 'assistant',
              'content': [
                {'type': 'thinking', 'text': 'skip'},
              ],
            },
          ],
          'pagination': {'has_more': true, 'next_cursor': 'next-page'},
        },
        {
          'messages': [
            {'role': 'user', 'content': 'old request'},
            {'role': 'assistant', 'content': 'old reply'},
            {
              'role': 'user',
              'content': 'handoff\n# Kanban task Q-1: Check build\n\nWorkspace: hidden\n## Body\nRun the test suite.\n\n## Comment thread\nPrevious work',
            },
          ],
        },
      ]);
      final data = await WorkDetails.load(api, WorkItem(worker));
      expect(
        data.request,
        'Kanban task Q-1: Check build\n\nRun the test suite.',
      );
      expect(data.reply, 'Testing now');
      expect(api.pages, isEmpty);
    },
  );

  test(
    'work identities separate sibling delegations and hide process arguments',
    () {
      expect(
        WorkItem(worker).id,
        isNot(WorkItem({...worker, 'work_id': 'second'}).id),
      );
      expect(
        WorkItem(worker).id,
        isNot(WorkItem({...worker, 'session_id': 'new'}).id),
      );
      expect(
        WorkItem({'kind': 'process', 'title': 'flutter test -- private-input'})
            .title,
        'Background process · flutter test',
      );
      expect(
        WorkItem({...worker, 'title': 'URL with ?token=hidden'}).title,
        'Details hidden',
      );
      expect(WorkItem({...worker, 'session_id': '..'}).hasSession, isFalse);
    },
  );

  test('replay negotiates epoch, collapses duplicate events and resets after restart', () async {
    final feed = WorkFeed();
    final work = WorkItem(worker);
    await feed.read(work, (args) async {
      if (!args.containsKey('replay_epoch')) {
        return {'truncated': true, 'epoch': 'a', 'latest_seq': 1, 'events': []};
      }
      expect(args['last_seen'], 0);
      expect(args['replay_epoch'], 'a');
      return {
        'latest_seq': 1,
        'epoch': 'a',
        'events': [event],
      };
    });
    expect(feed.steps.single.description, 'terminal  ·  git status');
    expect(feed.gap, false);
    await feed.read(work, (args) async {
      expect(args['last_seen'], 1);
      return {
        'latest_seq': 4,
        'epoch': 'a',
        'events': [
          event,
          {
            'type': 'tool.complete',
            'seq': 2,
            'payload': {
              'tool_id': 't1',
              'is_error': true,
              'result': 'private-result',
            },
          },
          {
            'type': 'message.delta',
            'seq': 3,
            'payload': {'text': 'private-message'},
          },
          {'type': 'message.delta', 'seq': 4},
        ],
        'open_requests': [{}],
      };
    });
    expect(feed.needsInput, true);
    expect(feed.steps.length, 2);
    expect(feed.steps.last.state, WorkStepState.failed);
    expect(feed.steps.last.target, 'git status');
    expect(feed.steps.last.input?.text, contains('git status -- private-path'));
    expect(feed.steps.last.output?.text, 'private-result');
    await feed.read(
      work,
      (args) async => {
        'epoch': 'b',
        'latest_seq': 1,
        'events': [
          {'type': 'message.start', 'seq': 1},
        ],
      },
    );
    expect(feed.steps.single.name, 'Turn started');
    expect(feed.gap, true);
    expect(feed.needsInput, false);
  });

  test('large event streams stay bounded and expose replay gaps', () async {
    final feed = WorkFeed();
    await feed.read(WorkItem(worker), (args) async {
      if (args['last_seen'] == 0) {
        return {
          'epoch': 'r',
          'latest_seq': 100,
          'truncated': true,
          'events': [],
        };
      }
      expect(args['last_seen'], 36);
      return {
        'epoch': 'r',
        'latest_seq': 100,
        'events': [
          for (int i = 37; i <= 100; i++)
            {
              'seq': i,
              'type': 'tool.complete',
              'payload': {
                'name': 'read_file',
                'args': {'path': '/dir/file$i'},
              },
            },
        ],
      };
    });
    expect(feed.steps.length, 32);
    expect(feed.steps.first.target, 'file100');
    expect(feed.gap, true);
  });

  testWidgets(
    'phone shows live tasks without screens, polls only open detail, and pauses when hidden',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(340, 780);
      addTearDown(t.view.reset);

      final api = _Api();
      final s = _server(api);
      await t.pumpWidget(page(s));
      await t.pumpAndSettle();
      expect(find.text('Compile sources'), findsOneWidget);
      expect(find.text('Terminal · git status'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      expect(api.rpc.reads, 1);
      await t.tap(find.text('Compile sources'));
      await t.pumpAndSettle();
      expect(find.text('git status'), findsOneWidget);
      expect(find.text('test.dart'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.tap(find.text('Terminal'));
      await t.pumpAndSettle();
      expect(find.text('git status -- private-path'), findsOneWidget);
      expect(find.textContaining('/private-dir'), findsNothing);
      expect(find.text('Compile the latest version'), findsNothing);
      expect(find.textContaining('private-preview'), findsNothing);
      await t.tap(find.text('Brief'));
      await t.pumpAndSettle();
      expect(find.text('Compile the latest version'), findsOneWidget);
      await t.tap(find.text('Steps'));
      await t.pumpAndSettle();
      final afterBrief = api.rpc.reads;
      expect(afterBrief, greaterThanOrEqualTo(2));
      await t.pump(const Duration(seconds: 1));
      expect(api.rpc.reads, afterBrief + 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump(const Duration(seconds: 20));
      expect(api.checks, 1);
      expect(api.rpc.reads, afterBrief + 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.idle();
      await t.pumpAndSettle();
      expect(api.checks, 2);
      api.rows = [];
      await t.pump(const Duration(seconds: 8));
      await t.pumpAndSettle();
      expect(find.textContaining('No longer reported'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('No active work reported'), findsOneWidget);
      final reads = api.rpc.reads;
      await t.pump(const Duration(seconds: 3));
      expect(api.rpc.reads, reads);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 10));
      expect(api.checks, 3);
    },
  );

  testWidgets(
    'failed refresh is stale, access loss clears old work, locked server stays visible',
    (t) async {
      final api = _Api();
      final s = _server(api);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(375, 780);
      addTearDown(t.view.reset);
      final other = _server(_Api())..locked = true;
      await t.pumpWidget(
        MaterialApp(
          home: ActivityView(servers: {s: 'Online', other: 'Locked'}),
        ),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('Sign in from'), findsOneWidget);
      api.error = const Problem('private-raw-error', 500);
      await t.pump(const Duration(seconds: 8));
      await t.pumpAndSettle();
      expect(find.textContaining('Showing the last report'), findsOneWidget);
      expect(find.text('Compile sources'), findsOneWidget);
      expect(find.text('Running'), findsNothing);
      api.error = const Problem('private-raw-error', 401);
      await t.pump(const Duration(seconds: 8));
      await t.pumpAndSettle();
      expect(find.text('Compile sources'), findsNothing);
      expect(find.textContaining('Sign in again'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('workers sharing a session hydrate once and can be filtered', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(375, 780);
    addTearDown(t.view.reset);
    final api = _Api()
      ..rows = [
        worker,
        {
          ...worker,
          'work_id': 'second',
          'title': 'Check build',
          'waiting_for_user': true,
        },
      ];
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    expect(api.details, 1);
    await t.tap(find.textContaining('Needs input  1'));
    await t.pumpAndSettle();
    expect(find.text('Compile sources'), findsNothing);
    expect(find.text('Check build'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'other');
    await t.pumpAndSettle();
    expect(find.text('No matching work'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
