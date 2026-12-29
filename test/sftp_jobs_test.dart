import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/sftp_documents.dart';
import 'package:hermes_screens/sftp_jobs.dart';

class _Client implements SftpClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('Workers pause at a chunk, resume and cancel without blocking other sessions', () async {
    final a = SftpQueue(_Client.new, () {});
    final b = SftpQueue(_Client.new, () {});
    final gate = Completer<void>();
    final first = a.add('Copy', 'First', (task) async {
      task.progress(5, 10);
      await gate.future;
      await task.checkpoint();
      task.progress(10, 10);
    });
    final next = a.add('Copy', 'Second', (task) async {
      await task.checkpoint();
    });
    a.control(first.id, 'pause');
    gate.complete();
    final independent = b.add('Upload', 'Independent', (task) async {
      await task.checkpoint();
    });
    expect(await independent.result.future, isTrue);
    expect(first.done, 5);
    expect(first.state, JobState.paused);
    expect(next.state, JobState.queued);
    a.control(first.id, 'resume');
    expect(await first.result.future, isTrue);
    expect(first.done, 10);
    expect(await next.result.future, isTrue);
    final stop = Completer<void>();
    final slow = a.add('Download', 'Large', (task) async {
      await stop.future;
      await task.checkpoint();
    });
    await Future<void>.delayed(Duration.zero);
    a.control(slow.id, 'pause');
    stop.complete();
    a.control(slow.id, 'cancel');
    expect(await slow.result.future, isFalse);
    expect(slow.state, JobState.canceled);
    a.close();
    b.close();
  });

  test(
    'Retry creates a clean attempt, canceled queued work never runs',
    () async {
      final queue = SftpQueue(_Client.new, () {});
      var attempts = 0;
      final initial = queue.add('Test', 'retry', (task) async {
        if (++attempts == 1) throw const Problem('Try again.');
      });
      expect(await initial.result.future, isFalse);
      queue.control(initial.id, 'retry');
      expect(await queue.jobs.single.result.future, isTrue);
      expect(attempts, 2);
      final gate = Completer<void>();
      final slow = queue.add('Test', 'running', (task) => gate.future);
      final blocked = queue.add(
        'Test',
        'queued',
        (task) async => fail('Canceled operation ran'),
      );
      queue.control(blocked.id, 'cancel');
      gate.complete();
      expect(await blocked.result.future, isFalse);
      expect(await slow.result.future, isTrue);
      queue.close();
    },
  );

  test(
    'Remote text editing rejects binary, invalid UTF-8 and oversized data',
    () {
      expect(plainText(Uint8List.fromList([97, 98])), 'ab');
      for (final data in [
        Uint8List(10),
        Uint8List.fromList([255]),
        Uint8List(editLimit + 1),
      ]) {
        expect(() => plainText(data), throwsA(isA<Problem>()));
      }
    },
  );
}
