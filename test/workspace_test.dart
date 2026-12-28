import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/remote_keyboard.dart';
import 'package:hermes_screens/session_policy.dart';
import 'package:hermes_screens/transfers.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/streaming.dart';

void main() {
  testWidgets(
    'Focus timer survives status polling and cancels on early return',
    (t) async {
      int releases = 0, resumes = 0;
      late FocusPolicy policy;
      policy = FocusPolicy(
        release: () async {
          releases++;
          policy.ownership(false);
          return 9;
        },
        resume: (epoch) async {
          expect(epoch, 9);
          resumes++;
          policy.ownership(true);
        },
        changed: () {},
      );
      policy.ownership(true);
      policy.focus(false);
      await t.pump(const Duration(seconds: 19));
      policy.focus(true);
      await t.pump(const Duration(seconds: 1));
      expect(releases, 0);
      policy.focus(false);
      await t.pump(const Duration(seconds: 12));
      policy.ownership(true);
      await t.pump(const Duration(seconds: 8));
      expect(releases, 1);
      expect(policy.waiting, isTrue);
      policy.focus(true);
      expect(resumes, 1);
      policy.configure(0);
      policy.focus(false);
      await t.pump(const Duration(seconds: 60));
      expect(releases, 1);
      policy.dispose();
    },
  );
  testWidgets(
    'In-flight hand-back handles a fast return or explicit cancellation',
    (t) async {
      for (final cancel in [false, true]) {
        final end = Completer<int>();
        int resumes = 0;
        final policy = FocusPolicy(
          release: () => end.future,
          resume: (_) async {
            resumes++;
          },
          changed: () {},
        );
        policy.ownership(true);
        policy.focus(false);
        await t.pump(const Duration(seconds: 20));
        policy.focus(true);
        policy.ownership(false, other: cancel);
        end.complete(3);
        await t.pump();
        expect(resumes, cancel ? 0 : 1);
        policy.dispose();
      }
    },
  );
  testWidgets(
    'Keyboard commits marked text once and forwards backspace and modifiers',
    (t) async {
      final calls = <(int, List<int>)>[];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemoteKeyboard((k, m) => calls.add((k, m)), () {}),
          ),
        ),
      );
      await t.pumpAndSettle();
      t.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'あ',
          composing: TextRange(start: 0, end: 1),
        ),
      );
      expect(calls, isEmpty);
      t.testTextInput.updateEditingValue(const TextEditingValue(text: '愛'));
      expect(calls.single.$1, 0x100611b);
      t.testTextInput.updateEditingValue(TextEditingValue.empty);
      expect(calls.last.$1, 0xff08);
      await t.tap(find.text('Ctrl'));
      await t.pump();
      t.testTextInput.updateEditingValue(const TextEditingValue(text: 'aπ'));
      expect(calls[2].$2, [0xffe3]);
      expect(calls.last.$2, isEmpty);
      expect(calls.last.$1, 0x10003c0);
    },
  );
  test('Reject unsafe path components and hidden items', () {
    for (final bad in [
      '/a',
      'b//c',
      '../a',
      'a/.secret',
      'a/..',
      'a\\b',
      'a:b',
      'a\n',
    ]) {
      expect(validRelativeName(bad), isFalse);
    }
    expect(validRelativeName('Regular/試験 1.jpg'), isTrue);
  });
  test('Low bandwidth requests 16-bit RFB, decodes primary colors and marks dirty tiles', () async {
    final bytes = [
      ...ascii.encode('RFB 003.008\n'),
      1,
      1,
      0,
      0,
      0,
      0,
      0,
      3,
      0,
      1,
      ...List.filled(20, 0),
      0,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      3,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      248,
      224,
      7,
      31,
      0,
    ];
    final sends = <List<int>>[];
    late Rfb rfb;
    late Uint8List painted;
    rfb = Rfb(Stream.value(bytes), sends.add, (rgba, _, _) {
      painted = rgba;
      rfb.close();
    });
    rfb.meter = StreamMeter()..mode = StreamMode.economy;
    await rfb.run();
    expect(sends.any((p) => p.length == 20 && p[4] == 16), isTrue);
    expect(painted, [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255]);
    expect(rfb.changed, {0});
  });
}
