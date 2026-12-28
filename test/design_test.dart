import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/screen_art.dart';
import 'package:hermes_screens/switcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final size in [
    const Size(320, 640),
    const Size(844, 390),
    const Size(1440, 900),
  ]) {
    for (final scale in [1.0, 1.5]) {
      testWidgets(
        'Welcome, connection picker and screen gallery at $size, text $scale',
        (t) async {
          t.view.devicePixelRatio = 1;
          t.view.physicalSize = size;
          t.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(t.view.reset);
          addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
          SharedPreferences.setMockInitialValues({});
          final library = Library(await SharedPreferences.getInstance());
          await t.pumpWidget(Screens(library));
          await t.pumpAndSettle();
          await t.ensureVisible(find.text('Add your first server'));
          await t.pumpAndSettle();
          await t.tap(find.text('Add your first server'));
          await t.pumpAndSettle();
          expect(find.text('Hermes Agent Screens'), findsOneWidget);
          await t.tap(find.text('Cancel'));
          await t.pumpAndSettle();
          for (final (label, kind, host) in [
            ('Design studio', DeviceKind.mac, 'vnc://studio.example:5900'),
            ('Office PC', DeviceKind.rdp, 'rdp://pc.example:3389'),
            ('Development', DeviceKind.linux, 'vnc://linux.example:5900'),
          ]) {
            final address = Uri.parse(host);
            library.add(
              label,
              address,
              'pin',
              device: DirectDevice(kind, address),
            );
          }
          await t.pumpAndSettle();
          final first = find.text('Design studio');
          await t.ensureVisible(first);
          await t.pumpAndSettle();
          final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
          await mouse.addPointer(location: t.getCenter(first));
          await t.pumpAndSettle();
          expect(t.binding.hasScheduledFrame, isFalse);
          expect(find.text('Connect to see a preview'), findsWidgets);
          await mouse.removePointer();
          await t.pumpWidget(const SizedBox());
        },
      );
    }
  }
  testWidgets('Switcher stays readable with larger text and reduced motion', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 640);
    addTearDown(t.view.reset);
    Widget strip(int current) => MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(
          disableAnimations: true,
          textScaler: TextScaler.linear(1.7),
        ),
        child: Scaffold(
          bottomNavigationBar: ScreenStrip(
            [
              for (int i = 0; i < 5; i++)
                ScreenTab(
                  i,
                  'Design $i',
                  'Studio',
                  () {},
                  status: 'Control',
                  preview: noThumbnail,
                ),
            ],
            current,
            () {},
          ),
        ),
      ),
    );
    await t.pumpWidget(strip(0));
    await t.pumpAndSettle();
    await t.pumpWidget(strip(4));
    await t.pump();
    expect(t.getCenter(find.text('Design 4')).dx, lessThan(320));
    expect(t.binding.hasScheduledFrame, isFalse);
  });
  test('Artwork stays static unless a screen identity changes', () {
    expect(
      const ScreenArt.welcome().shouldRepaint(const ScreenArt.welcome()),
      isFalse,
    );
    expect(
      const ScreenArt.placeholder('a')
          .shouldRepaint(const ScreenArt.placeholder('a')),
      isFalse,
    );
    expect(
      const ScreenArt.placeholder('a')
          .shouldRepaint(const ScreenArt.placeholder('b')),
      isTrue,
    );
  });
}
