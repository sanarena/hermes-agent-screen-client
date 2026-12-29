import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/peer_recovery.dart';
import 'package:hermes_screens/peer_stream.dart';
import 'package:hermes_screens/session.dart';

final endpoint = Uri.parse('rtc://host.invalid:5943');

class Link extends PeerStream {
  Link(super.device, super.frame, this.error, {super.resumeId});
  final Problem? error;
  final _stop = Completer<void>();
  @override
  bool get allowControl => true;
  @override
  Future<void> get stopped => _stop.future;
  @override
  Future<void> run({String? password}) async {
    if (error != null) throw error!;
    frame(Uint8List(0), 640, 480);
    await stopped;
  }

  @override
  void close() {
    super.close();
    if (!_stop.isCompleted) _stop.complete();
  }
}

class Call extends Session {
  Call({this.marker = 'call'})
    : super(
        Hermes(endpoint, '', {}, (_) async {}),
        () => throw StateError('unexpected RPC'),
        '',
        (_, _, _) {},
        () {},
        device: DirectDevice(DeviceKind.rtc, endpoint, fingerprint: 'test'),
      );
  final String? marker;
  final attempts = <String?>[];
  final errors = <Problem>[];
  Link get current => rfb! as Link;
  @override
  PeerStream createPeer(
    void Function(Uint8List, int, int) render,
    String? resumeId,
  ) {
    attempts.add(resumeId);
    return Link(
      device!,
      render,
      errors.isEmpty ? null : errors.removeAt(0),
      resumeId: marker,
    );
  }

  void show(bool value) {
    visible = value;
    foreground(value);
  }

  @override
  Future<void> close() async {
    await super.close();
    api.close();
  }
}

void main() {
  testWidgets(
    'a fresh return probe ignores a queued pong, no watchdog runs offstage',
    (t) async {
      final sent = <int>[];
      int losses = 0;
      final health = PeerLiveness(sent.add, () => losses++);
      health.probe();
      expect(health.pong(sent.last), isNotNull);
      health.probe();
      final old = sent.last;
      health.visibility(false);
      await t.pump(const Duration(minutes: 3));
      expect(losses, 0);
      health.visibility(true);
      expect(sent.last, isNot(old));
      expect(health.pong(old), isNull);
      await t.pump(const Duration(seconds: 4));
      expect(losses, 0);
      expect(health.pong(sent.last), isNotNull);
      await t.pump(const Duration(seconds: 3));
      expect(losses, 0);
      health.probe();
      await t.pump(const Duration(seconds: 5));
      expect(losses, 1);
      health.close();
    },
  );
  testWidgets(
    'short ICE interruption is repaired by a live channel without a new call',
    (t) async {
      final sent = <int>[];
      final health = PeerLiveness(sent.add, () => fail('unexpected loss'));
      health.disconnected();
      await t.pump(const Duration(seconds: 2));
      health.probe();
      health.pong(sent.last);
      await t.pump(const Duration(seconds: 8));
      health.close();
    },
  );
  testWidgets('a failed media setup does not reopen capture in a loop', (
    t,
  ) async {
    final call = Call();
    await call.connect();
    call.show(false);
    call.current.interrupt();
    await t.pump();
    call.errors.add(const Problem('Video link failed.', 503));
    call.show(true);
    await t.pump();
    await t.pump(const Duration(minutes: 2));
    expect(call.attempts, [null, 'call']);
    expect(call.failure, isNotNull);
    await call.close();
  });
  for (final control in [true, false]) {
    testWidgets(
      'background loss waits for return and restores control = $control',
      (t) async {
        final call = Call();
        await call.connect(automatic: control);
        expect(call.canSend, control);
        call.show(false);
        call.current.interrupt();
        await t.pump();
        await t.pump(const Duration(minutes: 4));
        expect(call.attempts, [null]);
        expect(call.failure, isNull);
        call.show(true);
        call.show(true);
        await t.pump();
        expect(call.attempts, [null, 'call']);
        expect(call.active, isTrue);
        expect(call.canSend, control);
        await call.close();
      },
    );
  }
  testWidgets(
    'return retries host cleanup conflict, never retakes after handback',
    (t) async {
      final call = Call();
      await call.connect();
      await call.setControl(false);
      call.show(false);
      call.current.interrupt();
      await t.pump();
      call.errors.add(const Problem('busy', 409));
      call.show(true);
      await t.pump();
      expect(call.failure, isNull);
      await t.pump(const Duration(milliseconds: 800));
      expect(call.attempts, [null, 'call', 'call']);
      expect(call.active, isTrue);
      expect(call.canSend, isFalse);
      await call.close();
    },
  );
  testWidgets(
    'one-time and intentional disconnects are final, including on resume',
    (t) async {
      for (final once in [true, false]) {
        final call = Call(marker: once ? '' : 'call');
        await call.connect();
        call.show(false);
        if (once) {
          call.current.interrupt();
        } else {
          call.current.close();
        }
        await t.pump();
        call.show(true);
        await t.pump(const Duration(seconds: 20));
        expect(call.failure, isNotNull);
        expect(call.attempts, [null]);
        await call.close();
      }
    },
  );
  testWidgets(
    'old hosts recover when returning, a foreground host close stays final',
    (t) async {
      final call = Call(marker: null);
      await call.connect();
      call.show(false);
      call.show(true);
      call.current.interrupt();
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      expect(call.attempts, [null, null]);
      expect(call.active, isTrue);
      call.current.interrupt();
      await t.pump();
      expect(call.failure, isNotNull);
      await call.close();
    },
  );
  testWidgets(
    'revocation and invalid return stop immediately, busy retries are bounded',
    (t) async {
      for (final status in [401, 403, 410, 409]) {
        final call = Call();
        await call.connect();
        call.errors.addAll(List.filled(8, Problem('denied', status)));
        call.current.interrupt();
        await t.pump();
        for (int i = 0; i < 8; i++) {
          await t.pump(const Duration(seconds: 6));
        }
        expect(call.attempts.length, status == 409 ? 6 : 2);
        expect(call.failure, isNotNull);
        await call.close();
      }
    },
  );
  testWidgets('closing the viewer cancels pending recovery', (t) async {
    final call = Call();
    await call.connect();
    call.current.interrupt();
    await t.pump();
    await call.close();
    await t.pump(const Duration(seconds: 7));
    expect(call.attempts, [null]);
  });
  test('host marker matches only the last trusted pairing and session', () {
    final gate = PeerReturn();
    gate.remember('a', '1');
    expect(gate.accepts('b', '1'), isFalse);
    expect(gate.accepts('a', '1'), isTrue);
    gate.remember('a', '2');
    expect(gate.accepts('a', '1'), isFalse);
    gate.clear();
    expect(gate.accepts('a', '2'), isFalse);
    gate.remember('a', '');
    expect(gate.accepts('a', ''), isFalse);
  });
}
