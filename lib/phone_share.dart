import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'direct.dart';

typedef ShareFrame = ({int width, int height, Uint8List jpeg});

/// A single, explicitly approved, read-only iOS broadcast. Only advertises
/// the password handshake and Tight JPEG subset used by this client.
class PhoneShare {
  PhoneShare({
    required this.start,
    required this.nextFrame,
    required this.stop,
    required this.status,
  });
  final Future<void> Function() start;
  final Future<ShareFrame?> Function() nextFrame;
  final VoidCallback stop;
  ValueChanged<String> status;
  String? viewer;
  bool get live => viewer != null && !ended;
  static const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final _random = Random.secure();
  late final String password = List.generate(
    8,
    (_) => alphabet[_random.nextInt(alphabet.length)],
  ).join();
  ServerSocket? _listener;
  Socket? _client;
  Timer? _timeout;
  bool ended = false;
  bool authenticated = false;
  int failures = 0;
  Future<int> listen(InternetAddress address, {int port = 5901}) async {
    final server = await ServerSocket.bind(address, port);
    if (ended) {
      await server.close();
      throw const SocketException('Canceled');
    }
    _listener = server;
    _timeout = Timer(
      const Duration(minutes: 2),
      () => close('Invitation expired.'),
    );
    server.listen((client) {
      if (_client != null || ended) {
        client.destroy();
        return;
      }
      _client = client;
      unawaited(_serve(client));
    }, onError: (_) => close('Network unavailable.'));
    return server.port;
  }

  void close([String reason = 'Sharing stopped.']) {
    if (ended) return;
    ended = true;
    _timeout?.cancel();
    _listener?.close();
    _client?.destroy();
    if (authenticated) stop();
    status(reason);
  }

