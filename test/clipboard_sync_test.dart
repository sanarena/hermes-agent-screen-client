import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/clipboard_mirror.dart';
import 'package:hermes_screens/clipboard_sync.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/peer_stream.dart';
import 'package:hermes_screens/peer_clipboard.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/session.dart';

class Board extends ClipboardBoard {
  int revision = 0, reads = 0, writes = 0;
  bool sameWindow = true;
  ClipboardItem? item = ClipboardItem.text('existing');
  Completer<void>? delay;

  @override
  Future<bool?> claim() async => sameWindow;
  @override
  Future<int?> count() async => revision;
  @override
  Future<ClipboardItem?> read(int revision, {required bool media}) async {
    reads++;
    await delay?.future;
    return this.revision == revision ? item : null;
  }

  void copy(String? value) {
    item = value == null ? null : ClipboardItem.text(value);
    revision++;
  }

  @override
  Future<int?> replace(
    ClipboardItem value,
    int revision,
    bool Function() active, {
    bool viewer = true,
  }) async {
    await delay?.future;
    if (!active() || revision != this.revision) return null;
    writes++;
    item = value;
    return ++this.revision;
  }
}

class Workspace extends Hermes {
  Workspace() : super(Uri.parse('https://localhost'), '', {}, (_) async {});
  final calls = <Json>[];
  String host = 'pre-existing';
  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    if (!path.endsWith('/workspace')) throw StateError(path);
    calls.add(body!);
    if (body['op'] == 'publish') host = body['data'];
    return {'tag': host, 'text': body['token'] != host ? host : ''};
  }
}

final device = DirectDevice(DeviceKind.mac, Uri.parse('vnc://localhost'));

class Peer extends PeerStream {
  Peer() : super(deviceForTest, (_, _, _) {});
  static final deviceForTest = DirectDevice(
    DeviceKind.rtc,
    Uri.parse('https://localhost'),
  );
  @override
  bool get supportsSync => true;
  bool busy = false;
  final sent = <ClipboardItem>[];
  ClipboardItem? received;
  @override
  Future<ClipboardItem?> syncClipboard(ClipboardItem? item) async {
    if (busy) throw const Problem('Busy', 409);
    if (item == null) return received;
    sent.add(item);
    return null;
  }
}

