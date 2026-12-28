import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/transfers.dart';

class _Host extends Hermes {
  _Host() : super(Uri.parse('https://host.test'), 'pin', {}, (_) async {});
  final sent = Completer<void>();
  final response = Completer<Json>();
  final requests = <Json>[];
  @override
  Future<Json> request(String path, {Json? body, bool post = false}) async {
    requests.add(body!);
    if (body['op'] == 'send' || body['op'] == 'receive') {
      sent.complete();
      return response.future;
    }
    return {};
  }
}

void main() {
  for (final upload in [true, false]) {
    test(
      'Cancel pending ${upload ? "send" : "receive"} releases remote transfer when token arrives',
      () async {
        final host = _Host();
        final temp = await Directory.systemTemp.createTemp('screens-test');
        final session =
            Session(
                host,
                () => throw StateError('unexpected'),
                'sample',
                (_, _, _) {},
                () {},
              )
              ..active = true
              ..control = true
              ..viewer = 'viewer'
              ..display = ':3';
        try {
          final batch = TransferBatch(
            session,
            sources: upload ? [temp.path] : null,
            destination: upload ? null : temp.path,
          );
          final run = batch.run();
          await host.sent.future;
          batch.canceled = true;
          host.response.complete({
            'token': 'late',
            'entries': [
              {'name': 'item', 'size': 1},
            ],
          });
          await expectLater(run, throwsA(isA<Problem>()));
          expect(host.requests.last['op'], 'cancel');
          expect(host.requests.last['token'], 'late');
          expect(await temp.list().isEmpty, isTrue);
        } finally {
          await session.close();
          host.close();
          await temp.delete(recursive: true);
        }
      },
    );
  }
}
