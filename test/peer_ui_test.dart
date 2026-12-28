import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/host_panel.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/peer_host.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _PanelHost extends PeerHost {
  bool enabled = true;
  @override
  bool get running => enabled;
  @override
  String get endpoint => 'desk.test:5943';
  @override
  String get pin => 'abcd' * 16;
  @override
  void stop() {
    enabled = false;
    super.stop();
  }
}

void main() {
  testWidgets(
    'A small phone offers WebRTC separately and verifies the host before asking for a code',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      await t.pumpWidget(
        Screens(Library(await SharedPreferences.getInstance())),
      );
      for (final title in [
        'Add your first server',
        'Hermes Agent Screens',
        'Hermes Screens · WebRTC',
      ]) {
        await t.tap(find.text(title).last);
        await t.pumpAndSettle();
      }
      expect(
        find.textContaining('On the remote desktop, open Hermes Screens'),
        findsOneWidget,
      );
      expect(find.text('Continue'), findsOneWidget);
      expect(find.text('VNC password'), findsNothing);
      expect(find.text('Pairing code'), findsNothing);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
    },
  );
  testWidgets('The hosting bar remains usable in a narrow Mac window', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(440, 360);
    addTearDown(t.view.reset);
    final host = _PanelHost();
    addTearDown(host.dispose);
    var opened = false;
    await t.pumpWidget(
      MaterialApp(home: Scaffold(body: HostingBar(host, () => opened = true))),
    );
    expect(find.textContaining('desk.test'), findsOneWidget);
    await t.tap(find.text('Manage'));
    expect(opened, isTrue);
    await t.tap(find.text('Stop hosting'));
    await t.pumpAndSettle();
    expect(find.textContaining('desk.test'), findsNothing);
  });
}
