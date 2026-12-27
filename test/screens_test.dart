import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('Only HTTPS endpoints without credentials or paths', () {
    expect(address('127.0.0.1').port, 9120);
    expect(address('vm.local:9122').origin, 'https://vm.local:9122');
    for (final bad in [
      'http://vm:9120',
      'https://user@vm',
      'https://vm/path',
      'vm:65536',
      'vm?token',
      '',
    ]) {
      expect(() => address(bad), throwsA(isA<Problem>()));
    }
  });
  test('Keyboard encodes text, special keys and supplementary Unicode', () {
    expect(symbol(LogicalKeyboardKey.keyA, 'a'), 97);
    expect(symbol(LogicalKeyboardKey.arrowRight, null), 0xff53);
    expect(symbol(LogicalKeyboardKey.keyP, 'π'), 0x10003c0);
  });
  test(
    'Fragmented RFB frames, overlapping CopyRect and keyboard/pointer packets',
    () async {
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
        2,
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
        1,
        2,
        3,
        0,
        4,
        5,
        6,
        0,
        7,
        8,
        9,
        0,
        0,
        1,
        0,
        0,
        0,
        2,
        0,
        1,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        0,
      ];
      final sends = <List<int>>[];
      late Rfb rfb;
      Uint8List? painted;
      rfb = Rfb(Stream.fromIterable(bytes.map((v) => [v])), sends.add, (
        rgba,
        w,
        h,
      ) {
        painted = rgba;
        rfb.close();
      });
      await rfb.run();
      expect(painted, [1, 2, 3, 255, 1, 2, 3, 255, 4, 5, 6, 255]);
      rfb.key(0xffe3, true);
      rfb.pointer(1234, 56, 1);
      expect(sends[sends.length - 2], [4, 1, 0, 0, 0, 0, 255, 227]);
      expect(sends.last, [5, 1, 4, 210, 0, 56]);
    },
  );
  testWidgets('Fresh installs have no servers and allow adding the first', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final library = Library(prefs);
    await t.pumpWidget(Screens(library));
    await t.pumpAndSettle();
    expect(library.servers, isEmpty);
    expect(prefs.getString('servers'), isNull);
    expect(find.text('Sign in'), findsNothing);
    await t.tap(find.text('Add your first server'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField).first).controller!.text,
      isEmpty,
    );
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(library.servers, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  for (final size in [
    const Size(320, 640),
    const Size(390, 844),
    const Size(800, 600),
    const Size(1440, 900),
  ]) {
    testWidgets('Cached library, filters, favorites and login at $size', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        'servers': jsonEncode([
          {
            'label': 'Workstation',
            'url': 'https://example.test:9120',
            'pin': 'test',
            'names': {'default': 'Home', 'writer': 'Writer'},
            'running': ['default'],
            'stars': [],
          },
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      await tester.pumpWidget(Screens(library));
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Writer'), findsNothing);
      await tester.tap(find.text('All profiles'));
      await tester.pumpAndSettle();
      expect(find.text('Writer'), findsOneWidget);
      await tester.ensureVisible(find.byTooltip('Star').first);
      await tester.tap(find.byTooltip('Star').first);
      await tester.pumpAndSettle();
      expect(Library(prefs).servers.single.stars, contains('default'));
      await tester.enterText(find.byType(TextField), 'wri');
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsNothing);
      expect(find.text('Writer'), findsOneWidget);
      await tester.ensureVisible(find.text('Writer'));
      await tester.tap(find.text('Writer'));
      await tester.pumpAndSettle();
      expect(find.text('Password'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  }
}
