import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';

class _Screen extends Stream<dynamic> implements WebSocket {
  final stream = StreamController<dynamic>();
  _Screen() {
    stream.add(<int>[
      ...ascii.encode('RFB 003.008\n'),
      1,
      1,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
      1,
      ...List.filled(20, 0),
      0,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
    ]);
  }
  @override
  int get readyState => WebSocket.open;
  @override
  int? get closeCode => null;
  @override
  void add(dynamic data) {}
  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => stream.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  Future<void> close([int? code, String? reason]) => stream.close();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host implements Rpc, Hermes {
  @override
  bool closed = false;
  @override
  final events = <Object, void Function(String, Json)>{};
  @override
  final losses = <Object, void Function()>{};
  int epoch = 1, acquires = 0, resumes = 0;
  bool pluginAvailable = true, failFirstResume = false;
  String? owner;
  String id = 'viewer';
  Completer<void>? blockStatus;
  late _Screen screen;
  late final session = Session(
    this,
    () async => this,
    'test',
    (_, _, _) {},
    () {},
  );
  Json get info => {
    'profile': 'test',
    'profile_key': 'test-key',
    'viewer_id': id,
    'display': ':12',
    'ticket': 'test',
    'lease': {
      'epoch': epoch,
      'holder': owner == null ? 'agent' : 'human',
      'viewer_hash': owner == null ? null : digest(owner!).substring(0, 12),
    },
  };
  @override
  Future<WebSocket> socket(String path, Map<String, String> query) async =>
      screen = _Screen();
  @override
  Future<Json> call(
    String method,
    String profile, [
    Json extra = const {},
  ]) async {
    switch (method) {
      case 'display.status':
        await blockStatus?.future;
      case 'display.observe':
        break;
      case 'display.lease.acquire':
        acquires++;
        owner = id;
        epoch++;
      case 'display.lease.release':
        if (owner == id) {
          owner = null;
          epoch++;
        }
      default:
        throw StateError(method);
    }
    return info;
  }

  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    if (!pluginAvailable) throw const Problem('Unavailable', 404);
    if (body?['epoch'] != epoch) throw const Problem('Control changed', 409);
    if (path.endsWith('/away')) {
      owner = null;
      epoch++;
    } else if (path.endsWith('/resume')) {
      resumes++;
      if (failFirstResume && resumes == 1) throw TimeoutException('network');
      if (owner != null) throw const Problem('Control changed', 409);
      owner = id;
      epoch++;
    } else {
      throw StateError(path);
    }
    return info;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'a Connect during restore survives lost focus during the status check',
    (t) async {
      final host = _Host();
      final s = host.session;
      s.foreground(false);
      final opening = s.connect(automatic: false);
      s.requestControl();
      await opening;
      expect(s.control, isFalse);
      host.blockStatus = Completer();
      s.foreground(true);
      s.foreground(false);
      host.blockStatus!.complete();
      await t.pump();
      expect(host.acquires, 0);
      s.foreground(true);
      s.requestControl();
      s.foreground(true);
      await t.pump();
      expect(s.canSend, isTrue);
      expect(host.acquires, 1);
      await s.setControl(false);
      s.foreground(false);
      s.foreground(true);
      await t.pump();
      expect(host.acquires, 1);
      s.requestControl();
      await t.pump();
      expect(host.acquires, 2);
      await s.close();
      await t.pump(const Duration(milliseconds: 100));
    },
  );
  for (final fallback in [false, true]) {
    testWidgets(
      'hand-back and resume work on fallback=$fallback, cancel for another viewer',
      (t) async {
        final host = _Host()..pluginAvailable = !fallback;
        final s = host.session;
        await s.connect();
        expect(s.canSend, isTrue);
        for (final changed in [false, true]) {
          s.foreground(false);
          await t.pump(const Duration(seconds: 20));
          expect(s.focus.waiting, isTrue);
          expect(host.owner, isNull);
          if (changed) {
            host.owner = 'someone';
            host.epoch++;
          }
          s.foreground(true);
          await t.pump();
          expect(s.canSend, !changed);
          expect(host.owner, changed ? 'someone' : host.id);
        }
        await s.close();
        await t.pump(const Duration(milliseconds: 100));
      },
    );
  }
  testWidgets('a delayed gateway check defers when the window leaves again', (
    t,
  ) async {
    final host = _Host()..pluginAvailable = false;
    final s = host.session;
    await s.connect();
    s.foreground(false);
    await s.focus.giveBack();
    host.blockStatus = Completer();
    s.foreground(true);
    s.foreground(false);
    host.blockStatus!.complete();
    await t.pump();
    expect(s.focus.waiting, isTrue);
    s.foreground(true);
    await t.pump();
    expect(s.canSend, isTrue);
    await s.close();
    await t.pump(const Duration(milliseconds: 100));
  });
  testWidgets(
    'transient resume failure is retried once, hand back all cancels it',
    (t) async {
      for (final cancel in [false, true]) {
        final host = _Host()..failFirstResume = true;
        final s = host.session;
        await s.connect();
        s.foreground(false);
        await s.focus.giveBack();
        s.foreground(true);
        await t.pump();
        if (cancel) s.releaseAll();
        await t.pump(const Duration(milliseconds: 300));
        expect(s.canSend, !cancel);
        expect(host.resumes, cancel ? 1 : 2);
        await s.close();
        await t.pump(const Duration(milliseconds: 100));
      }
    },
  );
  testWidgets(
    'only same-viewer, same-epoch pending returns survive a stream reconnect',
    (t) async {
      for (final change in ['none', 'viewer', 'epoch']) {
        final host = _Host();
        final s = host.session;
        await s.connect();
        s.foreground(false);
        await s.focus.giveBack();
        if (change == 'viewer') host.id = 'new';
        if (change == 'epoch') host.epoch += 2;
        await t.pump(const Duration(milliseconds: 100));
        await host.screen.close();
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(s.active, isTrue);
        s.foreground(true);
        await t.pump();
        expect(s.canSend, change == 'none');
        await s.close();
        await t.pump(const Duration(milliseconds: 100));
      }
    },
  );
}