void main() {
  late Session session;
  late ClipboardMirror mirror;
  late Board board;
  late Workspace api;
  late Rfb wire;
  final sent = <List<int>>[];
  bool focused = true;
  void setup({bool hermes = false, Peer? peer}) {
    focused = true;
    sent.clear();
    api = Workspace();
    board = Board();
    wire = Rfb(const Stream.empty(), sent.add, (_, _, _) {});
    session =
        Session(
            api,
            () => throw StateError('unexpected gateway'),
            'test',
            (_, _, _) {},
            () {},
            device: hermes ? null : peer?.device ?? device,
          )
          ..active = true
          ..control = true
          ..rfb = peer ?? wire;
    mirror = ClipboardMirror(
      session,
      () => focused,
      () => fail('unavailable'),
      board: board,
    );
    addTearDown(api.close);
    addTearDown(mirror.stop);
  }

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test(
    'VNC publishes changes without keystrokes or repeated clipboard reads',
    () async {
      setup();
      await mirror.tick();
      await mirror.tick();
      expect(board.reads, 0);
      expect(sent, isEmpty);
      board.copy('Café');
      await mirror.tick();
      expect(sent.single, [6, 0, 0, 0, 0, 0, 0, 4, ...latin1.encode('Café')]);
      wire.onClipboardChange!('Café');
      await settle();
      expect(board.writes, 0);
      wire.onClipboardChange!('remote');
      await settle();
      await mirror.tick();
      expect(board.item!.text, 'remote');
      expect(board.reads, 1);
      expect(sent, hasLength(1));
    },
  );

  test(
    'returning from another app picks up a copy only in the same window',
    () async {
      setup();
      await mirror.tick();
      focused = false;
      mirror.stop(keepLocal: true);
      expect(wire.onClipboardChange, isNull);
      board.copy('from local app');
      await mirror.tick();
      expect(sent, isEmpty);
      focused = true;
      await mirror.tick();
      expect(sent, hasLength(1));
      mirror.stop(keepLocal: true);
      board.sameWindow = false;
      board.copy('other screen');
      await mirror.tick();
      expect(sent, hasLength(1));
      mirror.stop();
      board.copy('while disconnected');
      await mirror.tick();
      expect(sent, hasLength(1));
    },
  );

  test(
    'late replies and reads cannot cross handback, disconnection or focus loss',
    () async {
      setup();
      await mirror.tick();
      final notify = wire.onClipboardChange!;
      board.delay = Completer<void>();
      notify('stale');
      await settle();
      session.control = false;
      mirror.stop();
      board.delay!.complete();
      await settle();
      notify('after stop');
      expect(board.writes, 0);
      await mirror.tick();
      expect(wire.onClipboardChange, isNull);
      session.control = true;
      await mirror.tick();
      board.delay = Completer<void>();
      board.copy('local');
      final work = mirror.tick();
      await settle();
      focused = false;
      board.delay!.complete();
      await work;
      expect(sent, isEmpty);
    },
  );

  test('coalesces rapid changes and preserves newer local clipboard', () async {
    setup();
    await mirror.tick();
    wire.onClipboardChange!('one');
    wire.onClipboardChange!('two');
    await settle();
    expect(board.item!.text, 'two');
    board.delay = Completer<void>();
    wire.onClipboardChange!('remote');
    await settle();
    board.copy('new local');
    board.delay!.complete();
    await settle();
    await mirror.tick();
    expect(board.item!.text, 'new local');
    expect(sent, hasLength(1));
    board.copy(null);
    await mirror.tick();
    await mirror.tick();
    expect(board.reads, 2);
  });

  test(
    'Hermes seeds the remote revision then syncs both directions without paste',
    () async {
      setup(hermes: true);
      await mirror.tick();
      expect(board.writes, 0);
      expect(api.calls.single['token'], '');
      board.copy('新しい');
      await mirror.tick();
      expect(api.host, '新しい');
      api.host = 'remote';
      await Future<void>.delayed(const Duration(milliseconds: 1050));
      await mirror.tick();
      expect(board.item!.text, 'remote');
      await mirror.tick();
      expect(api.calls.map((c) => c['op']), [
        'clipboard',
        'publish',
        'clipboard',
      ]);
    },
  );

  test(
    'WebRTC retries a busy host and accepts inline media without echo',
    () async {
      final peer = Peer();
      setup(peer: peer);
      await mirror.tick();
      peer.busy = true;
      board.copy('retry');
      await mirror.tick();
      peer.busy = false;
      await mirror.tick();
      expect(peer.sent.single.text, 'retry');
      final image = Uint8List.fromList([
        137,
        80,
        78,
        71,
        13,
        10,
        26,
        10,
        0,
        0,
        0,
        0,
      ]);
      peer.received = ClipboardItem.checked('png', image);
      peer.onClipboardChange!(null);
      await settle();
      await mirror.tick();
      expect(board.item!.bytes, image);
      expect(peer.sent, hasLength(1));
      expect(ClipboardItem.checked('jpg', image), isNull);
      expect(ClipboardItem.checked('file', image), isNull);
      expect(ClipboardItem.checked('text', Uint8List(1)), isNull);
    },
  );

  test(
    'only upgraded, controllable desktop hosts advertise automatic sync',
    () {
      for (final platform in ['android', 'ios', 'macos', 'windows', 'linux']) {
        for (final control in [true, false]) {
          for (final supported in [true, false]) {
            final caps = PeerCapabilities({
              'platform': platform,
              'control': control,
              if (supported) 'clipboardSync': true,
            });
            expect(
              caps.clipboardSync,
              supported && control && !['ios', 'android'].contains(platform),
            );
          }
        }
      }
    },
  );
  test(
    'WebRTC host only offers new data to its current control session',
    () async {
      final board = Board();
      var active = true;
      final notices = <int>[];
      final changed = Completer<void>();
      final clipboard = PeerClipboard(() => active, () => false, (id) async {
        notices.add(id);
        if (!changed.isCompleted) changed.complete();
      }, board: board);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient();
      addTearDown(() async {
        clipboard.watch(0);
        client.close(force: true);
        await server.close(force: true);
      });
      server.listen((r) async {
        await clipboard.transfer(r);
        await r.response.close();
      });
      Future<String> exchange(int id, {String? write, int status = 200}) async {
        final path = write == null ? 'read' : 'write';
        final req = await client.post(
          '127.0.0.1',
          server.port,
          '/clipboard/$path',
        );
        req.headers.set('X-Subscription', id);
        req.headers.set('X-Kind', 'text');
        if (write != null) req.add(utf8.encode(write));
        final response = await req.close();
        expect(response.statusCode, status);
        return utf8.decoder.bind(response).join();
      }

      clipboard.watch(7);
      expect(await exchange(7), isEmpty);
      expect(board.reads, 0);
      board.copy('new host copy');
      await changed.future.timeout(const Duration(seconds: 3));
      await exchange(6, status: 409);
      expect(await exchange(7), 'new host copy');
      expect(await exchange(7), isEmpty);
      await exchange(7, write: 'from viewer');
      expect(board.item!.text, 'from viewer');
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(notices, [7]);
      active = false;
      clipboard.watch(0);
      await exchange(7, write: 'stale', status: 403);
      expect(board.item!.text, 'from viewer');
    },
  );
}