  Future<void> _serve(Socket socket) async {
    final input = StreamIterator<int>(socket.expand((chunk) => chunk));
    Future<int> byte() async {
      if (!await input.moveNext()) throw const SocketException('Disconnected');
      return input.current;
    }

    Future<Uint8List> read(int n) async {
      final bytes = Uint8List(n);
      for (int i = 0; i < n; i++) {
        bytes[i] = await byte();
      }
      return bytes;
    }

    final deadline = Timer(const Duration(seconds: 7), socket.destroy);
    try {
      unawaited(socket.done.catchError((Object _) {}));
      socket.setOption(SocketOption.tcpNoDelay, true);
      const banner = 'RFB 003.008\n';
      socket.add(ascii.encode(banner));
      if (ascii.decode(await read(12)) != banner) return;
      socket.add([1, 2]);
      if (await byte() != 2) return;
      final nonce = Uint8List.fromList(
        List.generate(16, (_) => _random.nextInt(256)),
      );
      socket.add(nonce);
      final received = await read(16);
      final expected = vncResponse(password, nonce);
      int difference = 0;
      for (int i = 0; i < 16; i++) {
        difference |= received[i] ^ expected[i];
      }
      if (difference != 0) {
        socket.add([0, 0, 0, 1, 0, 0, 0, 0]);
        await socket.flush();
        if (++failures >= 3) {
          close('Too many incorrect passwords. Create a new invitation.');
        }
        return;
      }
      socket.add([0, 0, 0, 0]);
      await byte(); // shared flag
      authenticated = true;
      deadline.cancel();
      _listener?.close();
      _timeout?.cancel();
      status(
        'Approve the broadcast to ${socket.remoteAddress.address} in the system picker.',
      );
      await start().timeout(const Duration(seconds: 50));
      if (ended) return;
      _timeout = Timer(
        const Duration(seconds: 15),
        () => close('No viewer request. Sharing stopped.'),
      );
      viewer = socket.remoteAddress.address;
      status('Sharing with $viewer · View only');
      int width = 1, height = 1;
      socket.add([
        0,
        1,
        0,
        1,
        32,
        24,
        0,
        1,
        0,
        255,
        0,
        255,
        0,
        255,
        0,
        8,
        16,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        105,
        79,
        83,
      ]);
      bool tight = false;
      ShareFrame? pending;
      final sinceCapture = Stopwatch();
      // One outstanding request at a time. Include encode and network time
      // in the frame period instead of adding a fixed sleep to every round trip.
      const period = 1000000 ~/ 24;
      int emptySamples = 0;
      while (!ended) {
        switch (await byte()) {
          case 0:
            await read(19);
          case 2:
            final count = ByteData.sublistView(await read(3)).getUint16(1);
            if (count > 128) return;
            final formats = ByteData.sublistView(await read(4 * count));
            final encodings = {
              for (var i = 0; i < count; i++) formats.getInt32(i * 4),
            };
            tight =
                encodings.contains(7) &&
                encodings.contains(-223) &&
                encodings.any((v) => v >= -32 && v <= -23);
          case 3:
            await read(9);
            _timeout?.cancel();
            _timeout = Timer(
              const Duration(minutes: 2),
              () => close('Viewer inactive. Sharing stopped.'),
            );
            if (!tight) return;
            if (pending == null) {
              // Wait locally for a change instead of sending 15 empty
              // response/request pairs per second on an idle display.
              final waited = Stopwatch()..start();
              do {
                // Back off native polling too when capture has gone idle.
                final interval = emptySamples >= 3 ? 80000 : period;
                final delay = interval - sinceCapture.elapsedMicroseconds;
                if (sinceCapture.isRunning && delay > 0) {
                  await Future<void>.delayed(Duration(microseconds: delay));
                }
                if (ended) return;
                sinceCapture
                  ..reset()
                  ..start();
                pending = await nextFrame().timeout(const Duration(seconds: 4));
                emptySamples = pending == null ? emptySamples + 1 : 0;
                if (ended) return;
              } while (pending == null && waited.elapsedMilliseconds < 420);
              if (pending == null) {
                socket.add([0, 0, 0, 0]);
                await socket.flush();
                continue;
              }
            }
            final frame = pending;
            if (width != frame.width || height != frame.height) {
              width = frame.width;
              height = frame.height;
              socket.add([
                0,
                0,
                0,
                1,
                0,
                0,
                0,
                0,
                width >> 8,
                width & 255,
                height >> 8,
                height & 255,
                255,
                255,
                255,
                33,
              ]);
            } else {
              pending = null;
              final n = frame.jpeg.length;
              if (n < 1 || n > 0x3fffff) return;
              socket.add([
                0,
                0,
                0,
                1,
                0,
                0,
                0,
                0,
                width >> 8,
                width & 255,
                height >> 8,
                height & 255,
                0,
                0,
                0,
                7,
                0x90,
                (n & 127) | (n >= 128 ? 128 : 0),
                if (n >= 128) ((n >> 7) & 127) | (n >= 16384 ? 128 : 0),
                if (n >= 16384) n >> 14,
              ]);
              socket.add(frame.jpeg);
            }
            await socket.flush();
          default:
            return; // No keyboard, pointer or clipboard input.
        }
      }
    } on PlatformException catch (error) {
      if (authenticated) close(error.message ?? 'Screen sharing stopped.');
    } on TimeoutException {
      if (authenticated) {
        close('Screen sharing timed out. Create a new invitation.');
      }
    } on SocketException {
      if (authenticated) close('Viewer disconnected.');
    } catch (_) {
      if (authenticated) {
        close(
          'Broadcast ended. Check screen sharing permission and the viewer connection.',
        );
      }
    } finally {
      deadline.cancel();
      socket.destroy();
      await input.cancel();
      _client = null;
      if (authenticated) close('Viewer disconnected.');
    }
  }
}

class SharePhone extends StatefulWidget {
  const SharePhone({super.key, this.onContinue});
  final void Function(PhoneShare, bool)? onContinue;
  @override
  State<SharePhone> createState() => _SharePhoneState();
}

class _SharePhoneState extends State<SharePhone> {
  static const channel = MethodChannel('dev.hermesscreens/share');
  List<InternetAddress> addresses = [];
  InternetAddress? selected;
  PhoneShare? broadcast;
  bool appOnly = false;
  bool disposing = false;
  String message = 'Checking network…';
  @override
  void initState() {
    super.initState();
    unawaited(setup());
  }

  Future<void> setup() async {
    try {
      if (await channel.invokeMethod<bool>('available') != true) {
        message = 'Screen sharing requires iOS 27 or later and screen capture permission.';
      } else {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
        addresses = [
          for (final i in interfaces)
            for (final a in i.addresses)
              if (privateAddress(a)) a,
        ];
        selected = addresses.firstOrNull;
        message = selected == null
            ? 'Connect to a private Wi-Fi network or VPN first.'
            : 'Choose an address on your private network. Share only with someone you trust. Screen traffic is unencrypted. Use a VPN for privacy.';
      }
    } catch (_) {
      message = 'Screen sharing unavailable on this device.';
    }
    if (mounted) setState(() {});
  }

