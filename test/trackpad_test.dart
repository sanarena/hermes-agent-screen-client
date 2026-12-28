import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/trackpad.dart';

void main() {
  late Trackpad pad;
  final events = <(int, int, int)>[];
  Duration t(int ms) => Duration(milliseconds: ms);
  void start() {
    pad.down(1, const Offset(20, 50), t(0));
    pad.down(2, const Offset(100, 50), t(14));
  }

  void finish() {
    pad.up(2, t(105));
    pad.up(1, t(126));
  }

  setUp(() {
    events.clear();
    pad = Trackpad((x, y, b) => events.add((x, y, b)), () {})..enabled = true;
    pad.layout(const Size(1200, 800), const Size(600, 400));
  });
  tearDown(() => pad.dispose());

  test('WebRTC sends the leading hover immediately and flattens a burst without losing a click', () {
    pad.eagerMotion = true;
    pad.mouse(const Offset(10, 20), 0);
    expect(events, [(20, 40, 0)]);
    for (int x = 11; x <= 80; x++) {
      pad.mouse(Offset(x.toDouble(), 20), 0);
    }
    expect(events.length, 1);
    expect(pad.tick(1 / 60), isTrue);
    expect(events.last, (160, 40, 0));
    pad.mouse(const Offset(85, 20), 0);
    pad.mouse(const Offset(90, 20), 1);
    pad.mouse(const Offset(90, 20), 0);
    expect(events.skip(2), [(180, 40, 1), (180, 40, 0)]);
    expect(pad.tick(1 / 60), isFalse);
    pad.cancel();
    pad.enabled = false;
    pad.mouse(const Offset(110, 20), 0);
    expect(events.length, 4);
  });

  test(
    'WebRTC touch motion starts immediately and finishes at the last target',
    () {
      pad.eagerMotion = true;
      pad.down(1, const Offset(30, 40), t(0));
      pad.move(1, const Offset(36, 40), t(8));
      expect(events.length, 1);
      pad.move(1, const Offset(45, 40), t(14));
      pad.up(1, t(16));
      pad.tick(1 / 60);
      expect(events.last, (pad.pointer.dx.round(), pad.pointer.dy.round(), 0));
      expect(events.length, 2);
    },
  );

  test('stream resolution changes preserve the normalized touch target', () {
    pad.pointer = const Offset(250, 400);
    pad.down(1, const Offset(50, 20), t(0));
    expect(pad.touching, isTrue);
    pad.layout(const Size(1920, 1280), pad.viewport);
    expect(pad.pointer.dx / 1919, closeTo(250 / 1199, 0.0001));
    expect(pad.pointer.dy / 1279, closeTo(400 / 799, 0.0001));
    pad.up(1, t(80));
    expect(pad.touching, isFalse);
    expect(events.last, (400, 640, 0));
  });
  test('Right-click at cursor even with staggered fingers', () {
    start();
    pad.move(1, const Offset(22, 51), t(25));
    pad.up(1, t(65));
    pad.move(2, const Offset(108, 55), t(91));
    pad.up(2, t(120));
    expect(events, [(600, 400, 4), (600, 400, 0)]);
  });
  for (final dir in {
    const Offset(0, 42): 8,
    const Offset(0, -42): 16,
    const Offset(42, 0): 32,
    const Offset(-42, 0): 64,
  }.entries) {
    test('Two finger scroll ${dir.key} and momentum, no taps', () {
      start();
      pad.move(1, const Offset(20, 50) + dir.key, t(36));
      pad.move(2, const Offset(100, 50) + dir.key, t(37));
      finish();
      expect(events.map((e) => e.$3), [dir.value, 0, dir.value, 0]);
      for (int i = 0; i < 60; i++) {
        pad.tick(1 / 60);
      }
      expect(events.length, greaterThan(4));
      expect(events.every((e) => [dir.value, 0].contains(e.$3)), isTrue);
      expect(pad.zoom, 1);
    });
  }
  test('Spread and incomplete swipe do not click', () {
    start();
    pad.move(1, const Offset(-20, 50), t(40));
    pad.move(2, const Offset(140, 50), t(41));
    finish();
    expect(pad.zoom, 2);
    start();
    pad.move(1, const Offset(20, 85), t(40));
    finish();
    expect(events, isEmpty);
  });
  test('Relative movement, one send per frame and eased follow constrained to all edges', () {
    pad.setZoom(3);
    final old = pad.origin;
    pad.down(1, const Offset(20, 20), t(0));
    for (int i = 1; i <= 8; i++) {
      pad.move(1, Offset(20 + i * 10, 20 + i * 4), t(i * 5));
    }
    pad.up(1, t(65));
    expect(events, isEmpty);
    pad.tick(1 / 120);
    expect(events, hasLength(1));
    expect(pad.origin.dx, lessThan(old.dx));
    expect(pad.local.dx, greaterThan(300));
    for (int i = 0; i < 120; i++) {
      pad.tick(1 / 120);
    }
    expect((pad.local - const Offset(300, 200)).distance, lessThan(.01));
    for (final x in [0.0, 600.0]) {
      for (final y in [0.0, 400.0]) {
        pad.mouse(Offset(x, y), 0);
        for (int i = 0; i < 60; i++) {
          pad.tick(1 / 60);
        }
        expect(pad.destination.left, lessThanOrEqualTo(0));
        expect(pad.destination.right, greaterThanOrEqualTo(600));
        expect((pad.local - Offset(x, y)).distance, lessThan(3));
      }
    }
  });
  test(
    'Tap then drag, cancel releases held mouse and watch mode suppresses input',
    () {
      pad.down(1, Offset.zero, t(0));
      pad.up(1, t(50));
      pad.down(1, Offset.zero, t(150));
      pad.move(1, const Offset(20, 35), t(160));
      pad.tick(1 / 60);
      pad.cancel();
      expect(events.map((e) => e.$3), [1, 0, 1, 1, 0]);
      events.clear();
      pad.enabled = false;
      start();
      finish();
      expect(events, isEmpty);
    },
  );
  test('Mouse and touch pointers grow across the entire zoom range', () {
    for (final touch in [false, true]) {
      pad.showPointer = touch;
      for (final screen in const [
        Size(3840, 2160),
        Size(1440, 900),
        Size(320, 200),
      ]) {
        pad.layout(screen, const Size(390, 640));
        pad.setZoom(1);
        final initial = pad.cursorScale;
        if (!touch) expect(initial, 1);
        var previous = initial;
        for (final zoom in [1.01, 1.25, 2.25, 4.0, 5.9, 6.0]) {
          pad.setZoom(zoom);
          expect(pad.cursorScale, greaterThan(previous));
          previous = pad.cursorScale;
        }
        pad.setZoom(1);
        expect(pad.cursorScale, initial);
      }
    }
  });

  test(
    'Phone cursor scales with fit, rotation, zoom and remote dimensions',
    () {
      pad.showPointer = true;
      pad.layout(const Size(1440, 900), const Size(390, 640));
      final fit = 25 * pad.cursorScale;
      expect(fit, inInclusiveRange(9, 11));
      pad.setZoom(2);
      expect(25 * pad.cursorScale, greaterThan(fit));
      pad.setZoom(4);
      expect(25 * pad.cursorScale, inInclusiveRange(19, 22));
      pad.setZoom(1);
      pad.layout(const Size(1440, 900), const Size(800, 350));
      expect(25 * pad.cursorScale, greaterThan(fit));
      pad.layout(const Size(3840, 2160), const Size(390, 640));
      expect(25 * pad.cursorScale, 9);
      pad.setZoom(6);
      expect(25 * pad.cursorScale, lessThan(18));
    },
  );
}
