import 'dart:convert';
import 'dart:io';

import 'package:hermes_screens/hermes.dart';

Future<void> main() async {
  final config = jsonDecode(File('.local.json').readAsStringSync());
  for (final entry in (config['HERMES_HOSTS'] as String).split(',')) {
    final parts = entry.split('|'), url = address(parts[1]);
    final api = Hermes(url, parts.last, {}, (_) async {});
    try {
      if (await inspectCertificate(url) != parts.last) {
        throw StateError('Certificate changed');
      }
      stdout.writeln(
        '${parts.first}  ${await api.request("/api/auth/providers")}',
      );
    } finally {
      api.close();
    }
  }
}
