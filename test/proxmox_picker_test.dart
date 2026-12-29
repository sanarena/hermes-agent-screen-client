import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/proxmox.dart';
import 'package:hermes_screens/proxmox_picker.dart';

void main() {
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
