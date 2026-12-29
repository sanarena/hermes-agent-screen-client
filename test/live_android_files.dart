// Run on a disposable Android emulator. This replaces its clipboard.
// Prepare Download/sample46.txt with exactly sample-46 and
// Download/Source46/nested/hello.txt with exactly folder-test.
// flutter run -t test/live_android_files.dart --dart-define=ANDROID_FILES_QA=true
// Pick sample46.txt twice, save download46.txt, then choose Source46 and
// a different output directory. Verify both exported files on the emulator.
import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hermes_screens/peer_desktop.dart';
import 'package:hermes_screens/clipboard_sync.dart';

void main() {
  if (!Platform.isAndroid || !const bool.fromEnvironment('ANDROID_FILES_QA')) {
    throw StateError('Run this test only on a disposable Android emulator.');
  }
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('ScreenRobin device QA'))),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    await Future.delayed(const Duration(seconds: 2));
    try {
      const board = ClipboardBoard();
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      // Never assume a cold-start window has gained focus on the first frame.
      for (var i = 0; i < 100 && await board.count() == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (await board.count() == null) throw StateError('Window has no focus');
      await Clipboard.setData(const ClipboardData(text: 'sample'));
      final rev = (await board.count())!;
      final next = await board.replace(
        ClipboardItem('png', png),
        rev,
        () => true,
      );
      if (next == null || next == rev) throw 'clipboard revision';
      final read = await board.read(next, media: true);
      if (read == null ||
          read.kind != 'png' ||
          base64Encode(read.bytes) != base64Encode(png)) {
        throw 'clipboard media';
      }
      if (await board.replace(ClipboardItem('png', png), rev, () => true) !=
          null) {
        throw 'stale revision write';
      }
      debugPrint('RobinQA clipboard passed, choose the sample');
      final sample = await chooseSshKey();
      if (sample != 'sample-46') throw 'key import';
      debugPrint('RobinQA key passed, choose the sample again');
      final paths = (await choosePeerFiles())!;
      final file = File(paths.single);
      if (await file.readAsString() != sample) throw 'import';
      await discardImports(paths);
      await Future.delayed(const Duration(milliseconds: 500));
      if (await file.exists()) throw 'staged copy';
      debugPrint('RobinQA upload passed');
      final temp = await Directory.systemTemp.createTemp('receive-');
      final output = await File('${temp.path}/download46.txt')
          .writeAsString('received-46');
      await finishDownload(output.path);
      debugPrint('RobinQA file export passed');
      await temp.delete(recursive: true);
      final tree = (await chooseWorkspace(folder: true))!;
      final inside = File('${tree.single}/nested/hello.txt');
      if (await inside.readAsString() != 'folder-test') throw 'tree';
      debugPrint('RobinQA tree import passed');
      await finishDownload(tree.single);
      await discardImports(tree);
      debugPrint('RobinQA complete');
    } catch (e, s) {
      debugPrint('RobinQA failed $e $s');
    }
  });
}
