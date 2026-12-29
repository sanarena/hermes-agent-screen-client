import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/proxmox.dart';
import 'package:hermes_screens/proxmox_picker.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'proxmox_test.dart' show Fixture, account, secret;

void main() {
  testWidgets(
    'Phone adds a console after certificate verification and discovery',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 760);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final library = Library(await SharedPreferences.getInstance());
      final fixture = Fixture();
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() async {
        HttpOverrides.global = overrides;
        await fixture.host.close(force: true);
      });
      await t.runAsync(fixture.start);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<Server>(
                  context: context,
                  builder: (_) => Login(library, null),
                ),
                child: const Text('Add'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String text) async {
        final match = find.text(text).last;
        await t.ensureVisible(match);
        await t.tap(match);
        await t.pumpAndSettle();
      }

      Future<void> submit(String button, String target) async {
        await t.runAsync(() async {
          await t.tap(find.text(button));
          for (int i = 0; i < 60; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
            await t.pump();
            if (find.text(target).evaluate().isNotEmpty) break;
          }
        });
        await t.pumpAndSettle();
        expect(find.text(target), findsOneWidget);
      }

      await tap('Add');
      await tap('Hermes Agent Screens');
      await tap('Proxmox VE · VM consoles');
      await t.enterText(find.byType(TextField).first, fixture.uri.authority);
      await submit('Continue', 'User or API token ID');
      expect(fixture.requests, 0);
      await t.enterText(find.byType(TextField).first, account);
      await t.enterText(find.byType(TextField).last, secret);
      await submit('Find VMs', 'Development');
      await tap('Development');
      await submit('Save & connect', 'Add');
      expect(library.servers.single.url.path, '/101');
      expect(library.servers.single.pin, fixture.identity.pin);
      expect(library.servers.single.account, account);
    },
  );

  testWidgets('VM picker filters the cluster and only saves new running VMs', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ProxmoxPicker(
            [
              ProxmoxVm(101, 'Build', 'alpha', 'running'),
              ProxmoxVm(102, 'Mail', 'beta', 'stopped'),
              ProxmoxVm(103, 'Saved', 'gamma', 'running'),
            ],
            {103},
          ),
        ),
      ),
    );
    expect(
      tester
          .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
          .map((w) => w.onChanged != null),
      [true, false, false],
    );
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pump();
    expect(find.text('Mail'), findsNothing);
    await tester.tap(find.text('Build'));
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
      isTrue,
    );
  });
}
