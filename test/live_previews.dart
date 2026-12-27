import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'live_viewer.dart' show LiveBinding;

void main() {
  LiveBinding();
  testWidgets(
    "Read-only library paints the real preview and reuses its decoded image",
    (t) async {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final parts = jsonDecode(
        File('.local.json').readAsStringSync(),
      )['HERMES_HOSTS'].toString().split(',').first.split('|');
      final lib = Library(await SharedPreferences.getInstance());
      final server = lib.add(
        'Lab',
        Uri.parse('https://${parts[1]}:9120'),
        parts.last,
      );
      await t.pumpWidget(Screens(lib));
      await t.pumpAndSettle();
      await t.tap(find.text('Sign in'));
      await t.pumpAndSettle();
      final pw = File(Platform.environment['HERMES_QA_PIPE']!)
          .readAsStringSync();
      await t.enterText(find.byType(TextField).last, pw);
      await t.tap(find.text('Sign in').last);
      final timer = Stopwatch()..start();
      RawImage? decoded() {
        final painted = find
            .byType(RawImage)
            .evaluate()
            .map((e) => e.widget as RawImage)
            .where((w) => (w.image?.width ?? 0) >= 960);
        return painted.firstOrNull;
      }

      while (decoded() == null && timer.elapsed.inSeconds < 24) {
        await t.pump(const Duration(milliseconds: 80));
      }
      expect(decoded(), isNotNull);
      final first = decoded()!.image!;
      stdout.writeln(
        'First rendered preview ${first.width}x${first.height} after ${timer.elapsedMilliseconds} ms including login',
      );
      final firstProvider = t.widget<Image>(find.byType(Image).first).image;
      await t.tap(find.byTooltip('Refresh'));
      await t.pump(const Duration(milliseconds: 900));
      expect(decoded(), isNotNull);
      expect(
        identical(
          t.widget<Image>(find.byType(Image).first).image,
          firstProvider,
        ),
        true,
      );
      await t.tap(find.byTooltip('Hide previews'));
      await t.pumpAndSettle();
      expect(decoded(), isNull);
      await t.pumpWidget(const SizedBox());
      (await server.gateway()).close();
      server.api.close();
    },
  );
}
