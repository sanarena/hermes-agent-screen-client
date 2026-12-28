import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PreviewStub extends Hermes {
  PreviewStub(this.bytes)
    : super(Uri.parse('https://test:9120'), 'pin', {}, (_) async {});
  final Uint8List bytes;
  final seen = <String>[];
  int age = 2;
  int reused = 0;
  int urgent = 0;
  final pendingProfiles = Completer<List<String>?>();
  @override
  Future<List<String>?> live() => pendingProfiles.future;
  @override
  Future<Rpc> gateway() => Future.error(const Problem('Test host'));

  @override
  Future<Json> preview(
    String profile, {
    String? known,
    bool refresh = false,
  }) async {
    seen.add(profile);
    if (refresh) urgent++;
    if (known != null) reused++;
    return {
      'id': profile,
      'age': age,
      'after': 12,
      'bytes': known != null ? Uint8List(0) : bytes,
    };
  }
}

// Render a local sample desktop for layout checks. No real screen is written to disk.
Future<Uint8List> fixture() async {
  final r = ui.PictureRecorder();
  final canvas = Canvas(r);
  const rect = Rect.fromLTWH(0, 0, 480, 300);
  canvas.drawRect(
    rect,
    Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xff5c31a9), Color(0xffef886c)],
      ).createShader(rect),
  );
  void box(double x, double y, double w, double h, int color) =>
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, w, h),
          const Radius.circular(4),
        ),
        Paint()..color = Color(color),
      );
  box(0, 0, 480, 12, 0xff121522);
  box(38, 40, 370, 226, 0xfff8f6fa);
  box(38, 40, 370, 17, 0xff322f43);
  box(44, 63, 82, 196, 0xffe6e9f4);
  for (int i = 0; i < 8; i++) {
    box(52, 75.0 + i * 15, 57, 4, 0xff9aabca);
  }
  box(137, 74, 130, 10, 0xff303654);
  for (int i = 0; i < 3; i++) {
    box(137.0 + 86 * i, 98, 80, 54, [0xffd5dafd, 0xffd0ece2, 0xffffdabd][i]);
  }
  for (int i = 0; i < 5; i++) {
    box(137, 170.0 + i * 17, 233.0 - i * 14, 5, 0xffd6dbea);
  }
  final picture = r.endRecording();
  final image = await picture.toImage(480, 300);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  picture.dispose();
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  setUpAll(() async {
    if (Platform.environment['LIBRARY_QA'] != '1') return;
    final path =
        Platform.environment['FLUTTER_ROOT'] ??
        "${Platform.environment['HOME']}/development/flutter";
    Future<void> font(String name, String file) async {
      final loader = FontLoader(name);
      loader.addFont(
        Future.value(
          ByteData.sublistView(
            File('$path/bin/cache/artifacts/material_fonts/$file')
                .readAsBytesSync(),
          ),
        ),
      );
      await loader.load();
    }

    await font('MaterialIcons', 'MaterialIcons-Regular.otf');
    await font('Roboto', 'Roboto-Regular.ttf');
    await font('Roboto', 'Roboto-Bold.ttf');
  });
  testWidgets('Visible cards refresh after 3s and idle cards back off', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final lib = Library(await SharedPreferences.getInstance());
    final s = lib.add('Studio', Uri.parse('https://studio.test:9120'), 'pin');
    final fake = PreviewStub((await t.runAsync(fixture))!);
    s.api.close();
    s.api = fake;
    s.fresh = true;
    s.locked = false;
    s.running.add('default');
    await t.pumpWidget(Screens(lib));
    await t.pumpAndSettle();
    expect(fake.urgent, 1);
    // The test server reports the first capture is already two seconds old.
    await t.pump(const Duration(milliseconds: 1150));
    await t.pump();
    expect(fake.urgent, 2);
    expect(fake.reused, 1);
    await t.pump(const Duration(seconds: 3));
    expect(fake.seen.length, 2);
    // Even an older cached capture counts as a successful server check.
    fake.age = 45;
    await t.pump(const Duration(seconds: 2));
    await t.pump();
    expect(fake.urgent, 3);
    await t.pump(const Duration(seconds: 2));
    expect(fake.urgent, 3);
    await t.pump(const Duration(seconds: 7));
    expect(fake.urgent, 4);
    await t.pumpWidget(const SizedBox());
    fake.close();
  });
  testWidgets('Covered Mac library waits for visibility even when inactive', (
    t,
  ) async {
    if (!Platform.isMacOS) return;
    SharedPreferences.setMockInitialValues({});
    final lib = Library(await SharedPreferences.getInstance());
    final s = lib.add('Studio', Uri.parse('https://studio.test:9120'), 'pin');
    final fake = PreviewStub((await t.runAsync(fixture))!);
    s.api.close();
    s.api = fake;
    s.fresh = true;
    s.locked = false;
    s.running.add('default');
    final binary = t.binding.defaultBinaryMessenger;
    binary.setMockMethodCallHandler(
      windows,
      (call) async => call.method == "restore" ? <String>[] : false,
    );
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pumpWidget(Screens(lib, trackWindow: true));
    await t.pumpAndSettle();
    final count = fake.seen.length;
    await t.tap(find.byTooltip('Refresh'));
    await t.pump(const Duration(seconds: 6));
    expect(fake.seen.length, count);
    await binary.handlePlatformMessage(
      windows.name,
      windows.codec.encodeMethodCall(const MethodCall('visibility', true)),
      (_) {},
    );
    await t.pumpAndSettle();
    expect(fake.seen.length, count + 1);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpWidget(const SizedBox());
    fake.pendingProfiles.complete(['default']);
    fake.close();
  });
  for (final size in [
    const Size(320, 640),
    const Size(390, 844),
    const Size(800, 600),
    const Size(1210, 830),
  ]) {
    testWidgets('Only visible screens request previews at $size', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      final lib = Library(await SharedPreferences.getInstance());
      final s = lib.add(
        'Studio',
        Uri.parse('https://workstation.test:9120'),
        'pin',
      );
      final fake = PreviewStub((await t.runAsync(fixture))!);
      s.api.close();
      s.api = fake;
      s.fresh = true;
      s.locked = false;
      for (final name in [
        'Atlas',
        'Builder',
        'Design',
        'Editor',
        'Finance',
        'Help',
        'Inbox',
        'Music',
        'Ops',
        'Research',
        'Support',
        'Writer',
      ]) {
        s.names[name] = name;
        s.running.add(name);
      }
      s.stars.add('Atlas');
      final root = GlobalKey();
      await t.pumpWidget(RepaintBoundary(key: root, child: Screens(lib)));
      await t.pump();
      await t.pump();
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await t.pumpAndSettle();
      expect(fake.seen, contains('Atlas'));
      expect(fake.seen, isNot(contains('Writer')));
      expect(fake.seen.toSet().length, fake.seen.length);
      expect(find.byType(Image), findsWidgets);
      if (Platform.environment['LIBRARY_QA'] == '1') {
        final boundary =
            root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          File('build/qa/library-${size.width.toInt()}.png')
              .writeAsBytesSync(data!.buffer.asUint8List());
          image.dispose();
        });
      }
      // A slow status refresh should not keep the rasterizer busy.
      final pending = s.refresh(full: false);
      await t.pump(const Duration(seconds: 2));
      expect(t.binding.hasScheduledFrame, isFalse);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      fake.pendingProfiles.complete(s.running.toList());
      await pending;
      await t.pumpAndSettle();
      final first = fake.seen.length;
      await t.tap(find.text('Starred'));
      await t.pumpAndSettle();
      expect(fake.seen.length, first);
      await t.tap(find.text('Running').first);
      await t.pumpAndSettle();
      final scroll = t.state<ScrollableState>(find.byType(Scrollable).first);
      for (int pass = 0; pass < 6; pass++) {
        scroll.position.jumpTo(scroll.position.maxScrollExtent);
        await t.pumpAndSettle();
        if (scroll.position.extentAfter == 0) break;
      }
      await t.pump(const Duration(milliseconds: 200));
      await t.pump();
      expect(fake.seen, contains('Writer'));
      scroll.position.jumpTo(0);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Hide previews'));
      await t.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      final count = fake.seen.length;
      await t.pump(const Duration(seconds: 15));
      expect(fake.seen.length, count);
      await t.pumpWidget(const SizedBox());
      fake.close();
      expect(t.takeException(), isNull);
    });
  }
}
