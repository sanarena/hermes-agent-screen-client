import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';

Future<void> main(List<String> args) async {
  final profile = args.contains('second')
      ? 'screens-qa-1227b'
      : 'screens-qa-1227';
  final config = jsonDecode(File('.local.json').readAsStringSync());
  final parts = (config['HERMES_HOSTS'] as String).split(',').first.split('|');
  final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
  Rpc? rpc;
  Session? session;
  try {
    stdin.echoMode = false;
    stdout.write('Hermes password: ');
    final password = stdin.readLineSync()!;
    stdin.echoMode = true;
    await api.login('admin', password);
    stdout.writeln('Authenticated.');
    final live = await api.live();
    stdout.writeln('Plugin ${api.plugin}, running ${live?.length}');
    final channel = rpc = await api.gateway();
    final status = await channel.call('display.status', profile);
    if (status['profile'] != profile || status['lease']['holder'] != 'agent') {
      throw StateError('QA profile unavailable');
    }
    if (args.contains('stop')) {
      stdout.writeln((await channel.call('display.stop', profile))['stopped']);
      return;
    }
    int frames = 0;
    for (int i = 0; i < 2; i++) {
      final timer = Stopwatch()..start();
      final s = session = Session(api, () async => channel, profile, (
        rgba,
        w,
        h,
      ) {
        if (frames++ == 0) {
          stdout.writeln(
            'First frame $w×$h after ${timer.elapsedMilliseconds} ms',
          );
        }
      }, () {});
      await s.connect(start: i == 0);
      if (!s.canSend) {
        throw StateError(
          'Takeover failed ${s.failure} ${s.state} ${s.display}',
        );
      }
      stdout.writeln(
        'Controlling ${s.display} in ${timer.elapsedMilliseconds} ms',
      );
      if (i == 0) {
        final launch = await Process.run('ssh', [
          if (Platform.environment['HERMES_SSH_USER']
              case final String user) ...[
            '-l',
            user,
          ],
          api.url.host,
          r'''
          set -e
          cd ~/.hermes/profiles/screens-qa-1227/bot-desktop
          export XAUTHORITY="$PWD/Xauthority" DISPLAY=":$(cat display | tr -d :)" GDK_BACKEND=x11
          sleep 2
          xdotool search --name HermesScreensQA windowfocus && exit 0
          nohup /usr/bin/python3 -c 'import gi
gi.require_version("Gtk","3.0")
from gi.repository import Gtk, Gdk
w=Gtk.Window(title="HermesScreensQA")
e=Gtk.Entry()
e.set_width_chars(55)
w.add(e)
image=None
def keys(widget,event):
    global image
    if not event.state & Gdk.ModifierType.CONTROL_MASK:return False
    cb=Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
    if event.keyval==Gdk.KEY_v:
        image=cb.wait_for_image()
        if image is not None:return True
    if event.keyval==Gdk.KEY_c and image is not None:
        cb.set_image(image)
        return True
    return False
e.connect("key-press-event", keys)
w.show_all()
e.grab_focus()
Gtk.main()' </dev/null >/dev/null 2>&1 &
          timeout 8 xdotool search --onlyvisible --sync --name HermesScreensQA windowfocus
        '''
              .replaceAll('screens-qa-1227', profile),
        ]);
        if (launch.exitCode != 0) {
          throw StateError('Could not launch test entry ${launch.stderr}');
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      void select() {
        for (final key in [0xffe3, 97, -97, -0xffe3]) {
          s.rfb!.key(key.abs(), key > 0);
        }
      }

      select();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final sample = 'Hermes round trip $i • café π';
      await s.transfer(sample);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      select();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final copy = await s.transfer(null, rich: true);
      if (copy != sample) throw StateError('Clipboard mismatch');
      stdout.writeln(
        'Verified paste, remote select all, copy and text equality. Frames: $frames',
      );
      final png = File(
        'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png',
      ).readAsBytesSync();
      await s.transfer(null, media: png);
      await Future<void>.delayed(const Duration(milliseconds: 350));
      final result = await s.transfer(null, rich: true);
      if (result is! Media ||
          result.kind != 'png' ||
          ByteData.sublistView(result.bytes).getUint32(16) != 256) {
        throw StateError('Image mismatch');
      }
      stdout.writeln(
        'Remote GTK image paste and copy, ${result.bytes.length} bytes.',
      );
      await s.close();
      if ((await channel.call('display.status', profile))['lease']['holder'] !=
          'agent') {
        throw StateError('Hand back failed');
      }
      stdout.writeln('Agent has control.');
      frames = 0;
    }
  } finally {
    await session?.close();
    rpc?.close();
    api.close();
    stdin.echoMode = true;
  }
}
