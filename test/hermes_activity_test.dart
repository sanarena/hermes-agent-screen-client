import 'package:flutter/material.dart';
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
    final uri = Uri.parse(path);
    expectSync(uri.queryParameters['profile'], 'team A');
    if (uri.path.endsWith('/messages')) {
      expectSync(uri.queryParameters['inline_images'], 'false');
      if (pages.isNotEmpty)
        return {
          'profile': 'team A',
          'session_id': 'test',
          ...pages.removeAt(0),
        };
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
      await t.binding.setSurfaceSize(const Size(340, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final api = _Api();
      final s = _server(api);
      await t.pumpWidget(page(s));
      await t.pumpAndSettle();
      expect(find.text('Compile sources'), findsOneWidget);
      expect(find.text('Waiting for provider response'), findsOneWidget);
      expect(api.rpc.reads, 0);
      await t.tap(find.text('Compile sources'));
      await t.pumpAndSettle();
      expect(find.text('terminal  ·  git status'), findsOneWidget);
      expect(find.text('read_file  ·  test.dart'), findsOneWidget);
      expect(find.text('Compile the latest version'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      expect(api.rpc.reads, 1);
      await t.pump(const Duration(seconds: 2));
      expect(api.rpc.reads, 2);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      await t.pump(const Duration(seconds: 20));
      expect(api.checks, 1);
      expect(api.rpc.reads, 2);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.idle();
      await t.pumpAndSettle();
      expect(api.checks, 2);
      api.rows = [];
      await t.pump(const Duration(seconds: 8));
      await t.pumpAndSettle();
      expect(find.text('No longer reported'), findsOneWidget);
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
    await t.tap(find.byType(FilterChip));
    await t.pumpAndSettle();
    expect(find.text('Compile sources'), findsNothing);
    expect(find.text('Check build'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'other');
    await t.pumpAndSettle();
    expect(find.text('No matching work'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
