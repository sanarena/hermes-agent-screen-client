import 'dart:convert';
import 'dart:io';

import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/rfb.dart';

Future<void> main(List<String> args) async {
  final config = jsonDecode(File('.local.json').readAsStringSync());
  final parts = (config['HERMES_HOSTS'] as String).split(',').first.split('|');
  final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
  Rpc? rpc;
  try {
    stdin.echoMode = false;
    stdout.write('Hermes password: ');
    final password = stdin.readLineSync()!;
    stdin.echoMode = true;
    final timer = Stopwatch()..start();
    await api.login('admin', password);
    stdout.writeln('Signed in ${timer.elapsedMilliseconds}ms');
    final names = await api.live();
    stdout.writeln('Running $names ${timer.elapsedMilliseconds}ms');
    final profiles = (await api.request('/api/profiles'))['profiles'] as List;
    stdout.writeln(
      'Profiles ${profiles.map((p) => p["name"]).toList()} ${timer.elapsedMilliseconds}ms',
    );
    rpc = await api.gateway();
    stdout.writeln('Gateway ${timer.elapsedMilliseconds}ms');
    for (final profile in {...?names, ...args}) {
      final status = await rpc.call('display.status', profile);
      stdout.writeln(
        '$profile -> ${status["profile"]} ${status["display"]} ${status["running"]} ${status["installed"]} ${status["lease"]["holder"]} ${status["blocker"]} ${timer.elapsedMilliseconds}ms',
      );
    }
    if (names != null && names.isNotEmpty) {
      final info = await rpc.call('display.observe', names.first);
      final ws = await api.socket('/api/display/ws', {
        'display_ticket': info['ticket'],
      });
      late Rfb rfb;
      rfb = Rfb(ws, ws.add, (bytes, w, h) {
        stdout.writeln(
          'Received $w x $h watch-only ${timer.elapsedMilliseconds}ms',
        );
        rfb.close();
        ws.close();
      });
      await rfb.run().timeout(const Duration(seconds: 20));
    }
  } finally {
    rpc?.close();
    api.close();
    stdin.echoMode = true;
  }
}
