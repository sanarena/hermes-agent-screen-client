import 'dart:convert';
import 'dart:io';

import 'package:hermes_screens/hermes.dart';

Future<void> main(List<String> args) async {
  final entries = jsonDecode(
    File('.local.json').readAsStringSync(),
  )['HERMES_HOSTS'].toString().split(',');
  for (final entry in entries) {
    final parts = entry.split('|');
    final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
    try {
      try {
        await api.preview('default');
        throw StateError('Expected sign-in requirement');
      } on Problem catch (e) {
        stdout.writeln('${parts.first} anonymous access rejected ${e.code}');
        if (![401, 403, 302].contains(e.code)) rethrow;
      }
    } finally {
      api.close();
    }
  }
  if (args.contains('public')) return;
  final parts = entries.first.split('|');
  final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
  stdin.echoMode = false;
  stdout.write('Server password: ');
  final password = stdin.readLineSync()!;
  stdin.echoMode = true;
  Rpc? channel;
  try {
    await api.login('admin', password);
    final live = await api.live();
    if (live == null || live.isEmpty) throw StateError('No screens');
    final profile = live.first;
    channel = await api.gateway();
    final before = await channel.call('display.status', profile);
    final timer = Stopwatch()..start();
    final a = await api.preview(profile);
    stdout.writeln(
      'JPEG ${a["bytes"].length} bytes in ${timer.elapsedMilliseconds} ms. Next ${a["after"]}s',
    );
    timer.reset();
    final b = await api.preview(profile, known: a['id']);
    stdout.writeln(
      'Warm payload ${b["bytes"].length} bytes in ${timer.elapsedMilliseconds} ms',
    );
    if (b['bytes'].isNotEmpty || b['id'] != a['id']) {
      throw StateError('Cache miss');
    }
    final after = await channel.call('display.status', profile);
    if (before['lease']['epoch'] != after['lease']['epoch'] ||
        before['lease']['holder'] != after['lease']['holder']) {
      throw StateError('Control changed');
    }
    stdout.writeln('Verified no lease changes');
  } finally {
    channel?.close();
    api.close();
  }
}
