import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/rdp.dart';
import 'package:hermes_screens/trackpad.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const title = 'Swap left and right mouse buttons';
  test('Swapped drag, chord and wheel masks remain stable through release', () {
    var swap = true;
    final events = <int>[];
    final pad =
        Trackpad((_, _, m) => events.add(m), () {}, swapButtons: () => swap)
          ..enabled = true
          ..layout(const Size(600, 400), const Size(600, 400));
    addTearDown(pad.dispose);
    const origin = Offset(30, 40);
    pad.mouse(origin, 1);
    expect(rdpMouseFlags(0, events.single), [0xA000]);
    swap = false;
    pad.mouse(const Offset(55, 60), 1);
    pad.tick(1 / 60);
    pad.wheel(const Offset(32, -32));
    pad.mouse(origin, 3);
    pad.mouse(origin, 7);
    pad.mouse(origin, 4);
    pad.cancel();
    pad.mouse(origin, 1);
    pad.mouse(origin, 0);
    expect(events, [4, 4, 68, 4, 12, 4, 6, 7, 1, 0, 1, 0]);
  });
  test('Single tap, two-finger tap and drag lock use the same mapping', () {
    final events = <int>[];
    final pad =
        Trackpad((_, _, m) => events.add(m), () {}, swapButtons: () => true)
          ..enabled = true
          ..layout(const Size(600, 400), const Size(600, 400));
    addTearDown(pad.dispose);
    Duration t(int ms) => Duration(milliseconds: ms);
    pad.down(1, Offset.zero, t(0));
    pad.up(1, t(70));
    pad.down(1, Offset.zero, t(500));
    pad.down(2, const Offset(55, 10), t(512));
    pad.up(1, t(570));
    pad.up(2, t(580));
    pad.dragLock = true;
    pad.down(1, Offset.zero, t(1000));
    pad.move(1, const Offset(35, 0), t(1030));
    pad.tick(1 / 60);
    pad.cancel();
    expect(events, [4, 0, 1, 0, 4, 4, 0]);
  });

  for (final previews in [false, true]) {
    testWidgets('Per-card mapping persists independently, previews $previews', (
      t,
    ) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({'showPreviews': previews});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final a = library.add('A', Uri.parse('https://one.test:9120'), 'pin');
      a.names.addAll({'default': 'Desktop', 'second': 'Second'});
      a.running.addAll(a.names.keys);
      final b = library.add('B', Uri.parse('https://two.test:9120'), 'pin');
      b.names['default'] = 'Other';
      b.running.add('default');
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pumpAndSettle();
      }

      final menu = find.descendant(
        of: find.byKey(ValueKey((a, 'default'))),
        matching: find.byTooltip('Screen options'),
      );
      await tap(menu);
      await tap(find.byType(CheckedPopupMenuItem<String>));
      expect(a.swapsButtons('default'), isTrue);
      expect(a.swapsButtons('second'), isFalse);
      expect(b.swapsButtons('default'), isFalse);
      expect(Library(prefs).servers.first.swapsButtons('default'), isTrue);
      await tap(menu);
      expect(
        t
            .widget<CheckedPopupMenuItem<String>>(
              find.byType(CheckedPopupMenuItem<String>),
            )
            .checked,
        isTrue,
      );
      await tap(find.byType(CheckedPopupMenuItem<String>));
      expect(Library(prefs).servers.first.swapsButtons('default'), isFalse);
      await t.pumpWidget(const SizedBox());
    });
  }
  for (final kind in [
    DeviceKind.rdp,
    DeviceKind.linux,
    DeviceKind.ios,
    DeviceKind.ssh,
  ]) {
    testWidgets('$kind offers mouse settings only for controllable screens', (
      t,
    ) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final url = deviceAddress('desktop.test', kind);
      final s = library.add(
        'Test',
        url,
        'pin',
        device: DirectDevice(kind, url),
      );
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Device options'));
      await t.pumpAndSettle();
      if (kind.viewOnly || kind == DeviceKind.ssh) {
        expect(find.text(title), findsNothing);
      } else {
        await t.tap(find.byType(CheckedPopupMenuItem<String>));
        await t.pumpAndSettle();
        expect(s.swapsButtons(Server.desktop), isTrue);
        expect(
          Library(prefs).servers.single.swapsButtons(Server.desktop),
          isTrue,
        );
      }
      await t.pumpWidget(const SizedBox());
    });
  }
}
