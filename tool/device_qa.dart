// Separate release-mode entry point for a signed-in iPhone. No screen data is
// exported. Watch two already running screens, exercise taps and time frames.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart' as app;
import 'package:hermes_screens/previews.dart';
import 'package:hermes_screens/viewer.dart';

final binding = WidgetsFlutterBinding.ensureInitialized();
final report = File('${Directory.systemTemp.path}/hermes-frames.txt');
void logLine(String line) =>
    report.writeAsStringSync('$line\n', mode: FileMode.append);
Future<void> pause(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

List<Element> elements(bool Function(Widget) match, [Element? root]) {
  final list = <Element>[];
  void visit(Element e) {
    final w = e.widget;
    if (w is Offstage && w.offstage) return;
    if (match(w)) list.add(e);
    e.visitChildren(visit);
  }

  visit(root ?? binding.rootElement!);
  return list;
}

Future<Element> wait(
  String step,
  bool Function(Widget) match, {
  int index = 0,
  Element? root,
}) async {
  for (int n = 0; n < 240; n++) {
    final found = elements(match, root);
    if (found.length > index) return found[index];
    await pause(75);
  }
  throw StateError(step);
}

bool button(Widget w, String name) => w is IconButton && w.tooltip == name;
bool painted(Widget w) => w is CustomPaint && w.painter is ScreenPainter;
bool decoded(Widget w) => w is RawImage && w.image != null;
bool thumb(Widget w) => w is PreviewSurface && w.miniature;
int finger = 100;
Future<void> tap(Element element) async {
  final box = element.findRenderObject()! as RenderBox;
  final point = box.localToGlobal(box.size.center(Offset.zero));
  final id = ++finger;
  binding.handlePointerEvent(PointerDownEvent(pointer: id, position: point));
  await pause(38);
  binding.handlePointerEvent(PointerUpEvent(pointer: id, position: point));
}

Future<void> reveal(Element e) async {
  await Scrollable.ensureVisible(e, alignment: .5);
  await pause(300);
}

Future<void> inspect(Element e) async {
  await reveal(e);
  final el = await wait('decode', decoded, root: e);
  final image = (el.widget as RawImage).image!;
  final boundary = e.findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
  final ratio = View.of(e).devicePixelRatio;
  final capture = await boundary.toImage(pixelRatio: ratio);
  // Check real, rasterized desktop edges, excluding overlays and borders.
  final rgba = (await capture.toByteData())!.buffer.asUint8List();
  int edges = 0;
  for (int y = 10; y < capture.height - 10; y++) {
    for (int x = 10; x < capture.width - 180; x++) {
      int i = (y * capture.width + x) * 4 + 1;
      if ((rgba[i] - rgba[i - 4]).abs() > 70) edges++;
    }
  }
  logLine(
    'source ${image.width}x${image.height}, rendered ${capture.width}x${capture.height}, strong edges $edges',
  );
  if (image.width < capture.width || edges == 0) {
    throw StateError('image quality');
  }
  capture.dispose();
  final observer =
      (elements((w) => w is ListenableBuilder, e).first.widget
              as ListenableBuilder)
          .listenable;
  final refreshed = Completer<void>();
  void changed() {
    if (!refreshed.isCompleted) refreshed.complete();
  }

  observer.addListener(changed);
  final elapsed = Stopwatch()..start();
  try {
    await refreshed.future.timeout(const Duration(seconds: 11));
    if (elements(decoded, e).isEmpty) throw StateError('lost preview');
    logLine('next visible update in ${elapsed.elapsedMilliseconds} ms');
  } finally {
    observer.removeListener(changed);
  }
}

Future<void> run() async {
  final timings = <ui.FrameTiming>[];
  binding.addTimingsCallback(timings.addAll);
  final home = await wait('home', (w) => w is app.Home);
  final lib = (home.widget as app.Home).library;
  for (
    int n = 0;
    n < 180 &&
        lib.servers
                .where((s) => s.fresh && s.running.contains('default'))
                .length <
            2;
    n++
  ) {
    await pause(100);
  }
  logLine(
    'hosts ${lib.servers.length}, ready ${lib.servers.where((s) => s.fresh).length}, locked ${lib.servers.where((s) => s.locked).length}',
  );
  final targets = lib.servers
      .where((s) => s.fresh && s.running.contains('default'))
      .take(2)
      .toList();
  if (targets.length < 2) throw StateError('two hosts required');
  for (final server in targets) {
    if (!server.api.workspaceAvailable) {
      throw StateError('Host plugin needs reload');
    }
  }
  logLine('Both workspace APIs live');
  final order = <Server>[];
  for (final server in targets) {
    final card = await wait(
      'card',
      (w) => w is Material && w.key == ValueKey((server, 'default')),
    );
    await reveal(card);
    final preview = await wait(
      'preview',
      (w) => w is PreviewSurface,
      root: card,
    );
    await inspect(preview);
    final watch = await wait('watch', (w) => button(w, 'Watch'), root: card);
    await reveal(watch);
    await tap(watch);
    final view = await wait(
      'viewer',
      (w) => w is Viewer && w.server == server && w.watch,
    );
    await wait('live frame', painted, root: view);
    order.add(server);
    logLine('watch ${order.length} rendered');
    if (order.length == 1) {
      await tap(await wait('library', (w) => button(w, 'Screen library')));
      await pause(350);
    }
  }
  await pause(400);
  await tap(
    await wait('hide toggle', (w) => button(w, 'Hide screen switcher')),
  );
  await pause(250);
  if (elements(thumb).isNotEmpty || elements(painted).isEmpty) {
    throw StateError('hide switcher');
  }
  await tap(
    await wait('restore toggle', (w) => button(w, 'Show screen switcher')),
  );
  await pause(350);
  logLine('switcher hide and restore passed');
  final thumbs = elements(thumb);
  if (thumbs.length != 2 || thumbs.any((t) => elements(decoded, t).isEmpty)) {
    throw StateError('switcher');
  }
  final stamps = <int>[];
  final costs = <int>[];
  for (int i = 0; i < 20; i++) {
    final target = i % 2;
    final el = elements(thumb)[target];
    final sw = Stopwatch()..start();
    await tap(el);
    sw.reset();
    await binding.endOfFrame;
    costs.add(sw.elapsedMicroseconds);
    stamps.add(binding.platformDispatcher.frameData.frameNumber);
    final view = elements(
      (w) => w is Viewer && w.selected && w.server == order[target],
    );
    if (view.length != 1 || elements(painted, view.single).isEmpty) {
      throw StateError('missing frame on switch $i');
    }
    await pause(180);
  }
  await pause(1300);
  costs.sort();
  final frames = timings.where((f) => stamps.contains(f.frameNumber)).toList();
  final span = frames.map((f) => f.totalSpan.inMicroseconds).toList()..sort();
  logLine('vsync to raster complete us $span');
  final raster = frames.map((f) => f.rasterDuration.inMicroseconds).toList()
    ..sort();
  final build = frames.map((f) => f.buildDuration.inMicroseconds).toList()
    ..sort();
  logLine('20 switches, release to Flutter endOfFrame us $costs');
  logLine(
    'matched ${frames.length} of ${timings.length}, build us $build, raster us $raster',
  );
  for (int n = 0; n < 2; n++) {
    await tap(await wait('disconnect', (w) => button(w, 'Disconnect')));
    await pause(600);
  }
  await wait('return', (w) => button(w, 'Watch'));
  final qa = targets
      .where((s) => s.running.contains('screens-qa-1227'))
      .firstOrNull;
  if (qa != null) {
    final card = await wait(
      'keyboard test card',
      (w) => w is Material && w.key == ValueKey((qa, 'screens-qa-1227')),
    );
    await reveal(card);
    final connect = await wait(
      'connect',
      (w) => w is Text && w.data == 'Connect',
      root: card,
    );
    await tap(connect);
    final key = await wait('keyboard', (w) => button(w, 'Keyboard'));
    await tap(key);
    await pause(950);
    final view = await wait(
      'keyboard toolbar',
      (w) => button(w, 'Hide keyboard'),
    );
    if (View.of(view).viewInsets.bottom == 0) {
      throw StateError('No iOS software keyboard');
    }
    await tap(await wait('Ctrl', (w) => w is Text && w.data == 'Ctrl'));
    await pause(100);
    await tap(view);
    await pause(500);
    await tap(await wait('settings', (w) => button(w, 'Screen settings')));
    await pause(450);
    await wait('auto hand-back', (w) => w is Text && w.data == '20 seconds');
    Navigator.of(elements((w) => w is Text && w.data == 'Auto hand-back').first)
        .pop();
    await pause(500);
    await tap(
      await wait('disconnect keyboard session', (w) => button(w, 'Disconnect')),
    );
    await pause(800);
    logLine('Native keyboard and session controls passed');
  }
  logLine('PASS');
}

Future<void> main() async {
  report.writeAsStringSync('Starting QA\n');
  await app.main();
  await pause(500);
  try {
    await run();
  } catch (e, st) {
    logLine(
      'FAIL ${e is StateError ? e.message : e.runtimeType} ${st.toString().split("\n").take(3).join(" ")}',
    );
  }
}
