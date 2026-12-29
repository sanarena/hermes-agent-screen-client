import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'library.dart';
import 'switcher.dart';
import 'viewer.dart';
import 'ssh_viewer.dart';

// Each window owns one Flutter engine. Share only a compact still and
// display metadata with sibling engines. No second feed or preview request.
class DesktopViewer extends StatefulWidget {
  final String id, profile;
  final Server server;
  final bool watch, start;
  const DesktopViewer(
    this.id,
    this.server,
    this.profile, {
    required this.watch,
    required this.start,
    super.key,
  });
  @override
  State<DesktopViewer> createState() => _DesktopViewerState();
}

class _DesktopViewerState extends State<DesktopViewer> {
  static const channel = MethodChannel('dev.hermesscreens/windows');
  final pictures = <String, ValueNotifier<Uint8List?>>{};
  List<ScreenTab> entries = [];
  String lastStatus = '';
  bool enabled = true, previews = false, libraryVisible = false;

  @override
  void initState() {
    super.initState();
    channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      if (call.method == 'strip') update(call.arguments);
      if (call.method == 'swapButtons') {
        widget.server.setSwapButtons(widget.profile, call.arguments as bool);
      }
      if (call.method == 'libraryVisible') {
        setState(() => libraryVisible = call.arguments);
      }
      if (call.method == 'still') {
        final data = call.arguments as Map;
        pictures[data['id']]?.value = data['bytes'];
      }
    });
    unawaited(channel.invokeMethod<void>('subscribe'));
  }

  void update(Map data) {
    final list = (data['items'] as List).cast<Map>();
    final live = list.map((e) => e['id']).toSet();
    pictures.removeWhere((key, notifier) {
      if (live.contains(key)) return false;
      notifier.dispose();
      return true;
    });
    enabled = data['enabled'];
    previews = data['previews'];
    libraryVisible = data['libraryVisible'] ?? false;
    entries = [];
    for (final item in list) {
      final String id = item['id'];
      final photo = pictures.putIfAbsent(id, () => ValueNotifier(null));
      photo.value = item['bytes'];
      entries.add(
        ScreenTab(
          id,
          item['title'],
          item['host'],
          () => channel.invokeMethod<void>('focus', id),
          status: item['status'] ?? '',
          preview: previews
              ? ValueListenableBuilder(
                  valueListenable: photo,
                  builder: (_, bytes, _) => bytes == null
                      ? noThumbnail
                      : Image.memory(
                          bytes,
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.medium,
                          gaplessPlayback: true,
                        ),
                )
              : null,
        ),
      );
    }
    setState(() {});
  }

  @override
  void dispose() {
    channel.setMethodCallHandler(null);
    for (final p in pictures.values) {
      p.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Colors.black,
    child: Column(
      children: [
        Expanded(
          child: widget.server.ssh
              ? SshViewer(
                  widget.server,
                  selected: true,
                  thumbnail: enabled && previews ? send : null,
                  libraryPreview: previews ? sendCard : null,
                  showSwitcher: enabled,
                  toggleSwitcher: () =>
                      channel.invokeMethod<void>('switcher', !enabled),
                  library: () => channel.invokeMethod<void>('library'),
                  status: (value) =>
                      channel.invokeMethod<void>('status', value),
                  onClose: () => channel.invokeMethod<void>('finish'),
                )
              : Viewer(
                  widget.server,
                  widget.profile,
                  start: widget.start,
                  watch: widget.watch,
                  onSwapButtons: (value) =>
                      channel.invokeMethod<void>('swapButtons', value),
                  handBackAll: () => channel.invokeMethod<void>('handBackAll'),
                  onStatus: (s) {
                    if (lastStatus == s.status) return;
                    lastStatus = s.status;
                    channel.invokeMethod<void>('status', lastStatus);
                  },
                  showSwitcher: enabled,
                  toggleSwitcher: () =>
                      channel.invokeMethod<void>('switcher', !enabled),
                  thumbnail: enabled && previews ? send : null,
                  libraryVisible: libraryVisible,
                  libraryPreview: previews && widget.server.direct
                      ? sendCard
                      : null,
                ),
        ),
        if (enabled && entries.isNotEmpty)
          ScreenStrip(
            entries,
            widget.id,
            () => channel.invokeMethod<void>('library'),
          ),
      ],
    ),
  );
  Future<void> sendCard(Uint8List bytes, DateTime taken) =>
      channel.invokeMethod<void>('deviceFrame', {
        'bytes': bytes,
        'taken': taken.millisecondsSinceEpoch,
      });

  void send(Uint8List bytes) => channel.invokeMethod<void>('still', bytes);
}
