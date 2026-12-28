part of 'viewer.dart';

extension _Options on _ViewerState {
  Future<void> syncTick() async {
    if (widget.server.direct ||
        !mirror ||
        ModalRoute.of(context)?.isCurrent != true ||
        !foreground ||
        !session.canSend ||
        leaving ||
        clipping ||
        syncing) {
      return;
    }
    syncing = true;
    final gen = generation;
    bool valid() =>
        mounted &&
        gen == generation &&
        ModalRoute.of(context)?.isCurrent == true &&
        mirror &&
        foreground &&
        session.canSend &&
        !leaving &&
        !clipping;
    try {
      final count = await fileBridge.invokeMethod<int>('count');
      if (!valid() || count == null) return;
      final publish = localCount != null && localCount != count;
      localCount = count;
      String? text;
      if (publish) {
        text = (await Clipboard.getData('text/plain'))?.text;
        if (!valid() ||
            text == null ||
            text.isEmpty ||
            utf8.encode(text).length > 262144 ||
            count != await fileBridge.invokeMethod<int>('count')) {
          return;
        }
      }
      if (!valid()) return;
      final response = await session.api.request(
        '/api/plugins/agent-screens/workspace',
        body: {
          ...session.target,
          'op': publish ? 'publish' : 'clipboard',
          'token': remoteTag,
          'data': ?text,
        },
      );
      if (!valid()) return;
      remoteTag = response['tag'];
      final String? received = response['text'];
      if (received != null &&
          received.isNotEmpty &&
          count == await fileBridge.invokeMethod<int>('count') &&
          valid()) {
        final newCount = await fileBridge.invokeMethod<int>('replaceText', {
          'count': count,
          'text': received,
        });
        if (valid()) localCount = newCount;
      }
    } catch (e) {
      if (valid() && e is Problem && e.code == 404) {
        mirror = false;
        toast('Update Agent Screens to sync the clipboard.');
      }
    } finally {
      syncing = false;
    }
  }