  bool privateAddress(InternetAddress a) {
    final b = a.rawAddress;
    return b[0] == 10 ||
        b[0] == 192 && b[1] == 168 ||
        b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
        b[0] == 100 && b[1] >= 64 && b[1] <= 127;
  }

  Future<void> invite() async {
    final scope = appOnly;
    final share = PhoneShare(
      start: () => channel.invokeMethod<void>('start', scope),
      nextFrame: () async {
        final m = await channel.invokeMapMethod<String, dynamic>('frame');
        if (m == null) return null;
        return (
          width: m['width'] as int,
          height: m['height'] as int,
          jpeg: m['jpeg'] as Uint8List,
        );
      },
      stop: () {
        channel.setMethodCallHandler(null);
        unawaited(channel.invokeMethod<void>('stop'));
      },
      status: (s) {
        if (!disposing && mounted) setState(() => message = s);
      },
    );
    channel.setMethodCallHandler((call) async {
      if (call.method == 'ended') share.close();
    });
    setState(() {
      broadcast = share;
      message = 'Starting…';
    });
    try {
      await share.listen(selected!);
      if (mounted && !share.ended) {
        setState(
          () => message = 'On the other device choose Add server → iPhone or iPad. This invitation expires in two minutes. Approve only the viewer you expect.',
        );
      }
    } catch (_) {
      share.close('Could not start sharing on this address.');
    }
  }

  @override
  void dispose() {
    if (broadcast != null) channel.setMethodCallHandler(null);
    disposing = true;
    broadcast?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final share = broadcast;
    final active = share != null && !share.ended;
    final canContinue = share?.live == true && widget.onContinue != null;
    return PopScope(
      canPop: !active,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Share my screen'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message),
            if (!active && selected != null)
              SwitchListTile(
                title: const Text('Share only Hermes Screens'),
                contentPadding: EdgeInsets.zero,
                value: appOnly,
                onChanged: (v) => setState(() => appOnly = v),
              ),
            if (active) ...[
              const SizedBox(height: 10),
              Text(
                appOnly
                    ? 'Hermes Screens only'
                    : 'Entire iPhone or iPad screen',
              ),
            ],
            if (!active && addresses.isNotEmpty)
              DropdownButton<InternetAddress>(
                value: selected,
                items: [
                  for (final address in addresses)
                    DropdownMenuItem(
                      value: address,
                      child: Text(address.address),
                    ),
                ],
                onChanged: (v) => setState(() => selected = v),
              ),
            if (canContinue) ...[
              const SizedBox(height: 12),
              const Text(
                'Continuing will show the viewer your library and any remote screens you open.',
              ),
            ],
            if (active && !share.authenticated) ...[
              const SizedBox(height: 12),
              SelectableText('${selected!.address}:5901'),
              const SizedBox(height: 10),
              Text(
                share.password,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ],
          ],
        ),
        actions: [
          if (canContinue)
            TextButton(
              onPressed: () {
                if (share == null || !share.live) return;
                widget.onContinue!(share, appOnly);
                broadcast = null; // The library now owns the active session.
                Navigator.pop(context);
              },
              child: const Text('Continue in app'),
            ),
          if (active)
            FilledButton(
              onPressed: () => share.close(),
              child: const Text('Stop sharing'),
            )
          else ...[
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
            if (selected != null)
              FilledButton(
                onPressed: invite,
                child: const Text('Create invitation'),
              ),
          ],
        ],
      ),
    );
  }
}

/// Stays visible above the library, keyboard and full-screen viewer.
class SharingBar extends StatelessWidget {
  const SharingBar({super.key, required this.share, required this.appOnly});
  final PhoneShare share;
  final bool appOnly;
  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xff49232d),
    child: SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            const Icon(
              Icons.screen_share_rounded,
              color: Color(0xffffb1b8),
              size: 19,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '${appOnly ? "Sharing this app" : "Sharing screen"} · ${share.viewer}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              onPressed: share.close,
              child: const Text('Stop sharing'),
            ),
          ],
        ),
      ),
    ),
  );
}
