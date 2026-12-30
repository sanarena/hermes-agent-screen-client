part of 'viewer.dart';

extension _Options on _ViewerState {
  Future<void> dropped(dynamic paths) async {
    if (transferring || ModalRoute.of(context)?.isCurrent != true) return;
    final files = List<String>.from(paths);
    if (files.isEmpty) return;
    final peer = session.rfb;
    final paste = peer is PeerStream && peer.quickFiles;
    if (peer is PeerStream && !peer.fileBatches) {
      toast('Update ScreenRobin on the host for file drops.');
      return;
    }
    if (peer is PeerStream && !peer.canTransfer) {
      toast('Take control to send files.');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(
          '${paste ? "Paste into" : "Send to"} ${widget.server.label} · ${widget.name}?',
        ),
        scrollable: true,
        content: Text(
          files.take(5).map((e) => localName(e)).join('\n') +
              (files.length > 5 ? '\n+ ${files.length - 5} more' : ''),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(paste ? 'Paste' : 'Send'),
          ),
        ],
      ),
    );
    if (ok == true &&
        mounted &&
        widget.selected &&
        identical(peer, session.rfb)) {
      await filesAction(paste ? 'paste' : 'send', files);
    }
  }

  Future<void> batchAction(
    PeerStream peer,
    String op, {
    List<String>? files,
    FileOffer? offer,
    int? revision,
  }) async {
    List<String>? picked;
    try {
      String? destination;
      if (op == 'send' || op == 'sendFolder') {
        files ??= picked = await chooseWorkspace(folder: op == 'sendFolder');
        if (files == null || files.isEmpty) return;
        op = 'send';
      } else if ((op == 'receive' || op == 'receiveFolder') && !stagedFiles) {
        destination = await peerDestination();
        if (destination == null) return;
      }
      // Android can report the picker result just before the resume event.
      if (stagedFiles && picked != null) {
        for (
          var i = 0;
          i < 20 &&
              mounted &&
              widget.selected &&
              session.rfb == peer &&
              !peer.canTransfer;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      if (!mounted || !widget.selected || session.rfb != peer) return;
      if (!peer.canTransfer) {
        toast('Session changed. Select the files again.');
        return;
      }
      final job = peer.fileJob(
        op,
        paths: files,
        destination: destination,
        offer: offer,
        revision: revision,
      );
      final result = await showDialog<List<String>>(
        context: context,
        barrierDismissible: false,
        builder: (_) => FileProgressDialog(job),
      );
      if (!mounted || result == null) return;
      if (op == 'copy' ||
          (op == 'receive' || op == 'receiveFolder') && !stagedFiles) {
        showFileShelf(result);
      }
      toast(switch (op) {
        'copy' => 'Files copied · paste within 30 minutes',
        'paste' => 'Paste sent',
        'receiveClipboard' => 'Copied from the phone',
        'sendClipboard' => 'Copied to the phone',
        _ => 'Transfer complete',
      });
    } finally {
      if (picked != null) await discardImports(picked);
      if (mounted && widget.selected) focus.requestFocus();
    }
  }

  Future<void> filesAction(String op, [List<String>? files]) async {
    final current = session.rfb;
    if (transferring ||
        !(current is PeerStream ? current.canTransfer : session.canSend)) {
      return;
    }
    List<String>? picked;
    transferring = true;
    try {
      if (session.rfb case PeerStream stream) {
        if (stream.fileBatches) {
          await batchAction(stream, op, files: files);
          return;
        }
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
      if (op == 'send' || op == 'sendFolder') {
        files ??= picked = await chooseWorkspace(folder: op == 'sendFolder');
        if (files == null || files.isEmpty) return;
      } else {
        destination = stagedFiles
            ? Directory.systemTemp.path
            : await peerDestination();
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
      if (picked != null) await discardImports(picked);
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
                          ? 'iOS allows viewing only in ScreenRobin.'
                          : session.viewOnly
                          ? 'To allow control, stop sharing and start again with Allow remote control on.'
                          : 'Click to tap, drag to swipe, hold to long-press and right-click to go back. '
                                '${phoneStream!.androidTyping ? "Type into an open field or use Paste to send text." : "Use the phone’s on-screen keyboard."}',
                    ),
                  ),
                if (session.agentHandoff) ...[
                  section(Icons.mouse_outlined, 'Session control'),
                  SwitchListTile(
                    title: const Text('Auto hand-back'),
                    subtitle: Text(
                      session.device?.openclaw == true
                          ? 'Switch to Watch when away. Returning requests control from OpenClaw and can replace another viewer.'
                          : session.localHandoff
                          ? 'Switch to Watch when away and resume on return. Install the Agent Zero helper and extension to pause desktop commands.'
                          : 'Return control to the agent when you switch away. Resume on focus if nobody else took over.',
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
                if (session.rfb case final PeerStream peer
                    when phoneStream == null || peer.fileBatches) ...[
                  section(Icons.swap_vert_rounded, 'File transfer'),
                  if (peer.fileBatches)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      child: Text(
                        peer.quickFiles
                            ? 'Copy and paste files with the usual shortcuts. Drop files to paste into the active remote folder. Up to 512 MiB per batch.'
                            : phoneStream != null
                            ? 'Keep ScreenRobin open on the host phone to approve each transfer.'
                            : 'The host approves each batch up to 512 MiB. Enable File clipboard on the host for direct copy and paste.',
                      ),
                    ),
                  for (final (op, title, icon) in [
                    (
                      'send',
                      peer.fileBatches && !separateFolderPicker
                          ? 'Send files and folders'
                          : 'Send files',
                      Icons.upload_file,
                    ),
                    if (peer.fileBatches && separateFolderPicker)
                      (
                        'sendFolder',
                        'Send folder',
                        Icons.drive_folder_upload_outlined,
                      ),
                    (
                      'receive',
                      !peer.fileBatches
                          ? 'Receive a file'
                          : peer.macHost || peer.iosHost
                          ? 'Receive files and folders'
                          : 'Receive files',
                      Icons.download,
                    ),
                    if (peer.fileBatches && phoneStream != null) ...[
                      (
                        'sendClipboard',
                        'Send my clipboard',
                        Icons.content_paste_go_rounded,
                      ),
                      (
                        'receiveClipboard',
                        'Copy phone clipboard',
                        Icons.content_copy_rounded,
                      ),
                    ],
                    if (peer.fileBatches && !peer.macHost && !peer.iosHost)
                      (
                        'receiveFolder',
                        'Receive folder',
                        Icons.folder_copy_outlined,
                      ),
                  ])
                    ListTile(
                      title: Text(title),
                      leading: Icon(icon),
                      enabled: peer.canTransfer,
                      subtitle: peer.fileBatches
                          ? null
                          : const Text(
                              'Requires approval on the host · 512 MiB per file',
                            ),
                      onTap: () => Navigator.pop(c, op),
                    ),
                ],
                if (phoneStream == null) ...[
                  section(Icons.swap_vert_rounded, 'Clipboard and files'),
                  if (session.rfb case PeerStream(supportsSync: false))
                    const ListTile(
                      title: Text('Automatic clipboard sync unavailable'),
                      subtitle: Text(
                        'Update ScreenRobin on the host and enable remote control.',
                      ),
                    )
                  else
                    SwitchListTile(
                      title: const Text('Sync clipboard automatically'),
                      subtitle: Text(
                        'Shares new ${session.rfb is PeerStream ? "text and supported media" : "text"} with this device and other connected screens when you switch. This can include private data.',
                      ),
                      value: mirror,
                      onChanged: (v) => change(() {
                        resetSync();
                        mirror = v;
                        updateClipboardMembership();
                        prefs?.setBool('${pref}mirror', v);
                      }),
                    ),
                ],
                if (!widget.server.direct) ...[
                  ListTile(
                    title: Text(
                      separateFolderPicker
                          ? 'Send files'
                          : 'Send files and folders',
                    ),
                    subtitle: Text(
                      session.canSend
                          ? 'Up to 512 MiB · hidden files skipped'
                          : 'Take control to transfer files',
                    ),
                    enabled: session.canSend,
                    leading: const Icon(Icons.upload_file),
                    onTap: () => Navigator.pop(c, 'send'),
                  ),
                  if (separateFolderPicker)
                    ListTile(
                      title: const Text('Send folder'),
                      leading: const Icon(Icons.drive_folder_upload_outlined),
                      enabled: session.canSend,
                      onTap: () => Navigator.pop(c, 'sendFolder'),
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
