import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/mac_host_plan.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart' show Login;
import 'package:hermes_screens/rdp.dart';
import 'package:hermes_screens/transfers.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets(
    'Add server exposes every connection family',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final library = Library(await SharedPreferences.getInstance());
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: Login(library, null))),
      );
      final dropdown = tester.widget<DropdownButton<String>>(
        find.byType(DropdownButton<String>),
      );
      expect(
        dropdown.items!.map((item) => item.value),
        unorderedEquals([
          'hermes',
          'openclaw',
          'agentZero',
          'rtc',
          'proxmox',
          if (rdpAvailable ||
              const String.fromEnvironment('RDP_TEST_LIBRARY').isNotEmpty)
            'rdp',
          'ssh',
          'vnc',
        ]),
      );
      await tester.tap(find.text('Hermes Agent Screens').last);
      await tester.pumpAndSettle();
      final ssh = find.text('SSH · Terminal & SFTP').last;
      await tester.ensureVisible(ssh);
      await tester.tap(ssh);
      await tester.pumpAndSettle();
      expect(find.text('SSH · Terminal & SFTP'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.iOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.android,
    }),
  );

  test('Workspace manifests keep only the local file name', () {
    expect(
      localName(r'C:\Users\Example\document.txt', windows: true),
      'document.txt',
    );
    expect(
      localName('/home/example/document.txt', windows: false),
      'document.txt',
    );
    expect(localName(r'\\example\files\A folder', windows: true), 'A folder');
    expect(validRelativeName('team/文件.txt', windows: true), isTrue);
    for (final name in [
      'con',
      'aux.txt',
      'test/prn.JPG',
      'com1',
      'file*',
      'file?',
      'file.',
      'file ',
      'A:B',
      r'..\other',
      '../other',
      '/root',
    ]) {
      expect(validRelativeName(name, windows: true), isFalse, reason: name);
    }
    expect(validRelativeName('test/aux.txt', windows: false), isTrue);
  });

  test('Remembered sharing requires the same desktop display', () {
    const plan = MacHostPlan(
      true,
      false,
      true,
      source: 'screen:2',
      label: 'Monitor B',
    );
    final saved = MacHostPlan.read(plan.encode(), display: true)!;
    expect(saved.matches({'screen:2': 'Monitor B'}), isTrue);
    expect(saved.matches({'screen:2': 'Monitor A'}), isFalse);
    expect(saved.matches({'screen:1': 'Monitor B'}), isFalse);
    expect(saved.matches({}), isFalse);
    expect(MacHostPlan.read(plan.encode()), isNull);
    expect(MacHostPlan.read('[true,true,true]', display: true), isNull);
    expect(MacHostPlan.read('[true,true,true,"",""]', display: true), isNull);
  });
}
