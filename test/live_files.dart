// Run via tool/live_qa.sh after creating a disposable screens-qa-1227 profile.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/transfers.dart';

import 'live_viewer.dart' show LiveBinding;

void main() {
  final binding = LiveBinding();
  testWidgets(
    'Send folder, receive via Outbox, verify digest, cancel and retry',
    (t) async {
      final config = jsonDecode(File('.local.json').readAsStringSync());
      final parts = (config['HERMES_HOSTS'] as String)
          .split(',')
          .first
          .split('|');
      final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
      const profile = 'screens-qa-1227';
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        fileBridge,
        (call) async => null,
      );
      final tmp = await Directory.systemTemp.createTemp('screens-qa-');
      Rpc? rpc;
      Session? s;
      try {
        await api.login(
          'admin',
          File(Platform.environment['HERMES_QA_PIPE']!).readAsStringSync(),
        );
        final channel = rpc = await api.gateway();
        final status = await channel.call('display.status', profile);
        expect(status['profile'], profile);
        expect(status['lease']['holder'], 'agent');
        final screen = s = Session(
          api,
          () async => channel,
          profile,
          (_, _, _) {},
          () {},
        );
        await screen.connect();
        expect(screen.canSend, isTrue);
        final folder = await Directory('${tmp.path}/Sample').create();
        final bytes = Uint8List.fromList(List.generate(65537, (i) => i % 251));
        final file = File('${folder.path}/π data.bin');
        final output = file.openWrite();
        for (int i = 0; i < 401; i++) {
          output.add(bytes);
        }
        await output.close();
        await File('${folder.path}/empty').create();
        await Directory('${folder.path}/child').create();
        final attempt = TransferBatch(screen, sources: [folder.path]);
        attempt.progress.addListener(() => attempt.canceled = true);
        await expectLater(attempt.run(), throwsA(isA<Problem>()));
        final upload = TransferBatch(screen, sources: [folder.path]);
        await upload.run();
        final cp = await Process.run('ssh', [
          api.url.host,
          r'''
      set -eu
      profile="$HOME/Downloads/ScreenRobin/screens-qa-1227"
      test -d "$profile" || profile="$HOME/Downloads/Hermes Screens/screens-qa-1227"
      cd "$profile"
      test -z "$(find Inbox -name '.part-*' -print -quit)"
      test ! -e Outbox/Sample
      cp -r Inbox/Transfer*/Sample Outbox/
    ''',
        ]);
        expect(cp.exitCode, 0);
        final batch = TransferBatch(screen, destination: tmp.path);
        await batch.run();
        final received = tmp.listSync().singleWhere(
          (e) => e.path.contains('/Hermes '),
        );
        final copy = File('${received.path}/Sample/π data.bin');
        expect(
          await sha256.bind(copy.openRead()).first,
          await sha256.bind(file.openRead()).first,
        );
        expect(await File('${received.path}/Sample/empty').length(), 0);
        expect(
          await Directory('${received.path}/Sample/child').exists(),
          isTrue,
        );
      } finally {
        await s?.close();
        rpc?.close();
        api.close();
        await tmp.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
