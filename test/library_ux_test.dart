import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/pairing_widgets.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:hermes_screens/switcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'previews_test.dart' show PreviewStub, fixture;

void main() {
  late Library library;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'showPreviews': false});
    library = Library(await SharedPreferences.getInstance());
  });
  test('Code entry groups text and retains the caret during edits', () {
    const fmt = CodeFormatter();
    TextEditingValue type(String value, int position) => fmt.formatEditUpdate(
      TextEditingValue.empty,
      TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: position),
      ),
    );
    expect(type('abCD ef35', 9).text, 'ABCD-EF35');
    expect(type('abcde', 5).selection.extentOffset, 6);
    expect(type('abce-fghj', 2).selection.extentOffset, 2);
    expect(type('ABCD-', 5).text, 'ABCD');
    expect(type('ab cd e-fghj', 8), TextEditingValue.empty);
  });
  testWidgets('Library shortcuts work before setup and after adding a server', (
    t,
  ) async {
    await t.pumpWidget(Screens(library));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.f1);
    await t.pumpAndSettle();
    expect(find.text('Library shortcuts'), findsOneWidget);
    await t.tap(find.text('Done'));
    await t.pumpAndSettle();
    Future<void> chord(LogicalKeyboardKey key) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
    }

    await chord(LogicalKeyboardKey.keyJ);
    expect(find.byTooltip('Paste code'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    library.add('Example', Uri.parse('https://desktop.example'), '');
    await t.pumpAndSettle();
    await chord(LogicalKeyboardKey.keyK);
    expect(
      t.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );
    await t.enterText(find.byType(TextField), 'missing');
    await t.pumpAndSettle();
    await chord(LogicalKeyboardKey.keyF);
    final field = t.widget<TextField>(find.byType(TextField));
    expect(
      field.controller!.selection.textInside(field.controller!.text),
      'missing',
    );
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(field.controller!.text, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'Paste is explicit. Clearing and validating a partial code stay local',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      int reads = 0;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            reads++;
            return {'text': 'abcd ef35'};
          }
          return null;
        },
      );
      await t.pumpWidget(Screens(library));
      await t.tap(find.text('Enter a code'));
      await t.pumpAndSettle();
      expect(reads, 0);
      await t.tap(find.byTooltip('Paste code'));
      await t.pumpAndSettle();
      expect(find.text('ABCD-EF35'), findsOneWidget);
      expect(reads, 1);
      await t.tap(find.byTooltip('Clear code'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).first, 'Abc');
      await t.tap(find.text('Connect'));
      await t.pumpAndSettle();
      expect(find.textContaining('all eight'), findsOneWidget);
      expect(library.servers, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('Copy uses only the formatted invitation and shows success', (
    t,
  ) async {
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      },
    );
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Invitation(
            'ABCDEFGH',
            DateTime.now().add(const Duration(minutes: 4)),
          ),
        ),
      ),
    );
    await t.tap(find.text('Copy code'));
    await t.pump();
    expect(copied, 'ABCD-EFGH');
    expect(find.text('Copied'), findsOneWidget);
    await t.pump(const Duration(seconds: 3));
    expect(find.text('Copy code'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'Filter by protocol, reset, change order and use a secondary click',
    (t) async {
      final device = Uri.parse('rdp://pc.example:3389');
      final pc = library.add(
        'Office',
        device,
        'pin',
        device: DirectDevice(DeviceKind.rdp, device),
      );
      final lab = Uri.parse('vnc://lab.example:5900');
      library.add(
        'Studio',
        lab,
        'pin',
        device: DirectDevice(DeviceKind.linux, lab),
      );
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      expect(find.text('Devices'), findsOneWidget);
      await t.enterText(find.byType(TextField), 'rdp off');
      await t.pumpAndSettle();
      expect(find.text('Office'), findsOneWidget);
      expect(find.text('Studio'), findsNothing);
      await t.enterText(find.byType(TextField), 'no-result');
      await t.pumpAndSettle();
      await t.tap(find.text('Reset filters'));
      await t.pumpAndSettle();
      expect(find.text('Studio'), findsOneWidget);
      await t.tap(find.byTooltip('Sort screens'));
      await t.pumpAndSettle();
      await t.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'Name A–Z'),
      );
      await t.pumpAndSettle();
      expect(library.prefs.getString('libraryOrder'), 'name');
      await t.tap(
        find.byKey(ValueKey((pc, Server.desktop))),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await t.pumpAndSettle();
      expect(find.text('Copy address'), findsOneWidget);
      expect(find.text('Edit connection'), findsOneWidget);
      expect(find.byType(Viewer), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Back returns to library without closing hidden sessions. Recent history can be undone.',
    (t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windows,
        (call) async => false,
      );
      final server = library.add(
        'Studio',
        Uri.parse('https://studio.example:9120'),
        'pin',
      );
      server.api.close();
      final fake = PreviewStub((await t.runAsync(fixture))!);
      server
        ..api = fake
        ..fresh = true
        ..locked = false;
      server.names.addAll({'a': 'Atlas', 'b': 'Beta'});
      server.running.addAll(server.names.keys);
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      for (final n in ['a', 'b']) {
        await t.tap(find.byKey(ValueKey((server, n))));
        await t.pumpAndSettle();
        expect(find.byType(Viewer), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(find.byType(Viewer), findsNothing);
      }
      expect(find.byType(Viewer, skipOffstage: false), findsNWidgets(2));
      expect(
        t.widget<ScreenStrip>(find.byType(ScreenStrip)).entries,
        hasLength(2),
      );
      expect(library.prefs.getStringList('libraryRecent'), hasLength(2));
      await t.tap(find.byTooltip('Sort screens'));
      await t.pumpAndSettle();
      await t.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'Recently opened'),
      );
      await t.pumpAndSettle();
      expect(
        t.getTopLeft(find.byKey(ValueKey((server, 'b')))).dy,
        lessThan(t.getTopLeft(find.byKey(ValueKey((server, 'a')))).dy),
      );
      await t.tap(find.byTooltip('Sort screens'));
      await t.pumpAndSettle();
      await t.tap(find.text('Clear recent history'));
      await t.pumpAndSettle();
      expect(library.prefs.containsKey('libraryRecent'), false);
      await t.tap(find.text('Undo'));
      await t.pumpAndSettle();
      expect(library.prefs.getStringList('libraryRecent'), hasLength(2));
      await t.pumpWidget(const SizedBox());
      fake.close();
    },
  );
}
