import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Gateway implements Rpc {
  @override
  bool closed = false;
  final calls = <String>[];
  final results = <String, Json>{};
  Problem? failure;
  @override
  Future<Json> call(
    String method,
    String profile, [
    Json extra = const {},
  ]) async {
    expect(method, 'display.status');
    calls.add(profile);
    if (failure != null) throw failure!;
    return results[profile]!;
  }

  @override
  void close() => closed = true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Api extends Hermes {
  _Api(Json status)
    : super(Uri.parse('https://host.test:9120'), 'pin', {}, (_) async {}) {
    rpc.results['default'] = status;
  }
  final rpc = _Gateway();
  List<String>? screens = [];
  int requests = 0;
  @override
  Future<List<String>?> live() async => screens;
  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    if (path == '/api/hermes/update/active-work') {
      return {
        'active_work': [
          {'kind': 'cron', 'title': 'Scheduled review'},
        ],
      };
    }
    expect(path, '/api/profiles');
    requests++;
    return {
      'profiles': [
        for (final n in rpc.results.keys) {'name': n},
      ],
    };
  }

  @override
  Future<Rpc> gateway() async => rpc;
}

void main() {
  const idle = {'supported': true, 'installed': true, 'running': false};
  const missing = {'supported': true, 'installed': false, 'running': false};
  late Library library;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'showPreviews': false});
    library = Library(await SharedPreferences.getInstance());
  });
  Future<Server> add(String host, _Api api) async {
    final s = library.add(host, Uri.parse('https://$host.test:9120'), 'pin');
    s.api.close();
    s.api = api;
    s.locked = false;
    await s.refresh();
    return s;
  }

  test(
    'Live screens bypass probes. Empty polls reuse status until manual refresh',
    () async {
      final api = _Api(missing)..screens = ['default'];
      final s = await add('Test', api);
      expect(api.rpc.calls, isEmpty);
      expect(s.running, {'default'});
      api.screens = [];
      await s.refresh(full: false);
      expect(s.running, isEmpty);
      expect(s.screenSupport, ScreenSupport.missing);
      expect(s.unavailable('default'), ScreenSupport.missing);
      api.rpc.results['default'] = idle;
      await s.refresh(full: false);
      expect(api.rpc.calls, ['default']);
      await s.refresh();
      expect(s.screenSupport, ScreenSupport.installed);
      expect(s.unavailable('default'), isNull);
      expect(api.rpc.calls, ['default', 'default']);
    },
  );
  test('A profile without packages does not hide a ready sandbox', () async {
    final api = _Api(missing);
    api.rpc.results['sandbox'] = idle;
    final s = await add('Test', api);
    expect(s.screenSupport, ScreenSupport.installed);
    expect(s.unavailable('default'), ScreenSupport.missing);
    expect(s.unavailable('sandbox'), isNull);
  });
  test(
    'Without the optional plugin all profiles are checked from one listing',
    () async {
      final api = _Api(idle)..screens = null;
      api.rpc.results['second'] = {'running': true};
      final s = await add('Test', api);
      expect(s.running, {'second'});
      expect(api.requests, 1);
      expect(api.rpc.calls, unorderedEquals(['default', 'second']));
    },
  );
  test('Unsupported platforms, old gateways, incomplete responses and errors stay distinct', () async {
    final api = _Api({'supported': false, 'installed': false});
    final s = await add('Test', api);
    expect(s.screenSupport, ScreenSupport.unsupported);
    api.rpc.failure = const Problem('Unknown RPC', -32601);
    await s.refresh();
    expect(s.unavailable('default'), ScreenSupport.unsupported);
    expect(s.error, isNull);
    api.rpc.failure = null;
    api.rpc.results['default'] = {'running': false};
    await s.refresh();
    expect(s.screenSupport, ScreenSupport.unknown);
    api.rpc.failure = const Problem('Gateway disconnected.');
    await s.refresh();
    expect(s.error, 'Gateway disconnected.');
    expect(s.fresh, isFalse);
  });

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label);
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  testWidgets(
    'Fresh installs can learn about Agent Screen before adding any host',
    (t) async {
      await t.pumpWidget(Screens(library));
      await tap(t, 'What is Agent Screen?');
      expect(find.textContaining('its own remote desktop'), findsOneWidget);
      expect(find.textContaining('Install on host'), findsOneWidget);
      expect(find.text('Refresh server'), findsNothing);
      await tap(t, 'Close');
    },
  );

  testWidgets(
    'No available profiles and unsupported hosts have separate guidance',
    (t) async {
      final api = _Api(missing);
      api.rpc.results.clear();
      final s = await add('Test', api);
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      expect(find.text('No profiles available to check.'), findsOneWidget);
      expect(find.text('Agent Screen not installed'), findsNothing);
      api.rpc.results['default'] = {'supported': false, 'installed': false};
      await s.refresh();
      await t.pumpAndSettle();
      expect(find.text('Screens not supported'), findsOneWidget);
      await tap(t, 'Setup guide');
      expect(find.text('Check your server first'), findsOneWidget);
      await tap(t, 'Close');
    },
  );

  testWidgets('Activity opens from a single server without Agent Screen', (
    t,
  ) async {
    await add('Test', _Api(missing));
    await t.pumpWidget(Screens(library));
    await t.pumpAndSettle();
    await tap(t, 'Activity');
    expect(find.text('Hermes activity'), findsOneWidget);
    expect(find.text('Scheduled review'), findsNWidgets(2));
    expect(find.textContaining('No step history'), findsOneWidget);
    expect(find.text('Watch profile screen'), findsNothing);

    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.text('Activity'), findsOneWidget);
  });

  for (final size in [
    const Size(320, 640),
    const Size(428, 926),
    const Size(1120, 800),
  ]) {
    testWidgets(
      'Mixed library, copy commands and recheck installation at $size',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = size;
        addTearDown(t.view.reset);
        final api = _Api(missing);
        await add('Live', _Api(idle)..screens = ['default']);
        await add('Idle', _Api(idle));
        final server = await add('New', api);
        await t.pumpWidget(Screens(library));
        await t.pumpAndSettle();
        Future<void> scrollDown() async {
          if (size.width == 320) {
            await t.drag(find.byType(ListView), const Offset(0, -315));
            await t.pumpAndSettle();
          }
        }

        await scrollDown();
        expect(find.textContaining('Live · Running'), findsOneWidget);
        expect(find.text('Idle'), findsOneWidget);
        expect(find.text('New'), findsOneWidget);
        expect(find.text('No screens running'), findsOneWidget);
        expect(find.text('Agent Screen not installed'), findsOneWidget);
        await tap(t, 'Show all profiles');
        await scrollDown();
        expect(find.byKey(ValueKey((server, 'default'))), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(ValueKey((server, 'default'))),
            matching: find.text('Start & connect'),
          ),
          findsNothing,
        );
        await tap(t, 'How to install');
        expect(find.text('Agent Screen setup'), findsOneWidget);
        String? clipboard;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = call.arguments['text'];
            }
            return null;
          },
        );
        for (final action in ['install', 'status']) {
          final copy = find.byTooltip('Copy $action command');
          await t.ensureVisible(copy);
          await t.pumpAndSettle();
          await t.tap(copy);
          await t.pumpAndSettle();
          expect(clipboard, 'hermes computer-use screen $action');
        }
        api.rpc.results['default'] = idle;
        await tap(t, 'Refresh server');
        expect(find.text('No screens running'), findsNWidgets(2));
        expect(find.text('Agent Screen not installed'), findsNothing);
        if (size.width == 320) {
          await t.drag(find.byType(ListView), const Offset(0, 360));
          await t.pumpAndSettle();
        }
        await tap(t, 'By server');
        await scrollDown();
        expect(find.text('No screens running'), findsNWidgets(2));
        expect(find.byTooltip('Server options'), findsWidgets);
        for (final host in ['New', 'Idle', 'Live']) {
          await t.scrollUntilVisible(
            find.text(host),
            -150,
            scrollable: find
                .descendant(
                  of: find.byType(ListView),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          await t.pumpAndSettle();
          expect(find.text(host), findsOneWidget);
        }
      },
    );
  }
}
