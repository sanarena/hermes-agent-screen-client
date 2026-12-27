import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/previews.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'previews_test.dart' show PreviewStub, fixture;

void main() {
  for (final size in [
    const Size(320, 640),
    const Size(428, 926),
    const Size(844, 390),
    const Size(1120, 800),
  ]) {
    testWidgets(
      'Merged servers and cached miniatures with duplicate profile IDs at $size',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windows,
          (call) async => false,
        );
        t.view.physicalSize = size;
        addTearDown(t.view.reset);
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final library = Library(prefs);
        final bytes = (await t.runAsync(fixture))!;
        Server add(String host, String title) {
          final s = library.add(
            host,
            Uri.parse('https://$host.test:9120'),
            'pin',
          );
          s.api.close();
          s.api = PreviewStub(bytes);
          s.fresh = true;
          s.locked = false;
          s.running.add('default');
          s.names['default'] = title;
          return s;
        }

        final first = add('Studio', 'Zulu');
        final second = add('Office', 'Atlas');
        final a = first.api as PreviewStub;
        final b = second.api as PreviewStub;
        Finder preview(Server server, {bool mini = false}) =>
            find.byWidgetPredicate(
              (w) =>
                  w is PreviewSurface &&
                  w.server == server &&
                  w.miniature == mini,
            );
        Finder picture(Server server, {bool mini = false}) => find.descendant(
          of: preview(server, mini: mini),
          matching: find.byType(Image),
        );
        Future<void> reveal(Finder f) async {
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          await t.pump(const Duration(milliseconds: 200));
          await t.pump();
        }

        await t.pumpWidget(Screens(library));
        await t.pumpAndSettle();
        expect(prefs.getBool('combineServers'), isNull);
        expect(find.byTooltip('Server options'), findsNothing);
        expect(find.textContaining('Office · Running'), findsOneWidget);
        await reveal(preview(second));
        expect(picture(second), findsOneWidget);
        final cached = t.widget<Image>(picture(second)).image;
        await t.longPress(picture(second));
        await t.pumpAndSettle();
        expect(find.byType(InteractiveViewer), findsOneWidget);
        expect(find.byType(Viewer), findsNothing);
        await t.tap(find.byTooltip('Close preview'));
        await t.pumpAndSettle();
        await t.tap(picture(second));
        await t.pump(const Duration(milliseconds: 200));
        await t.pumpAndSettle();
        expect(t.widget<Viewer>(find.byType(Viewer)).server, second);
        expect(
          identical(t.widget<Image>(picture(second, mini: true)).image, cached),
          true,
        );
        await t.tap(find.byTooltip('Screen library'));
        await t.pumpAndSettle();
        await reveal(preview(first));
        await t.tap(picture(first));
        await t.pump(const Duration(milliseconds: 200));
        await t.pumpAndSettle();
        expect(t.widget<Viewer>(find.byType(Viewer)).server, first);
        expect(picture(first, mini: true), findsOneWidget);
        expect(picture(second, mini: true), findsOneWidget);
        await t.tap(picture(second, mini: true));
        await t.pumpAndSettle();
        expect(t.widget<Viewer>(find.byType(Viewer)).server, second);
        await t.tap(find.byTooltip('Hide screen switcher'));
        await t.pumpAndSettle();
        expect(prefs.getBool('showSwitcher'), false);
        expect(picture(second, mini: true), findsNothing);
        expect(find.byTooltip('Screen library'), findsOneWidget);
        await t.tap(find.byTooltip('Show screen switcher'));
        await t.pumpAndSettle();
        expect(prefs.getBool('showSwitcher'), true);
        expect(picture(second, mini: true), findsOneWidget);
        // A delayed test run can cross the three-second refresh deadline.
        // Conditional checks are fine, but each host must send just one image.
        for (final host in [a, b]) {
          expect(host.seen, everyElement('default'));
          expect(host.seen.length - host.reused, 1);
        }
        expect(
          identical(t.widget<Image>(picture(second, mini: true)).image, cached),
          isTrue,
        );
        await t.tap(find.byTooltip('Screen library'));
        await t.pumpAndSettle();
        final scroll = t.state<ScrollableState>(find.byType(Scrollable).first);
        scroll.position.jumpTo(0);
        await t.pumpAndSettle();
        await t.tap(find.text('By server'));
        await t.pumpAndSettle();
        expect(prefs.getBool('combineServers'), false);
        expect(find.byTooltip('Server options'), findsWidgets);
        await t.tap(find.text('All servers'));
        await t.pumpAndSettle();
        expect(prefs.getBool('combineServers'), true);
        await t.tap(find.byTooltip('Hide previews'));
        await t.pumpAndSettle();
        expect(find.byType(PreviewSurface), findsNothing);
        await t.pumpWidget(const SizedBox());
        a.close();
        b.close();
        expect(t.takeException(), isNull);
      },
    );
  }
}
