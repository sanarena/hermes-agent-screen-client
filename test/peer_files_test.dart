import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/clipboard_sync.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/peer_desktop.dart';
import 'package:hermes_screens/peer_files.dart';
import 'package:hermes_screens/peer_signal.dart';
import 'package:hermes_screens/relay.dart';

class _Live extends LiveTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

class _Board extends ClipboardBoard {
  int revision = 1;
  int reads = 0;
  ClipboardItem item = ClipboardItem.text('initial');
  @override
  Future<int?> count() async => revision;
  @override
  Future<ClipboardItem?> read(int expected, {required bool media}) async {
    reads++;
    return expected == revision ? item : null;
  }

  @override
  Future<int?> replace(
    ClipboardItem value,
    int expected,
    bool Function() active, {
    bool viewer = true,
  }) async {
    if (expected != revision || !active()) return null;
    item = value;
    return ++revision;
  }
}

void main() {
  _Live();
  test('portable manifests require a safe, ordered tree within bounds', () {
    for (final invalid in [
      [],
      [
        ['../outside', 0],
      ],
      [
        ['a/b', 1],
      ],
      [
        ['a', 1],
        ['a/b', 1],
      ],
      [
        ['a', -1],
        ['A', 0],
      ],
      [
        ['aux.txt', 0],
      ],
      [
        ['.hidden', 0],
      ],
      [
        ['a', -2],
      ],
      [
        ['x', 1],
        ['y', maxPeerFile],
      ],
      [
        ['x', 1],
        ['y', 0x7fffffffffffffff],
      ],
      List.generate(1025, (i) => ['file$i', 0]),
    ]) {
      expect(() => FilePlan.parse(invalid), throwsA(isA<Problem>()));
    }
  });

  late Directory dir, folder, dest;
  late File data;
  late List<String> paths;
  late PeerIdentity identity;
  late HttpServer listener;
  late String ticket;
  late Uri url;
  late HostFiles host;
  late bool active, loseAck;
  late List<int> blocks;
  PeerSignal signal() => PeerSignal(url, identity.pin);
  PeerFileJob job(String mode, {FileOffer? offer, int? revision}) =>
      PeerFileJob(
        signal(),
        ticket,
        () => active,
        mode,
        paths: ['send', 'paste'].contains(mode) ? paths : null,
        destination: mode.startsWith('receive') ? dest.path : null,
        offer: offer,
        revision: revision,
      );
  Future<void> checkFiles(String root) async {
    final bytes = await File('$root/é 😀/doc.bin').readAsBytes();
    expect(sha256.convert(bytes), sha256.convert(await data.readAsBytes()));
    expect(await Directory('$root/é 😀/empty').exists(), true);
    expect(await File('$root/zero').length(), 0);
    expect(await File('$root/é 😀/.hidden').exists(), false);
    expect(await File('$root/é 😀/outside').exists(), false);
    expect(await File('$root/end').readAsString(), 'tail');
  }

  setUp(() async {
    active = true;
    loseAck = false;
    blocks = [];
    dir = await Directory.systemTemp.createTemp('sr-test-');
    folder = await Directory('${dir.path}/é 😀').create();
    dest = await Directory('${dir.path}/in').create();
    await Directory('${folder.path}/empty').create();
    await File('${folder.path}/.hidden').create();
    if (!Platform.isWindows) {
      await Link('${folder.path}/outside').create(dest.path);
    }
    data = await File('${folder.path}/doc.bin').writeAsBytes(
      Uint8List(fileBlock + 1)
        ..[fileBlock] = 23
        ..[4] = 42,
    );
    paths = [
      folder.path,
      (await File('${dir.path}/zero').create()).path,
      (await File('${dir.path}/end').writeAsString('tail')).path,
    ];
    identity = await PeerIdentity.create();
    listener = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      identity.context,
    );
    url = Uri.parse('rtc://127.0.0.1:${listener.port}');
    ticket = peerSecret();
    host = HostFiles(
      () => active,
      <T>(pick) => pick(),
      quick: true,
      mobile: false,
      pick: ({bool folder = false}) async => paths,
      destination: () async => dest.path,
    );
    listener.listen((req) async {
      final out = req.response;
      try {
        if (req.headers.value('Authorization') != 'Bearer $ticket') {
          out.statusCode = 403;
        } else if (req.uri.path == '/copy') {
          await host.offerCopy(out, paths);
        } else if (req.uri.path == '/files/cancel') {
          if (!host.cancelRequest(req)) out.statusCode = 410;
        } else {
          await host.handle(req);
          if (req.uri.path == '/files/block') {
            blocks.add(int.parse(req.headers.value('X-Offset')!));
            if (loseAck) {
              loseAck = false;
              (await out.detachSocket(writeHeaders: false)).destroy();
              return;
            }
          }
        }
      } catch (_) {
        out.statusCode = 400;
      }
      await out.close();
    });
  });
  tearDown(() async {
    host.cancel();
    await listener.close(force: true);
    await dir.delete(recursive: true);
  });
  test(
    'retry after lost acknowledgment never appends twice, roundtrip both ways',
    () async {
      loseAck = true;
      await job('send').run();
      expect(blocks, [0, 0, fileBlock]);
      final saved = await dest.list().single;
      await checkFiles(saved.path);
      expect(host.busy, isFalse);
      final result = await job('receive').run();
      expect(result.length, 3);
      await checkFiles(Directory(result.first).parent.path);
      expect(await dest.list().length, 2);
    },
  );
  test('cancel a partially written batch without publishing it', () async {
    final transfer = job('send');
    transfer.progress = (label, fraction) {
      if (fraction > 0) transfer.cancel();
    };
    await expectLater(transfer.run(), throwsA(isA<Problem>()));
    expect(host.busy, isFalse);
    for (int i = 0; i < 50 && await dest.list().isEmpty == false; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await dest.list().isEmpty, isTrue);
  });
  test(
    'phone clipboard requires consent per direction and respects newer edits',
    () async {
      final local = _Board(), remote = _Board();
      bool allow = false, change = false;
      final requests = <String>[];
      host = HostFiles(
        () => active,
        <T>(pick) => pick(),
        quick: false,
        mobile: true,
        board: remote,
        approve: (mode, plan, canceled) async {
          requests.add(mode);
          if (change) remote.revision++;
          return allow;
        },
      );
      Future<List<String>> share(String mode) =>
          PeerFileJob(signal(), ticket, () => active, mode, board: local).run();
      await expectLater(share('receiveClipboard'), throwsA(isA<Problem>()));
      expect(remote.reads, 0);
      expect(local.revision, 1);
      allow = true;
      remote.item = ClipboardItem.text('from the phone 🎉');
      await share('receiveClipboard');
      expect(local.item.text, remote.item.text);
      local.item = ClipboardItem(
        'png',
        Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0]),
      );
      await share('sendClipboard');
      expect(remote.item.bytes, local.item.bytes);
      change = true;
      local.item = ClipboardItem.text('changed');
      await expectLater(share('sendClipboard'), throwsA(isA<Problem>()));
      expect(remote.item.kind, 'png');
      expect(requests, [
        'receiveClipboard',
        'receiveClipboard',
        'sendClipboard',
        'sendClipboard',
      ]);
      expect(host.busy, isFalse);
    },
  );
  test(
    'cancel before phone approval dismisses request without opening picker',
    () async {
      final opened = Completer<void>(), dismissed = Completer<void>();
      var picked = false;
      host = HostFiles(
        () => active,
        <T>(pick) => pick(),
        quick: false,
        mobile: true,
        approve: (mode, plan, canceled) async {
          opened.complete();
          await canceled;
          dismissed.complete();
          return false;
        },
        pick: ({bool folder = false}) async {
          picked = true;
          return paths;
        },
      );
      final transfer = job('receive');
      final stopped = expectLater(transfer.run(), throwsA(anything));
      await opened.future;
      transfer.cancel();
      await stopped;
      await dismissed.future.timeout(const Duration(seconds: 3));
      expect(picked, isFalse);
      expect(host.busy, isFalse);
    },
  );
  test('losing control invalidates an in-progress download', () async {
    final transfer = job('receive');
    transfer.progress = (label, fraction) {
      if (fraction > 0) {
        active = false;
        host.cancel();
      }
    };
    await expectLater(transfer.run(), throwsA(isA<Problem>()));
    expect(await dest.list().isEmpty, isTrue);
    expect(host.busy, isFalse);
  });
  test('phone approval and desktop opt-in are independent', () async {
    bool asked = false;
    host = HostFiles(
      () => active,
      <T>(pick) => pick(),
      quick: false,
      mobile: true,
      approve: (mode, plan, canceled) async {
        asked = true;
        return false;
      },
    );
    for (final mode in ['paste', 'send']) {
      await expectLater(
        job(mode).run(),
        throwsA(isA<Problem>().having((e) => e.code, 'response', 403)),
      );
      expect(asked, mode == 'send');
      expect(host.busy, isFalse);
    }
    expect(await dest.list().isEmpty, isTrue);
  });
  test(
    'copy from one connection then paste through a separate connection',
    () async {
      final api = signal();
      addTearDown(api.close);
      final calls = <String>[];
      final temporary = <Directory>[];
      final clipboard =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      clipboard.setMockMethodCallHandler(FileClipboard.channel, (call) async {
        if (call.method == 'count') return 17;
        if (call.method == 'writeFiles') {
          expect(call.arguments['revision'], 17);
          final names = List<String>.from(call.arguments['paths']);
          temporary.add(Directory(names.first).parent);
          paths = names;
          return true;
        }
        if (call.method == 'readFiles') return paths;
        if (call.method == 'shortcut') calls.add(call.arguments);
        return null;
      });
      if (!pcDesktop) {
        clipboard.setMockMethodCallHandler(hostPlatform, (call) async {
          calls.add(call.arguments);
          return null;
        });
      }
      addTearDown(() async {
        clipboard.setMockMethodCallHandler(FileClipboard.channel, null);
        clipboard.setMockMethodCallHandler(hostPlatform, null);
        for (final d in temporary) {
          await d.delete(recursive: true);
        }
      });
      final offer = FileOffer(await api.request('/copy', {}, token: ticket));
      await job('copy', offer: offer, revision: 17).run();
      expect(host.busy, isFalse);
      paths = (await FileClipboard.read())!;
      await job('paste').run();
      expect(calls, ['v']);
      expect(temporary.length, 2);
      for (final d in temporary) {
        await checkFiles(d.path);
      }
    },
  );
  test(
    'public relay carries only a pinned, authenticated file batch',
    () async {
      final relay = RelayHost(
        identity.key,
        identity.pin,
        listener.address,
        listener.port,
        () {},
        () => null,
      );
      addTearDown(relay.close);
      final code = newPairCode();
      relay.publish(code);
      unawaited(relay.start());
      for (int i = 0; i < 150 && !relay.online; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(relay.online, isTrue);
      final record = await findRemote(code);
      expect(record.pin, identity.pin);
      url = record.address;
      await job('send').run();
      await checkFiles((await dest.list().single).path);
      final files = await job('receive').run();
      await checkFiles(Directory(files.first).parent.path);
    },
    skip: !const bool.fromEnvironment('LIVE_RELAY'),
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
