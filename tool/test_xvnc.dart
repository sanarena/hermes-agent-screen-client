import 'dart:convert';
import 'dart:io';

import 'package:hermes_screens/rfb.dart';

Future<void> main(List<String> args) async {
  final script = base64Encode(File('tool/xvnc_fixture.py').readAsBytesSync());
  final clip = base64Encode(
    File('plugin/agent-screens/clip.py').readAsBytesSync(),
  );
  final media = base64Encode(
    File('plugin/agent-screens/media.py').readAsBytesSync(),
  );
  final proc = await Process.start('ssh', [
    args.single,
    "/usr/bin/python3 -c \"import base64;exec(base64.b64decode('$script'))\" '$clip' '$media'",
  ]);
  proc.stderr.listen(stderr.add);
  var count = 0;
  late Rfb rfb;
  rfb = Rfb(proc.stdout, proc.stdin.add, (rgba, w, h) {
    stdout.writeln('Frame ${++count}  ${w}x$h  ${rgba.length} bytes');
    if (count == 1) {
      rfb.localPointer(true);
      for (final b in [4, 8, 16, 32, 64]) {
        rfb.pointer(650, 450, b);
        rfb.pointer(650, 450, 0);
      }
      rfb.key(0x61, true);
      rfb.key(0x61, false);
    }
    if (count >= 3) {
      proc.stdin.close();
      rfb.close();
    }
  });
  try {
    await rfb.run().timeout(const Duration(seconds: 135));
  } finally {
    await proc.stdin.close();
  }
  if (await proc.exitCode != 0 || count < 3) throw StateError('Test failed');
}