  Future<void> dropped(dynamic paths) async {
    if (transferring || ModalRoute.of(context)?.isCurrent != true) return;
    final files = List<String>.from(paths);
    if (files.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Send to ${widget.server.label} · ${widget.name}?'),
        content: Text(
          files.take(5).map((e) => e.split('/').last).join('\n') +
              (files.length > 5 ? '\n+ ${files.length - 5} more' : ''),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Send'),
          ),
        ],
      ),
    );
    if (ok == true && mounted && foreground) await filesAction('send', files);
  }

  Future<void> filesAction(String op, [List<String>? files]) async {
    if (!session.canSend || transferring) return;
    transferring = true;
    try {
      if (session.rfb case PeerStream stream) {
        toast(
          op == 'send'
              ? 'Choose a destination on the host.'
              : 'Choose one file on the host.',
        );
        if (await stream.files(op) && mounted) toast('Transfer complete');
        return;
      }
      if (op == 'folder') {
        await session.api.request(
          '/api/plugins/agent-screens/workspace',
          body: {...session.target, 'op': 'folder'},
        );
        return;
      }
      String? destination;
      if (op == 'send') {
        files ??= await fileBridge.invokeListMethod<String>('pick');
        if (files == null || files.isEmpty) return;
      } else {
        destination = Platform.isIOS
            ? Directory.systemTemp.path
            : await fileBridge.invokeMethod<String>('destination');
        if (destination == null) return;
      }
      if (!mounted) return;
      if (!session.canSend) {
        toast('Take control to transfer files.');
        return;
      }
      final result = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) =>
            TransferDialog(session, sources: files, destination: destination),
      );
      if (mounted && result != null) toast(result);
    } catch (e) {
      if (mounted) toast(explain(e));
    } finally {
      transferring = false;
    }
  }

  Future<void> zoomMenu() async {
    releaseKeys();
    if (typing) redraw(() => typing = false);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: StatefulBuilder(
            builder: (c, rebuild) => zoomSettings((value) {
              redraw(() => pad.setZoom(value));
              rebuild(() {});
            }),
          ),
        ),
      ),
    );
    if (mounted && widget.selected) focus.requestFocus();
  }

  Widget zoomSettings(ValueChanged<double> zoom) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Zoom  ${(pad.zoom * 100).round()}%',
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 16,
                ),
              ),
            ),
            TextButton(
              onPressed: () => zoom(1),
              child: const Text('Fit screen'),
            ),
          ],
        ),
        Row(
          children: [
            IconButton(
              tooltip: 'Zoom out',
              onPressed: pad.zoom <= 1 ? null : () => zoom(pad.zoom - .25),
              icon: const Icon(Icons.remove_rounded),
            ),
            Expanded(
              child: Slider(
                value: pad.zoom,
                min: 1,
                max: Trackpad.maxZoom,
                divisions: 40,
                semanticFormatterCallback: (value) =>
                    '${(value * 100).round()}%',
                onChanged: zoom,
              ),
            ),
            IconButton(
              tooltip: 'Zoom in',
              onPressed: pad.zoom >= Trackpad.maxZoom
                  ? null
                  : () => zoom(pad.zoom + .25),
              icon: const Icon(Icons.add_rounded),
            ),
          ],
        ),
        Wrap(
          spacing: 8,
          children: [
            for (final v in [1.5, 2.0, 3.0, 4.0])
              TextButton(
                onPressed: () => zoom(v),
                child: Text('${(v * 100).round()}%'),
              ),
          ],
        ),
      ],
    ),
  );

  Future<void> options() async {
    releaseKeys();
    if (typing) redraw(() => typing = false);
    final action = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => FractionallySizedBox(
        heightFactor: .88,
        child: StatefulBuilder(
          builder: (c, rebuild) {
            void change(VoidCallback f) {
              redraw(f);
              rebuild(() {});
            }

            void delay(int seconds) => change(() {
              session.focus.configure(seconds);
              prefs?.setInt('${pref}delay', seconds);
            });
            Widget slider(
              String key,
              String label,
              double value,
              ValueChanged<double> setter,
            ) => ListTile(
              title: Text('$label   ${value.toStringAsFixed(1)}×'),
              subtitle: Slider(
                value: value,
                min: .3,
                max: 3,
                divisions: 27,
                onChanged: (v) => change(() => setter(v)),
                onChangeEnd: (v) => prefs?.setDouble('$pref$key', v),
              ),
            );
            final seconds = session.focus.seconds;
            Widget section(IconData icon, String name) => Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
              child: Row(
                children: [
                  Icon(icon, size: 17, color: design.iris),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      name,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 14,
                        color: design.iris,
                      ),
                    ),
                  ),
                ],
              ),
            );
            return ListView(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
              children: [
                ListTile(
                  tileColor: design.raised,
                  shape: design.outline(16),
                  title: Text(
                    widget.server.names[widget.name] ?? widget.name,
                    style: design.heading,
                  ),
                  subtitle: Text('${widget.server.label} · ${session.status}'),
                  trailing: IconButton(
                    tooltip: "Close settings",
                    onPressed: () => Navigator.pop(c),
                    icon: const Icon(Icons.close),
                  ),
                ),
                if (phoneStream != null)
                  ListTile(
                    title: Text(androidScreen ? 'Android' : 'iPhone or iPad'),
                    subtitle: Text(
                      !androidScreen
                          ? 'iOS allows viewing only in Hermes Screens.'
                          : session.viewOnly
                          ? 'To allow control, stop sharing and start again with Allow remote control on.'
                          : 'Click to tap, drag to swipe, hold to long-press and right-click to go back. '
                                '${phoneStream!.androidTyping ? "Type into an open field or use Paste to send text." : "Use the phone’s on-screen keyboard."}',
                    ),
                  ),
                if (!widget.server.direct) ...[
                  section(Icons.mouse_outlined, 'Session control'),
                  SwitchListTile(
                    title: const Text('Auto hand-back'),
                    subtitle: const Text(
                      'Return control to the agent when you switch away. Resume on focus if nobody else took over.',
                    ),
                    value: seconds > 0,
                    onChanged: (v) => delay(v ? 20 : 0),
                  ),
                  if (seconds > 0)
                    ListTile(
                      title: const Text('Time away'),
                      trailing: DropdownButton<int>(
                        value: seconds,
                        items: [
                          for (final n in [5, 10, 20, 30, 60, 120])
                            DropdownMenuItem(
                              value: n,
                              child: Text('$n seconds'),
                            ),
                        ],
                        onChanged: (n) => delay(n!),
                      ),
                    ),
                  ListTile(
                    title: const Text('Hand back all screens'),
                    leading: const Icon(Icons.pan_tool_outlined),
                    onTap: () => Navigator.pop(c, 'release'),
                  ),
                  const Divider(),
                ],
                section(Icons.aspect_ratio_rounded, 'Display'),
                zoomSettings((v) => change(() => pad.setZoom(v))),
                if (mobile)
                  ExpansionTile(
                    leading: const Icon(Icons.touch_app_outlined),
                    title: const Text('Touchpad gestures'),
                    children: [
                      for (final entry in [
                        (
                          'Slide one finger',
                          'Move the pointer. The zoomed screen follows it.',
                        ),
                        if (!session.viewOnly) ...[
                          (
                            'Tap with one finger',
                            widget.server.swapsButtons(widget.name)
                                ? (androidScreen ? 'Back' : 'Right-click')
                                : (androidScreen ? 'Tap' : 'Left-click'),
                          ),
                          (
                            'Tap with two fingers',
                            widget.server.swapsButtons(widget.name)
                                ? (androidScreen ? 'Tap' : 'Left-click')
                                : (androidScreen ? 'Back' : 'Right-click'),
                          ),
                          (
                            'Slide two fingers',
                            'Scroll vertically or horizontally.',
                          ),
                          ('Hold and move', 'Drag an item or select text.'),
                        ],
                        (
                          'Pinch',
                          'Zoom in or out. Hold the zoom button for precise controls.',
                        ),
                      ])
                        ListTile(
                          dense: true,
                          title: Text(entry.$1),
                          subtitle: Text(entry.$2),
                        ),
                    ],
                  ),
                ListTile(
                  title: const Text('Streaming'),
                  subtitle: DropdownButton<StreamMode>(
                    isExpanded: true,
                    value: session.meter.mode,
                    items: [
                      for (final m in StreamMode.values)
                        DropdownMenuItem(value: m, child: Text(m.label)),
                    ],
                    onChanged: (v) => change(() {
                      session.meter.mode = v!;
                      prefs?.setInt('${pref}mode', v.index);
                    }),
                  ),
                ),
                SwitchListTile(
                  title: const Text('Show performance'),
                  subtitle: const Text(
                    'Painted fps, incoming fps, bandwidth and latency',
                  ),
                  value: stats,
                  onChanged: (v) => change(() {
                    stats = v;
                    prefs?.setBool('${pref}stats', v);
                  }),
                ),
                if (!session.viewOnly || mobile)
                  section(Icons.touch_app_outlined, 'Pointer and scrolling'),
                if (!session.viewOnly)
                  ListenableBuilder(
                    listenable: widget.server,
                    builder: (_, _) => SwitchListTile(
                      title: const Text('Swap left and right mouse buttons'),
                      subtitle: Text(
                        mobile
                            ? 'Also swaps one-finger and two-finger taps on this screen.'
                            : 'Applies only to this screen.',
                      ),
                      value: widget.server.swapsButtons(widget.name),
                      onChanged: (value) {
                        widget.server.setSwapButtons(widget.name, value);
                        widget.onSwapButtons?.call(value);
                      },
                    ),
                  ),
                if (mobile) ...[
                  slider(
                    'pointer',
                    'Pointer speed',
                    pad.sensitivity,
                    (v) => pad.sensitivity = v,
                  ),
                  slider(
                    'scroll',
                    'Scroll speed',
                    pad.scrollSpeed,
                    (v) => pad.scrollSpeed = v,
                  ),
                ],
                if (session.rfb is PeerStream &&
                    phoneStream == null &&
                    (Platform.isMacOS || Platform.isIOS || pcDesktop)) ...[
                  section(Icons.swap_vert_rounded, 'File transfer'),
                  for (final send in [true, false])
                    ListTile(
                      title: Text(send ? 'Send files' : 'Receive a file'),
                      subtitle: const Text(
                        'Requires approval on the host · 512 MiB per file',
                      ),
                      leading: Icon(send ? Icons.upload_file : Icons.download),
                      enabled: session.canSend,
                      onTap: () => Navigator.pop(c, send ? 'send' : 'receive'),
                    ),
                ],
                if (!widget.server.direct) ...[
                  section(Icons.swap_vert_rounded, 'Clipboard and files'),
                  if (Platform.isMacOS)
                    SwitchListTile(
                      title: const Text('Sync text clipboard'),
                      subtitle: const Text(
                        'Share new text in both directions while this screen has focus and control. This can include private text.',
                      ),
                      value: mirror,
                      onChanged: (v) => change(() {
                        resetSync();
                        mirror = v;
                        prefs?.setBool('${pref}mirror', v);
                      }),
                    ),
                  ListTile(
                    title: const Text('Send files and folders'),
                    subtitle: Text(
                      session.canSend
                          ? 'Up to 512 MiB · hidden files skipped'
                          : 'Take control to transfer files',
                    ),
                    enabled: session.canSend,
                    leading: const Icon(Icons.upload_file),
                    onTap: () => Navigator.pop(c, 'send'),
                  ),
                  ListTile(
                    title: const Text('Open remote Outbox'),
                    subtitle: const Text(
                      'Place items here to receive them on this device.',
                    ),
                    leading: const Icon(Icons.folder_open),
                    enabled: session.canSend,
                    onTap: () => Navigator.pop(c, 'folder'),
                  ),
                  ListTile(
                    title: const Text('Receive Outbox'),
                    leading: const Icon(Icons.download),
                    enabled: session.canSend,
                    onTap: () => Navigator.pop(c, 'receive'),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
    if (!mounted) return;
    focus.requestFocus();
    if (action == 'release') {
      widget.handBackAll?.call();
    } else if (action != null) {
      await filesAction(action);
    }
  }
}
