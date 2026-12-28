import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/remote_keyboard.dart';
import 'package:hermes_screens/rfb.dart';

void main() {
  const ctrl = 0xffe3, shift = 0xffe1, alt = 0xffe9;
  final events = <(int, List<int>)>[];
  final transfers = <String>[];
  Future<void> start(
    WidgetTester t, {
    Size size = const Size(428, 510),
    bool macHost = false,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    events.clear();
    transfers.clear();
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Column(
            children: [
              const SizedBox(height: 48),
              const Spacer(),
              RemoteKeyboard(
                (k, m) => events.add((k, m)),
                () {},
                macHost: macHost,
                copy: () => transfers.add('copy'),
                paste: () => transfers.add('paste'),
              ),
            ],
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = label.endsWith(' keys')
        ? find.byTooltip(label)
        : find.text(label).first;
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
    expect(t.testTextInput.isVisible, isTrue, reason: label);
    expect(
      t.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
  }

  testWidgets('Mac Edit and Shell keep Command and Control distinct', (
    t,
  ) async {
    await start(t, macHost: true, size: const Size(320, 510));
    expect(find.text('Cmd'), findsOneWidget);
    expect(find.text('Ctrl'), findsOneWidget);
    await tap(t, 'More keys');
    await tap(t, 'Select all');
    expect(events.single.$2, [0xffeb]);
    await tap(t, 'Redo');
    expect(events.last.$2, [0xffeb, shift]);
    await tap(t, 'Shell');
    await tap(t, 'Ctrl+C');
    expect(events.last.$2, [ctrl]);
    expect(transfers, isEmpty);
  });

  testWidgets(
    'Edit uses the device clipboard, Shell uses remote-only shortcuts',
    (t) async {
      await start(t);
      expect(find.text('→').hitTestable(), findsOneWidget);
      final state = t.state(find.byType(EditableText));
      await tap(t, 'More keys');
      await tap(t, 'Select all');
      await tap(t, 'Copy');
      await tap(t, 'Paste');
      expect(transfers, ['copy', 'paste']);
      expect(events.length, 1);
      expect(events.single.$1, 97);
      expect(events.single.$2, [ctrl]);
      await tap(t, 'Redo');
      expect(events.last.$1, 90);
      expect(events.last.$2, [ctrl, shift]);
      await tap(t, 'Shell');
      await tap(t, 'Ctrl+C');
      expect(events.last.$1, 99);
      expect(events.last.$2, [ctrl]);
      await tap(t, 'Ctrl+⇧V');
      expect(events.last.$1, 86);
      expect(events.last.$2, [ctrl, shift]);
      expect(transfers, ['copy', 'paste']);
      await tap(t, '#+=');
      await tap(t, '|');
      expect(events.last.$1, 124);
      await tap(t, 'Fewer keys');
      expect(t.state(find.byType(EditableText)), same(state));
    },
  );

  testWidgets(
    'Function keys and combined modifiers work across panel changes',
    (t) async {
      await start(t);
      await tap(t, 'Ctrl');
      await tap(t, 'Alt');
      await tap(t, 'More keys');
      await tap(t, 'F1–12');
      for (var i = 1; i <= 12; i++) {
        await tap(t, 'F$i');
        expect(events.last.$1, 0xffbd + i);
        expect(events.last.$2, i == 1 ? [ctrl, alt] : isEmpty);
      }
      await tap(t, 'Move');
      await tap(t, 'Super');
      await tap(t, 'Fewer keys');
      expect(find.text('Super'), findsOneWidget);
      await tap(t, '↑');
      expect(events.last.$2, [0xffeb]);
      expect(find.text('Super'), findsNothing);
      await tap(t, 'More keys');
      await tap(t, '⇧ Tab');
      expect(events.last.$2, [shift]);
      expect(events.last.$1, 0xff09);
      await tap(t, 'End');
      expect(events.last.$1, 0xff57);
    },
  );

  testWidgets(
    'Lock, unlock and repeat stop at release, cancel, drag away or disposal',
    (t) async {
      await start(t);
      await t.longPress(find.text('Shift'));
      await t.pumpAndSettle();
      expect(find.byIcon(Icons.lock_rounded), findsOneWidget);
      await tap(t, '←');
      await tap(t, '←');
      expect(events.every((e) => e.$2.single == shift), isTrue);
      await tap(t, 'Shift');
      expect(find.byIcon(Icons.lock_rounded), findsNothing);
      await tap(t, 'Ctrl');
      for (final action in ['up', 'cancel', 'away', 'dispose']) {
        events.clear();
        final gesture = await t.startGesture(t.getCenter(find.text('→')));
        await t.pump(const Duration(milliseconds: 540));
        await t.pump(const Duration(milliseconds: 240));
        expect(events.length, greaterThan(2));
        expect(events.every((e) => e.$1 == 0xff53), isTrue);
        if (action == 'up') {
          expect(events.every((e) => e.$2.single == ctrl), isTrue);
          await gesture.up();
        } else {
          expect(events.every((e) => e.$2.isEmpty), isTrue);
          if (action == 'cancel') await gesture.cancel();
          if (action == 'away') await gesture.moveBy(const Offset(0, -90));
          if (action == 'dispose') await t.pumpWidget(const SizedBox());
        }
        final count = events.length;
        await t.pump(const Duration(milliseconds: 500));
        expect(events.length, count, reason: action);
        if (action == 'dispose' || action == 'away') await gesture.up();
      }
    },
  );

  for (final size in [
    const Size(320, 335),
    const Size(390, 460),
    const Size(754, 163),
    const Size(568, 110),
  ]) {
    testWidgets('Toolbar keeps a usable viewport at $size', (t) async {
      await start(t, size: size);
      if (size.width >= 390) {
        expect(find.text('→').hitTestable(), findsOneWidget);
      }
      await tap(t, 'More keys');
      expect(
        t.getSize(find.byType(RemoteKeyboard)).height,
        lessThan(size.height - 48),
      );
      if (size.height >= 146) await tap(t, 'Move');
      await tap(t, 'PgDn');
      expect(events.last.$1, 0xff56);
      await tap(t, 'Fewer keys');
      expect(t.getSize(find.byType(RemoteKeyboard)).height, 44);
      expect(t.takeException(), isNull);
    });
  }

  test('One complete keystroke uses a single ordered frame', () {
    final sent = <List<int>>[];
    final rfb = Rfb(const Stream.empty(), sent.add, (_, _, _) {});
    rfb.chord(67, [ctrl, shift]);
    expect(sent.single, [
      for (final (code, down) in [
        (ctrl, 1),
        (shift, 1),
        (67, 1),
        (67, 0),
        (shift, 0),
        (ctrl, 0),
      ]) ...[4, down, 0, 0, 0, 0, code >> 8, code & 255],
    ]);
    rfb.close();
  });
}
