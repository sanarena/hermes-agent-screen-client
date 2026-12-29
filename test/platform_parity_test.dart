import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/mac_host_plan.dart';
import 'package:hermes_screens/transfers.dart';

void main() {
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
