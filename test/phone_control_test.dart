import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/peer_stream.dart';
import 'package:hermes_screens/remote_keyboard.dart';

void main() {
  test('Android gesture control and typing require separate capabilities', () {
    for (final control in [null, false, true]) {
      for (final typing in [null, false, true]) {
        final host = PeerCapabilities({
          'platform': 'android',
          'control': control,
          'typing': typing,
        });
        expect(host.android, isTrue);
        expect(host.mac, isFalse);
        expect(host.control, control == true);
        expect(host.androidTyping, control == true && typing == true);
      }
    }
  });

  test('An iOS broadcast is always view-only', () {
    final host = PeerCapabilities({
      'platform': 'ios',
      'control': true,
      'typing': true,
    });
    expect(host.ios, isTrue);
    expect(host.control, isFalse);
    expect(host.androidTyping, isFalse);
  });

  test('Older desktop viewers retain Mac key mapping for legacy hosts', () {
    expect(PeerCapabilities({}).mac, isTrue);
    expect(PeerCapabilities({}).control, isFalse);
    for (final os in ['macos', 'linux', 'windows']) {
      final host = PeerCapabilities({'platform': os, 'control': true});
      expect(host.control, isTrue);
      expect(host.mac, os == 'macos');
      expect(host.android, isFalse);
    }
  });

  testWidgets(
    'Compact Android keyboard offers paste and selection, no desktop clipboard read',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 180);
      addTearDown(t.view.reset);
      var pastes = 0;
      final events = <(int, List<int>)>[];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemoteKeyboard(
              (k, m) => events.add((k, m)),
              () {},
              androidHost: true,
              paste: () => pastes++,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Copy'), findsNothing);
      expect(find.text('Alt'), findsNothing);
      await t.tap(find.text('Paste'));
      await t.tap(find.text('Select all'));
      expect(pastes, 1);
      expect(events.single.$1, 97);
      expect(events.single.$2, [0xffe3]);
      expect(t.testTextInput.isVisible, isTrue);
    },
  );
}
