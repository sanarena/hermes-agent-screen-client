import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/streaming.dart';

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
    if (args.contains('check') || args.contains('workspace')) {
      final result = await api.request('/api/plugins/agent-screens/status');
      stdout.writeln(
        'Workspace ${result["workspace"]} alerts ${result["attention"]}',
      );
      if (result['workspace'] != 1) throw StateError("Plugin update required");
      if (args.contains('check')) return;
    }
    final channel = rpc = await api.gateway();
    final status = await channel.call('display.status', profile);
    if (status['profile'] != profile || status['lease']['holder'] != 'agent') {
      throw StateError('QA profile unavailable');
    }
    if (args.contains('stop')) {
      stdout.writeln((await channel.call('display.stop', profile))['stopped']);
      return;
    }
    if (args.contains('reconnect')) {
      final screen = session = Session(
        api,
        () async {
          if (rpc == null || rpc!.closed) rpc = await api.gateway();
          return rpc!;
        },
        profile,
        (_, _, _) {},
        () {},
      );
      await screen.connect(automatic: false);
      if (!screen.active || screen.control) throw StateError('Expected Watch');
      final id = screen.viewer;
      final elapsed = Stopwatch()..start();
      channel.close();
      while (!screen.active || screen.viewer == id) {
        if (elapsed.elapsed.inSeconds > 25) throw StateError('Retry failed');
        await Future.delayed(const Duration(milliseconds: 50));
      }
      if (screen.control) throw StateError('Reconnect took control');
      stdout.writeln(
        'Reconnected in Watch after ${elapsed.elapsedMilliseconds} ms.',
      );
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
      if (args.contains('workspace')) s.meter.mode = StreamMode.economy;
      final controlTest = args.contains('control');
      await s.connect(start: i == 0, automatic: !controlTest);
      if (controlTest && s.active) {
        if (s.control || s.other) throw StateError('Expected Watch');
        s.foreground(false);
        s.requestControl();
        s.foreground(true);
        final wait = Stopwatch()..start();
        while (!s.canSend && wait.elapsed.inSeconds < 18) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        stdout.writeln('Connect from Watch ${wait.elapsedMilliseconds} ms');
      }
      if (!s.canSend) {
        throw StateError(
          'Takeover failed ${s.failure} ${s.state} ${s.display}',
        );
      }
      stdout.writeln(
        'Controlling ${s.display} in ${timer.elapsedMilliseconds} ms',
      );
      if (controlTest || args.contains('workspace')) {
        Future<void> waitFor(
          bool Function() check,
          String message,
          int seconds,
        ) async {
          final t = Stopwatch()..start();
          while (!check()) {
            if (t.elapsed.inSeconds >= seconds) {
              throw StateError('$message failed ${s.status} ${s.notice}');
            }
            await Future.delayed(const Duration(milliseconds: 50));
          }
          stdout.writeln('$message ${t.elapsedMilliseconds} ms');
        }

        s.foreground(false);
        await waitFor(() => s.focus.waiting && !s.control, 'Hand-back', 26);
        s.foreground(true);
        await waitFor(() => s.canSend, 'Reclaim', 5);
        if (controlTest) {
          await s.setControl(false);
          s.foreground(false);
          s.foreground(true);
          await Future<void>.delayed(const Duration(milliseconds: 400));
          if (s.control || s.busy) throw StateError('Manual hand-back lost');
          s.requestControl();
          await waitFor(() => s.canSend, 'Reopen after manual hand-back', 10);
          s.releaseAll();
          await waitFor(() => !s.control && !s.busy, 'Release all', 10);
          await s.close();
          return;
        }
        s.meter.mode = StreamMode.quality;
        final before = frames;
        for (var j = 0; j < 20; j++) {
          s.rfb!.key(0xffe1, true);
          s.rfb!.key(0xffe1, false);
          s.rfb!.pointer(100 + j * 3, 40, 0);
          await Future.delayed(const Duration(milliseconds: 100));
        }
        if (!s.canSend) throw StateError('Lost session during quality change');
        stdout.writeln('Frames after change ${frames - before}');
        s.releaseAll();
        await waitFor(() => !s.control && !s.busy, 'Release all', 5);
        await s.close();
        return;
      }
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
