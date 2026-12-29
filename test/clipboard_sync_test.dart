import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/clipboard_mirror.dart';
import 'package:hermes_screens/clipboard_sync.dart';
import 'package:hermes_screens/clipboard_switch.dart';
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
      board.copy('between polls');
      expect(await exchange(7), 'between polls');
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
  test('A copy reaches other open screens on selection, once each, without a paste key', () async {
    final b = Board();
    final workspaces = List.generate(3, (_) => Workspace());
    final groups = List.generate(3, (_) => ClipboardSwitch()..connected = true);
    final packets = <List<int>>[];
    final link = Peer();
    var selected = 0;
    final streams = <Rfb>[
      for (int i = 0; i < 3; i++)
        Rfb(const Stream.empty(), packets.add, (_, _, _) {}),
    ];
    final sessions = [
      for (int i = 0; i < 3; i++)
        Session(
            workspaces[i],
            () => throw StateError('unexpected RPC'),
            'test',
            (_, _, _) {},
            () {},
            device: i == 0
                ? link.device
                : i == 1
                ? device
                : null,
          )
          ..active = true
          ..control = true
          ..rfb = i == 0 ? link : streams[i],
    ];
    final mirrors = [
      for (int i = 0; i < 3; i++)
        ClipboardMirror(
          sessions[i],
          () => selected == i,
          () => fail('unavailable'),
          board: b,
          screens: groups[i],
        ),
    ];
    addTearDown(() {
      for (final m in mirrors) {
        m.stop();
      }
      for (final g in groups) {
        g.connected = false;
      }
      for (final api in workspaces) {
        api.close();
      }
    });
    Future<void> switchTo(int next) async {
      mirrors[selected].stop();
      selected = next;
      await mirrors[next].tick();
    }

    await mirrors[0].tick();
    expect(b.reads, 0);
    const url = 'https://example.org/a?q=hello%20world&b=2#link';
    link.received = ClipboardItem.text(url);
    link.onClipboardChange!(null);
    await settle();
    expect(b.item!.text, url);
    expect(packets, isEmpty);
    expect(workspaces.last.calls, isEmpty);
    await switchTo(1);
    expect(packets.single.first, 6);
    expect(latin1.decode(packets.single.skip(8).toList()), url);
    expect(workspaces.last.calls, isEmpty);
    await switchTo(2);
    expect(workspaces.last.calls.single['op'], 'publish');
    expect(workspaces.last.host, url);
    await switchTo(1);
    expect(packets, hasLength(1));
    streams[1].onClipboardChange!('second');
    await settle();
    await switchTo(0);
    expect(link.sent.single.text, 'second');
    expect(packets, hasLength(1));
  });
  test('source disconnect, opt-out, stale revisions and newly opened tabs cannot transfer', () {
    final a = ClipboardSwitch()..connected = true;
    final b = ClipboardSwitch()..connected = true;
    final c = ClipboardSwitch();
    addTearDown(() {
      for (final s in [a, b, c]) {
        s.connected = false;
      }
    });
    a.publish(42);
    c.connected = true;
    expect(c.pending(42), isFalse);
    expect(b.pending(43), isFalse);
    expect(b.pending(42), isTrue);
    b.connected = false;
    b.connected = true;
    expect(b.pending(42), isFalse);
    a.publish(43);
    a.connected = false;
    expect(b.pending(43), isFalse);
    expect(c.pending(43), isFalse);
  });
  test('preflight captures a change made between Hermes polls', () async {
    final from = ClipboardSwitch()..connected = true;
    final to = ClipboardSwitch()..connected = true;
    setup(hermes: true);
    final source = ClipboardMirror(
      session,
      () => true,
      () => fail('unavailable'),
      board: board,
      screens: from,
    );
    addTearDown(() {
      source.stop();
      from.connected = false;
      to.connected = false;
    });
    await source.tick();
    api.host = 'https://example.org/';
    ClipboardSwitch.prepare();
    await settle();
    expect(board.item!.text, api.host);
    expect(to.pending(board.revision), isTrue);
    source.stop();
    ClipboardSwitch.prepare();
    await settle();
    expect(api.calls.length, 2);
  });
  test(
    'a switched screen retries a busy host and ignores a replaced item',
    () async {
      final from = ClipboardSwitch()..connected = true;
      final to = ClipboardSwitch()..connected = true;
      final peer = Peer()..busy = true;
      setup(peer: peer);
      final target = ClipboardMirror(
        session,
        () => true,
        () => fail('unavailable'),
        board: board,
        screens: to,
      );
      addTearDown(() {
        target.stop();
        from.connected = false;
        to.connected = false;
      });
      board.copy('first');
      from.publish(board.revision);
      session.control = false;
      await target.tick();
      expect(peer.sent, isEmpty);
      session.control = true;
      await target.tick();
      peer.busy = false;
      await target.tick();
      expect(peer.sent.single.text, 'first');
      target.stop();
      board.copy('second');
      from.publish(board.revision);
      board.copy('new unrelated copy');
      await target.tick();
      expect(peer.sent, hasLength(1));
    },
  );
}
