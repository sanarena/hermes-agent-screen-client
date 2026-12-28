import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/rdp.dart';
import 'package:shared_preferences/shared_preferences.dart';

Finder field(String label) => find.widgetWithText(TextField, label);

Future<void> tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.tap(f);
  await t.pumpAndSettle();
}

void main() {
  late Library library;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    library = Library(await SharedPreferences.getInstance());
  });

  testWidgets(
    'Move a starred VNC card without carrying its password or duplicating a host',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      final url = deviceAddress('old.test', DeviceKind.mac);
      final server = library.add(
        'Desk',
        url,
        '',
        device: DirectDevice(DeviceKind.mac, url),
      );
      await server.unlockDevice('before', remember: true);
      server.star(Server.desktop);
      final other = deviceAddress('other.test', DeviceKind.mac);
      library.add(
        'Other',
        other,
        '',
        device: DirectDevice(DeviceKind.mac, other),
      );
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('Device options').first);
      await tap(t, find.text('Edit connection'));
      final host = field('Device IP or hostname');
      await t.enterText(field('VNC password'), 'stale');
      await t.enterText(host, 'other.test');
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(field('VNC password')).controller!.text,
        isEmpty,
      );
      await tap(t, find.text('Save'));
      expect(find.text('This server is already saved.'), findsOneWidget);
      await t.enterText(host, 'vncs://[::1]:5913');
      await tap(t, find.text('Save'));
      expect(
        find.textContaining('Enter the separate VNC password'),
        findsOneWidget,
      );
      expect(library.servers.first, same(server));
      expect(server.device!.password, 'before');
      await t.enterText(field('VNC password'), 'after');
      await tap(t, find.text('Save'));
      final restored = Library(library.prefs);
      final saved = restored.servers.first;
      await saved.restoringPassword;
      expect(restored.servers.length, 2);
      expect(saved.endpoint, 'vncs://[::1]:5913');
      expect(saved.device!.password, 'after');
      expect(saved.stars, contains(Server.desktop));
      expect(await Server.storage.read(key: server.key), isNull);
      expect(library.prefs.getString('servers'), isNot(contains('after')));
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Merged library allows a locked Hermes card to be renamed without login',
    (t) async {
      final old = library.add('Lab', address('example.test:443'), 'a' * 64);
      library.add('Second', address('example.test:9120'), 'b' * 64);
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('Session options'));
      await tap(t, find.text('Edit connections'));
      await tap(t, find.widgetWithText(ListTile, 'Lab'));
      expect(
        t.widget<TextField>(field('Hermes IP or host')).controller!.text,
        'example.test:443',
      );
      await t.enterText(field('Server name (optional)'), 'Server room');
      await tap(t, find.text('Save'));
      expect(old.label, 'Server room');
      expect(old.locked, isTrue);
      expect(old.url.port, 443);
      expect(library.servers.first, same(old));
      await t.pumpWidget(const SizedBox());
    },
  );

  const port = int.fromEnvironment('RDP_LOOPBACK_PORT');
  if (port == 0) return;
  testWidgets(
    'Moving an RDP card checks a fresh pin and requires the new host password',
    (t) async {
      final oldUrl = deviceAddress('old.test', DeviceKind.rdp);
      final nextUrl = deviceAddress('127.0.0.1:$port', DeviceKind.rdp);
      final old = library.add(
        'Desk',
        oldUrl,
        'a' * 64,
        device: DirectDevice(
          DeviceKind.rdp,
          oldUrl,
          username: 'demo',
          fingerprint: 'a' * 64,
        ),
      );
      await old.unlockDevice('before', remember: true);
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('Device options'));
      await tap(t, find.text('Edit connection'));
      await t.enterText(field('Device IP or hostname'), nextUrl.authority);
      await t.pumpAndSettle();
      expect(find.text('Password'), findsNothing);
      final pin = await t.runAsync(() async {
        final result = await inspectRdp(nextUrl);
        await t.tap(find.text('Continue'));
        await Future<void>.delayed(const Duration(milliseconds: 600));
        return result;
      });
      await t.pumpAndSettle();
      expect(find.textContaining('Verify this SHA-256'), findsOneWidget);
      expect(library.servers.single, same(old));
      await tap(t, find.text('Save'));
      expect(find.text('Enter the account password.'), findsOneWidget);
      await t.enterText(field('Password'), 'after');
      await tap(t, find.text('Save'));
      final saved = Library(library.prefs).servers.single;
      await saved.restoringPassword;
      expect(saved.url, nextUrl);
      expect(saved.pin, pin);
      expect(saved.device!.fingerprint, pin);
      expect(saved.device!.password, 'after');
      expect(await Server.storage.read(key: old.key), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
}
