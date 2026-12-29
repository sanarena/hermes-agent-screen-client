import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/device_preview_store.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/frame.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/previews.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'previews_test.dart' show fixture;

class _Store extends DevicePreviewStore {
  final saved = <String, SavedPreview>{};
  @override
  Future<SavedPreview?> read(String id) async => saved[id];
  @override
  Future<void> write(String id, SavedPreview preview) async =>
      saved[id] = preview;
  @override
  Future<void> forget(String id) async => saved.remove(id);
  @override
  Future<void> clear() async => saved.clear();
}

void main() {
  test(
    'Encrypted preview survives restart and is removed on forget or hide',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('preview_test');
      addTearDown(() => dir.delete(recursive: true));
      final store = DevicePreviewStore(directory: dir);
      final next = DevicePreviewStore(directory: dir);
      final instant = DateTime(2026, 1, 1);
      final bytes = Uint8List.fromList(List.generate(20480, (i) => i & 255));
      final sample = (taken: instant, bytes: bytes);
      await store.write('one', sample);
      final saved = await next.read('one');
      expect(saved?.taken, instant);
      expect(saved?.bytes, bytes);
      final file = dir.listSync(recursive: true).whereType<File>().single;
      final data = await file.readAsBytes();
      expect(
        data.sublist(data.length - 100),
        isNot(bytes.sublist(bytes.length - 100)),
      );
      data.last ^= 1;
      await file.writeAsBytes(data);
      expect(await next.read('one'), isNull);
      unawaited(store.write('one', sample));
      await store.forget('one');
      expect(await next.read('one'), isNull);
      await store.write('two', sample);
      await store.clear();
      expect(await next.read('two'), isNull);
    },
  );

  testWidgets(
    'Direct card preserves the desktop aspect and latest tile at high resolution',
    (t) async {
      await t.runAsync(() async {
        final stream = Rfb(const Stream.empty(), (_) {}, (_, _, _) {});
        final pixels = Uint8List(1600 * 1000 * 4);
        final opaque = Uint8List(128 * 128 * 4)
          ..fillRange(0, 128 * 128 * 4, 255);
        final frame = DesktopFrame(
          stream,
          await DesktopFrame.decode(pixels, 1600, 1000),
          {0: await DesktopFrame.decode(opaque, 128, 128)},
        );
        final still = await libraryStill(frame);
        frame.dispose();
        final image = await decodeImageFromList(still!);
        expect(image.width, 1280);
        expect(image.height, 800);
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        expect(data!.getUint8(0), 255);
        expect(data.getUint8(200 * 4), 0);
        image.dispose();
      });
    },
  );

  for (final kind in [DeviceKind.rdp, DeviceKind.linux, DeviceKind.ssh]) {
    testWidgets(
      '${kind.name} current, cached and restored cards stay separate from the network and other accounts',
      (t) async {
        final bytes = (await t.runAsync(fixture))!;
        final store = _Store();
        final url = deviceAddress('office.test', kind);
        final server = Server(
          'Work',
          url,
          '',
          () {},
          device: DirectDevice(kind, url),
        );
        final cache = PreviewCache(store: store)..track([server]);
        Future<void> show(PreviewCache previews) async {
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 320,
                  height: 200,
                  child: PreviewSurface(
                    server,
                    Server.desktop,
                    previews,
                    0,
                    key: ValueKey((previews, server.previewId)),
                    fallback: const Text('No preview'),
                  ),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
        }

        await show(cache);
        expect(find.text('No preview'), findsOneWidget);
        final id = server.previewId;
        cache.frame(server, id, bytes, DateTime(2026, 1, 5, 20, 45));
        await t.pumpAndSettle();
        expect(find.textContaining('Connected ·'), findsOneWidget);
        await t.longPress(find.byType(Image));
        await t.pumpAndSettle();
        expect(find.byType(InteractiveViewer), findsOneWidget);
        await t.tap(find.byTooltip('Close preview'));
        await t.pumpAndSettle();
        final last = DateTime(2026, 1, 5, 20, 45, 5);
        cache.frame(server, id, bytes, last);
        cache.disconnected(server);
        await t.pumpAndSettle();
        expect(find.textContaining('Cached ·'), findsOneWidget);
        expect(find.textContaining('Connected ·'), findsNothing);
        expect(store.saved[id]?.taken, last);
        cache.dispose();
        final reopened = PreviewCache(store: store)..track([server]);
        await show(reopened);
        expect(find.textContaining('Cached ·'), findsOneWidget);
        expect(find.byType(Image), findsOneWidget);
        if (kind == DeviceKind.rdp || kind == DeviceKind.ssh) {
          server.device!.username = 'different';
          reopened.track([server]);
          reopened.frame(server, id, bytes, last);
          await show(reopened);
          expect(find.text('No preview'), findsOneWidget);
          expect(store.saved, isEmpty);
        }
        server.removed = true;
        reopened.track([]);
        expect(store.saved, isEmpty);
        await t.pumpWidget(const SizedBox());
        reopened.dispose();
        server.api.close();
      },
    );
  }

  testWidgets(
    'Mac session events update the library with the switcher disabled',
    (t) async {
      SharedPreferences.setMockInitialValues({'showSwitcher': false});
      FlutterSecureStorage.setMockInitialValues({});
      final library = Library(await SharedPreferences.getInstance());
      final url = deviceAddress('test.invalid', DeviceKind.rdp);
      final host = library.add(
        'Example',
        url,
        '',
        device: DirectDevice(DeviceKind.rdp, url),
      );
      final binary = t.binding.defaultBinaryMessenger;
      binary.setMockMethodCallHandler(
        windows,
        (call) async => switch (call.method) {
          'visible' => true,
          'restore' => <String>[],
          _ => null,
        },
      );
      final bytes = (await t.runAsync(fixture))!;
      await t.pumpWidget(Screens(library, trackWindow: true));
      await t.pumpAndSettle();
      Future<void> event(bool live) async {
        await binary.handlePlatformMessage(
          windows.name,
          windows.codec.encodeMethodCall(
            MethodCall('deviceFrame', {
              'id': host.previewId,
              if (live) ...{
                'bytes': bytes,
                'taken': DateTime.now().millisecondsSinceEpoch,
              },
            }),
          ),
          (_) {},
        );
        await t.pumpAndSettle();
      }

      await event(true);
      expect(find.textContaining('Connected ·'), findsOneWidget);
      await event(false);
      expect(find.textContaining('Cached ·'), findsOneWidget);
      await t.tap(find.byTooltip('Hide previews'));
      await t.pumpAndSettle();
      expect(find.byType(PreviewSurface), findsNothing);
      await event(true);
      await t.tap(find.byTooltip('Show previews'));
      await t.pumpAndSettle();
      expect(find.text('Connect to see a preview'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
