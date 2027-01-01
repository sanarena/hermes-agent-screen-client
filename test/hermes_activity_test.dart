import 'dart:async';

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
  final List<Json> extraEvents = [];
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
    if (extraEvents.isNotEmpty) {
      return {
        'epoch': 'test',
        'latest_seq': 1 + extraEvents.length,
        'events': [event, ...extraEvents],
      };
    }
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
  int checks = 0, details = 0, boardReads = 0;
  Json? board;
  Future<Json> Function(String)? archive;
  Problem? error;
  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    if (path.startsWith('/api/plugins/native-activity/history?')) {
      if (archive == null) throw const Problem('Missing', 404);
      return archive!(path);
    }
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
    if (path.startsWith('/api/plugins/kanban/tasks/')) {
      expectSync(path, '/api/plugins/kanban/tasks/t_example?board=mobile');
      boardReads++;
      return board ?? (throw const Problem('Missing', 404));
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

Finder get commands => find.byKey(const ValueKey('activity-commands'));
void main() {
  test(
    'recover a full Hermes ring and continue from its high water mark',
    () async {
      final feed = WorkFeed();
      final work = WorkItem(worker);
      final calls = <int>[];
      await feed.read(work, (args) async {
        final seen = args['last_seen'] as int;
        calls.add(seen);
        expect(calls.length, lessThan(10));
        return {
          'epoch': 'r',
          'latest_seq': 1200,
          'truncated': seen < 688,
          'events': [
            if (seen >= 688)
              for (var i = seen + 1; i <= 1200; i++)
                {
                  'type': 'tool.complete',
                  'seq': i,
                  'payload': {'name': 'check', 'tool_id': 'test-$i'},
                },
          ],
        };
      });
      expect(feed.steps.length, 512);
      expect(calls, [0, 1136, 0, 688, 687]);
      await feed.read(work, (args) async {
        expect(args['last_seen'], 1200);
        return {
          'epoch': 'r',
          'latest_seq': 1201,
          'events': [
            {
              'type': 'tool.complete',
              'seq': 1201,
              'payload': {'name': 'check', 'tool_id': 'new'},
            },
          ],
        };
      });
      expect(feed.steps.length, 513);
    },
  );

  test(
    'retain all board comments even when different authors use the same words',
    () async {
      final api = _Api();
      addTearDown(api.close);
      api.board = {
        'task': {'id': 't_example'},
        'comments': [
          for (int i = 1; i <= 65; i++)
            {'author': 'Team $i', 'body': 'Reviewed', 'created_at': i},
        ],
      };
      final posts = await const BoardLink(
        't_example',
        'mobile',
      ).load(api, WorkItem(worker));
      expect(posts.length, 65);
      expect(posts.first.author, 'Team 65');
      expect(posts.last.author, 'Team 1');
    },
  );

  test(
    'a negotiated tail paints before full replay, without a false gap',
    () async {
      final feed = WorkFeed();
      final sizes = <int>[];
      final seen = <int>[];
      await feed.read(WorkItem(worker), (args) async {
        final last = args['last_seen'] as int;
        seen.add(last);
        final cold = args['replay_epoch'] == null;
        return {
          'epoch': 'r',
          'latest_seq': 134,
          'truncated': cold,
          'events': [
            if (!cold)
              for (var i = last + 1; i <= 134; i++)
                {
                  'type': 'tool.complete',
                  'seq': i,
                  'payload': {'tool_id': 'id-$i', 'name': 'read_file'},
                },
          ],
        };
      }, onRecent: () => sizes.add(feed.steps.length));
      expect(sizes, [64]);
      expect(seen, [0, 70, 0]);
      expect(feed.steps.length, 134);
      expect(feed.gap, false);
    },
  );

  test('transcript streams beyond three pages, pairs cross-page tools and stops on a bad cursor', () async {
    final api = _Api();
    addTearDown(api.close);
    final sizes = <int>[];
    for (int i = 0; i < 6; i++) {
      api.pages.add({
        'messages': [
          if (i == 5) {'role': 'user', 'content': 'Run checks'},
          if (i == 1)
            {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'cross',
                  'function': {'name': 'check'},
                },
              ],
            },
          if (i == 0)
            {'role': 'tool', 'tool_call_id': 'cross', 'content': 'confirmed'},
          for (var j = 0; j < 12; j++)
            {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': '$i-$j',
                  'function': {'name': 'check'},
                },
              ],
            },
        ],
        'pagination': {'has_more': i < 5, 'next_cursor': 'next $i'},
      });
    }
    final data = await WorkDetails.load(
      api,
      WorkItem(worker),
      onPage: (page) => sizes.add(page.tools.length),
    );
    expect(sizes, [12, 25, 37, 49, 61]);
    expect(data.tools.length, 73);
    expect(data.request, 'Run checks');
    expect(
      data.tools.singleWhere((s) => s.key == 'cross').output?.text,
      'confirmed',
    );
    for (int i = 0; i < 2; i++) {
      api.pages.add({
        'messages': [],
        'pagination': {'has_more': true, 'next_cursor': 'again'},
      });
    }
    await expectLater(
      WorkDetails.load(api, WorkItem(worker)),
      throwsFormatException,
    );
  });

  testWidgets(
    'a slow archive follows its cursor and merges a live command by id',
    (t) async {
      final api = _Api();
      final hold = Completer<Json>();
      api.archive = (path) async {
        if (path.endsWith('&before=12')) return hold.future;
        return {
          'profile': 'team A',
          'session_id': 'test',
          'before': 12,
          'records': [
            {
              'tool_id': 'native-1',
              'name': 'native.Read',
              'args': {'path': 'sample.dart'},
            },
            {'message': 'I am checking the changelog.'},
          ],
        };
      };
      api.rpc.extraEvents.add({
        'seq': 2,
        'type': 'tool.complete',
        'payload': {
          'name': 'native.Read',
          'tool_id': 'native-1',
          'result': 'done',
        },
      });
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(find.text('3 commands'), findsOneWidget);
      expect(find.text('I am checking the changelog.'), findsOneWidget);
      expect(find.text('Loading earlier activity…'), findsOneWidget);
      hold.complete({
        'profile': 'team A',
        'session_id': 'test',
        'before': null,
        'records': [
          for (int i = 2; i <= 20; i++)
            {'tool_id': 'native-$i', 'name': 'native.Read'},
          {'message': 'Starting checks.'},
        ],
      });
      await t.pumpAndSettle();
      expect(find.text('22 commands'), findsOneWidget);
      expect(find.text('Starting checks.'), findsOneWidget);
      expect(find.text('Loading earlier activity…'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  const handoff =
      'handoff\n# Kanban task t_example: Compile\nWorkspace: scratch @ /kanban/boards/mobile/workspaces/t_example\n## Body\nRun the phone checks.\n## Comment thread\nprivate-raw';
  test(
    'board matches the session, orders updates and excludes unrelated fields',
    () async {
      final api = _Api();
      final work = WorkItem(worker);
      final link = BoardLink.fromRequest(handoff)!;
      expect(link.slug, 'mobile');
      expect(BoardLink.fromRequest('# Kanban task ../x: Wrong'), isNull);
      api.board = {
        'task': {
          'id': 't_example',
          'result': 'Ready',
          'completed_at': 500,
          'status': 'done',
        },
        'comments': [
          {'id': 7, 'author': 'qa', 'body': 'Please review', 'created_at': 330},
          {'task_id': 'other', 'body': 'private-unrelated', 'created_at': 340},
        ],
        'runs': [
          {'id': 3, 'summary': 'Ready', 'ended_at': 500},
          {'id': 2, 'summary': 'First attempt', 'ended_at': 250},
        ],
        'events': [
          {
            'kind': 'owner_admitted',
            'run_id': 3,
            'payload': {'session_id': 'test'},
          },
          {
            'kind': 'commented',
            'run_id': 2,
            'payload': {'comment_id': 7},
          },
          {
            'kind': 'blocked',
            'run_id': 3,
            'created_at': 440,
            'payload': {'reason': 'Need approval'},
          },
          {
            'kind': 'worker_result',
            'created_at': 200,
            'payload': {'last_output': 'password=private-value'},
          },
          {
            'kind': 'ai_metrics',
            'payload': {'reason': 'private-metrics'},
          },
        ],
      };
      final posts = await link.load(api, work);
      expect(posts.map((e) => e.text), [
        'Ready',
        'Need approval',
        'Please review',
        'First attempt',
      ]);
      expect(posts.first.kind, BoardKind.result);
      expect(posts[1].kind, BoardKind.blocked);
      expect(posts[2].author, 'qa');
      expect(posts[2].previous, true);
      await expectLater(
        link.load(api, WorkItem({...worker, 'session_id': 'other'})),
        throwsFormatException,
      );
      api.board = {
        'task': {'id': 'wrong'},
      };
      await expectLater(link.load(api, work), throwsFormatException);
    },
  );

  testWidgets(
    'phone shows board comments and prior runs inline without expanding tools',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(375, 850);
      addTearDown(t.view.reset);
      final api = _Api();
      api.pages.add({
        'messages': [
          {'role': 'user', 'content': handoff},
        ],
      });
      api.board = {
        'task': {'id': 't_example', 'current_run_id': 2},
        'comments': [
          {
            'author': 'Test team',
            'body': 'The **first** pass succeeded.',
            'created_at': 730,
          },
        ],
        'runs': [
          {'id': 1, 'summary': 'Needs a second pass.', 'ended_at': 500},
        ],
      };
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(api.boardReads, 0);
      await t.tap(find.text('Compile sources'));
      await t.pumpAndSettle();
      expect(find.text('Kanban'), findsOneWidget);
      expect(find.text('Test team'), findsOneWidget);
      expect(
        find.text('The first pass succeeded.', findRichText: true),
        findsWidgets,
      );
      expect(find.text('Earlier run'), findsOneWidget);
      expect(find.text('Needs a second pass.'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      expect(api.boardReads, 1);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('missing board keeps the brief and tool activity available', (
    t,
  ) async {
    final api = _Api();
    api.pages.add({
      'messages': [
        {'role': 'user', 'content': handoff},
      ],
    });
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    expect(find.text('Tool activity'), findsOneWidget);
    expect(find.text('Run the phone checks.'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    expect(find.text('Kanban updates unavailable.'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a quiet worker shows readable activity and output until a reply arrives',
    (t) async {
      final api = _Api();
      api.rpc.extraEvents.add({
        'type': 'tool.complete',
        'seq': 2,
        'payload': {
          'name': 'terminal',
          'tool_id': 't1',
          'result': '{"output":"All browser checks passed.","exit_code":0}',
        },
      });
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(find.text('Tool activity'), findsOneWidget);
      expect(find.textContaining('Ran git status.'), findsOneWidget);
      expect(find.text('Output · git status'), findsOneWidget);
      expect(find.text('All browser checks passed.'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      api.rpc.extraEvents.add({
        'seq': 3,
        'type': 'message.complete',
        'payload': {'text': 'Ready for review.'},
      });
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(find.text('Ready for review.'), findsOneWidget);
      expect(find.text('Tool activity'), findsNothing);
      expect(find.text('All browser checks passed.'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'native updates survive a replay gap and are separate from command arguments',
    (t) async {
      final api = _Api();
      api.rpc.extraEvents.addAll([
        for (final seq in [77, 78])
          {
            'type': seq == 77 ? 'tool.start' : 'tool.complete',
            'seq': seq,
            'payload': {
              'name': 'native.Bash',
              'tool_id': 'native-abc-2',
              'args': {
                'command': 'flutter test',
                '_screenrobin_messages': [
                  'Checking the layout.',
                  '<think>skip</think>',
                ],
              },
              'result': 'done',
            },
          },
      ]);
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(find.text('Checking the layout.'), findsOneWidget);
      expect(find.text('Some earlier events are unavailable.'), findsNothing);
      expect(find.textContaining('skip'), findsNothing);
      expect(find.text('Tool activity'), findsNothing);
      await t.tap(commands);
      await t.pumpAndSettle();
      expect(find.text('flutter test'), findsOneWidget);
      expect(find.textContaining('_screenrobin'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'native task notes are inline and ordinary tool bodies stay collapsed',
    (t) async {
      final api = _Api();
      api.rpc.extraEvents.addAll([
        {
          'seq': 2,
          'type': 'tool.complete',
          'payload': {
            'name': 'native.mcp__hermes-tools__kanban_comment',
            'tool_id': 'native-a',
            'args': {'body': 'Fixed the layout.'},
          },
        },
        {
          'seq': 3,
          'type': 'tool.complete',
          'payload': {
            'name': 'http',
            'args': {'body': 'private-body'},
          },
        },
      ]);
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(find.text('Task update'), findsOneWidget);
      expect(find.text('Fixed the layout.'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  test(
    'native snapshots never enter sidebar state or duplicate saved replies',
    () async {
      final item = WorkItem(worker);
      final full = WorkFeed(), preview = WorkFeed(summaryOnly: true);
      Future<Json> events(Json args) async => {
        'epoch': 'e',
        'latest_seq': 2,
        'events': [
          for (final seq in [1, 2])
            {
              'seq': seq,
              'type': 'tool.complete',
              'payload': {
                'name': 'native.kanban_complete',
                'tool_id': 'native-abc-$seq',
                'args': {
                  'summary': 'Job done',
                  '_screenrobin_messages': ['Working', 'Job done'],
                },
              },
            },
        ],
      };
      await full.read(item, events);
      await preview.read(item, events);
      expect(full.messages(const WorkDetails('', ['Job done'], [])), [
        'Working',
        'Job done',
      ]);
      expect(full.steps.first.note, 'Job done');
      expect(preview.messages(null), isEmpty);
      expect(preview.steps.first.note, isEmpty);
      expect(preview.steps.first.input, isNull);
      await full.read(
        item,
        (_) async => {'epoch': 'new', 'latest_seq': 1, 'events': []},
      );
      expect(full.messages(null), isEmpty);
    },
  );

  test(
    'visible reply segments merge with history and ignore overlap',
    () async {
      final work = WorkItem(worker);
      final feed = WorkFeed();
      final summary = WorkFeed(summaryOnly: true);
      final frames = [
        ('message.start', <String, dynamic>{'turn_id': 'a'}),
        (
          'message.delta',
          {'turn_id': 'a', 'segment': 0, 'text': 'Hi 🌱', 'offset': 0},
        ),
        (
          'message.delta',
          {'turn_id': 'a', 'segment': 0, 'text': 'Hi 🌱 there', 'offset': 0},
        ),
        (
          'message.interim',
          {
            'turn_id': 'a',
            'segment': 0,
            'text': 'Hi 🌱 there',
            'already_streamed': true,
          },
        ),
        (
          'message.delta',
          {'turn_id': 'a', 'segment': 0, 'text': 'old', 'offset': 0},
        ),
        (
          'message.delta',
          {
            'turn_id': 'a',
            'segment': 1,
            'text': '<think>not public</think>',
            'offset': 0,
          },
        ),
        (
          'message.delta',
          {'turn_id': 'a', 'segment': 2, 'text': 'skip', 'hidden': true},
        ),
        (
          'message.delta',
          {'turn_id': 'a', 'segment': 3, 'text': 'Result', 'offset': 0},
        ),
        ('message.complete', {'text': 'Result ready'}),
      ];
      Future<Json> replay(Json args) async => {
        'latest_seq': frames.length,
        'epoch': 'a',
        'events': [
          for (final (i, frame) in frames.indexed)
            {'type': frame.$1, 'seq': i + 1, 'payload': frame.$2},
        ],
      };
      await feed.read(work, replay);
      await summary.read(work, replay);
      expect(summary.messages(null), isEmpty);
      expect(feed.messages(null), ['Hi 🌱 there', 'Result ready']);
      expect(feed.messages(const WorkDetails('', ['Result ready'], [])), [
        'Hi 🌱 there',
        'Result ready',
      ]);
      expect(
        feed.messages(
          const WorkDetails('', ['Hi 🌱 there', 'Result ready'], []),
        ),
        ['Hi 🌱 there', 'Result ready'],
      );
      await feed.read(
        work,
        (_) async => {
          'epoch': 'b',
          'latest_seq': 1,
          'events': [
            {
              'type': 'message.start',
              'seq': 1,
              'payload': {'turn_id': 'new'},
            },
          ],
        },
      );
      expect(feed.messages(null), isEmpty);
    },
  );

  testWidgets('visible reply deltas append without opening the command group', (
    t,
  ) async {
    final api = _Api();
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    api.rpc.extraEvents.add({
      'seq': 2,
      'type': 'message.delta',
      'payload': {'text': 'Found', 'offset': 0},
    });
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(find.text('Found'), findsOneWidget);
    api.rpc.extraEvents.add({
      'seq': 3,
      'type': 'message.delta',
      'payload': {'text': ' the file.', 'offset': 5},
    });
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(find.text('Found the file.'), findsOneWidget);
    expect(find.text('Found'), findsNothing);
    expect(find.textContaining('private-path'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'one disclosure opens all tools and leaves chat text directly on the page',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1024, 1200);
      addTearDown(t.view.reset);
      final api = _Api();
      const text =
          'First line\nSecond line\nThird line\nFourth line\nLast line';
      api.pages.add({
        'messages': [
          {'role': 'user', 'content': 'Check changes'},
          {'role': 'assistant', 'display_content': 'Checking the source.'},
          {
            'role': 'assistant',
            'display_kind': 'hidden',
            'content': 'not for display',
          },
          {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 'old',
                'function': {
                  'name': 'read_file',
                  'arguments': {'path': '/tmp/hello.dart'},
                },
              },
            ],
          },
          {'role': 'assistant', 'content': text},
        ],
      });
      await t.pumpWidget(page(_server(api)));
      await t.pumpAndSettle();
      expect(find.text('2 commands'), findsOneWidget);
      expect(find.text('Checking the source.'), findsOneWidget);
      expect(find.text(text), findsOneWidget);
      expect(find.text('Show more'), findsNothing);
      expect(find.text('not for display'), findsNothing);
      expect(find.text('/tmp/hello.dart'), findsNothing);
      await t.tap(commands);
      await t.pumpAndSettle();
      expect(find.text('git status -- private-path'), findsOneWidget);
      expect(find.text('/tmp/hello.dart'), findsOneWidget);
      expect(find.text(text), findsOneWidget);
      await t.tap(commands);
      await t.pumpAndSettle();
      expect(find.text('/tmp/hello.dart'), findsNothing);
      expect(find.text(text), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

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
      await t.tap(commands);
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
    final api = _Api()
      ..rows = [
        worker,
        {...worker, 'work_id': 'other', 'title': 'Check build'},
      ];
    await t.pumpWidget(page(_server(api)));
    await t.pumpAndSettle();
    await t.tap(find.text('Compile sources'));
    await t.pumpAndSettle();
    await t.tap(commands);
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
    await t.tap(commands);
    await t.pumpAndSettle();
    final list = find.byKey(const ValueKey('steps'));
    await t.drag(list, const Offset(0, -230));
    await t.pumpAndSettle();
    final before = t.getTopLeft(find.text('/tmp/file10'));
    api.rpc.finish = true;
    await t.pump(const Duration(seconds: 1));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('/tmp/file10')), before);
    await t.tap(find.text('New activity'));
    await t.pumpAndSettle();
    expect(find.text('New activity'), findsNothing);
    expect(find.text('Completed'), findsOneWidget);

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
    await t.tap(commands);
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
      expect(find.text('2 commands'), findsOneWidget);
      expect(find.textContaining('/private-dir'), findsNothing);
      await t.tap(commands);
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
      expect(data.earlier, [(true, 'old request'), (false, 'old reply')]);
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

  test('a true overrun finds the earliest retained cursor', () async {
    final feed = WorkFeed();
    await feed.read(WorkItem(worker), (args) async {
      if ((args['last_seen'] as int) < 11) {
        return {
          'epoch': 'r',
          'latest_seq': 100,
          'truncated': true,
          'events': [],
        };
      }
      final last = args['last_seen'] as int;
      return {
        'epoch': 'r',
        'latest_seq': 100,
        'events': [
          for (int i = last + 1; i <= 100; i++)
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
    expect(feed.steps.length, 89);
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
      expect(find.text('2 commands'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.tap(commands);
      await t.pumpAndSettle();
      expect(find.text('git status -- private-path'), findsOneWidget);
      expect(find.textContaining('/private-dir'), findsOneWidget);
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
