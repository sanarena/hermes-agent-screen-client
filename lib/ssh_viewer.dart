import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'design.dart' as design;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import 'hermes.dart';
import 'library.dart';
import 'ssh.dart';
import 'sftp_browser.dart';
import 'viewer.dart' show smallStill;

class SshViewer extends StatefulWidget {
  final Server server;
  final bool selected, showSwitcher;
  final VoidCallback toggleSwitcher, library, onClose;
  final ValueChanged<String> status;
  final ValueChanged<Uint8List>? thumbnail;
  final Future<void> Function(Uint8List, DateTime)? libraryPreview;
  const SshViewer(
    this.server, {
    super.key,
    required this.selected,
    required this.showSwitcher,
    required this.toggleSwitcher,
    required this.library,
    required this.onClose,
    required this.status,
    this.thumbnail,
    this.libraryPreview,
  });
  @override
  State<SshViewer> createState() => _SshViewerState();
}

class _SshViewerState extends State<SshViewer> with WidgetsBindingObserver {
  static const _keys = MethodChannel('dev.hermesscreens/keys');
  final terminal = Terminal(maxLines: 5000);
  final selection = TerminalController();
  final focus = FocusNode();
  SSHClient? connection;
  SSHSession? shell;
  bool files = false,
      ctrl = false,
      alt = false,
      connecting = false,
      closing = false;
  String? issue;
  final previewKey = GlobalKey();
  Timer? snapshotTimer;
  final lastSnapshot = Stopwatch();
  int generation = 0;
  bool pending = false, capturing = false, urgent = false;
  bool visible = true;
  bool get active => visible && widget.selected && !closing;
  bool get canCapture =>
      !closing &&
      connection != null &&
      (files || shell != null) &&
      (widget.thumbnail != null || widget.libraryPreview != null);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final next =
        state == AppLifecycleState.resumed ||
        (!mobile && state == AppLifecycleState.inactive);
    if (visible == next) return;
    setState(() => visible = next);
    resetPreview();
  }

  void resetPreview() {
    generation++;
    snapshotTimer?.cancel();
    snapshotTimer = null;
    pending = urgent = false;
    schedulePreview(immediate: true);
  }

  // Capture the rendered content once for both sizes. Shell traffic, scroll
  // events and directory changes drive this, never the blinking caret.
  void schedulePreview({bool immediate = false}) {
    if (!active || !canCapture) return;
    pending = true;
    if (immediate) {
      urgent = true;
      snapshotTimer?.cancel();
      snapshotTimer = null;
    }
    if (capturing || snapshotTimer != null) return;
    final wait = urgent || !lastSnapshot.isRunning
        ? 0
        : math.max(0, 3000 - lastSnapshot.elapsedMilliseconds);
    snapshotTimer = Timer(Duration(milliseconds: wait), () {
      snapshotTimer = null;
      unawaited(capture());
    });
  }

  Future<void> capture({bool lastPaint = false}) async {
    if (!canCapture || !pending || capturing) return;
    capturing = true;
    final token = generation;
    bool valid() => mounted && token == generation && canCapture;
    ui.Image? image;
    try {
      if (!lastPaint) await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !valid()) return;
      pending = urgent = false;
      final boundary =
          previewKey.currentContext?.findRenderObject()
              as RenderRepaintBoundary?;
      if (boundary == null || !boundary.hasSize || boundary.size.isEmpty) {
        return;
      }
      final size = boundary.size;
      final scale = math.min(
        MediaQuery.devicePixelRatioOf(context),
        math.min(1280 / size.width, 900 / size.height),
      );
      lastSnapshot
        ..reset()
        ..start();
      final taken = DateTime.now();
      image = await boundary.toImage(pixelRatio: scale);
      if (!valid()) return;
      if (widget.thumbnail != null) {
        final small = await smallStill(image);
        if (!valid()) return;
        if (small != null) widget.thumbnail?.call(small);
      }
      if (widget.libraryPreview != null) {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        if (valid() && bytes != null) {
          await widget.libraryPreview?.call(bytes.buffer.asUint8List(), taken);
        }
      }
    } catch (_) {
      // A detached surface or image encoding failure must not end the session.
    } finally {
      image?.dispose();
      capturing = false;
      if (mounted && pending) schedulePreview();
    }
  }

  void changeMode() {
    focus.unfocus();
    setState(() {
      files = !files;
      hasOpenedFiles = true;
      ctrl = alt = false;
    });
    widget.status(
      files
          ? 'SFTP'
          : shell != null
          ? 'SSH'
          : 'Shell ended',
    );
    resetPreview();
    if (!files && !mobile) focus.requestFocus();
  }

  bool get mobile =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    visible =
        state == null ||
        state == AppLifecycleState.resumed ||
        (!mobile && state == AppLifecycleState.inactive);
    if (Platform.isMacOS) {
      _keys.setMethodCallHandler((call) async {
        if (call.method == 'close') close();
      });
    }
    terminal.onOutput = write;
    terminal.onResize = (w, h, x, y) {
      shell?.resizeTerminal(w, h, x, y);
      if (!files) schedulePreview();
    };
    connect();
  }

  @override
  void didUpdateWidget(SshViewer old) {
    super.didUpdateWidget(old);
    if ((widget.thumbnail == null) != (old.thumbnail == null) ||
        (widget.libraryPreview == null) != (old.libraryPreview == null) ||
        (!old.selected && widget.selected)) {
      resetPreview();
    } else if (old.selected && !widget.selected) {
      // Save the last visible frame before Offstage stops painting this tab.
      snapshotTimer?.cancel();
      snapshotTimer = null;
      unawaited(capture(lastPaint: true));
    }
    if (!widget.selected) {
      focus.unfocus();
    } else if (!old.selected && !files && !mobile) {
      focus.requestFocus();
    }
  }

  void close() {
    if (closing) return;
    closing = true;
    connection?.close();
    widget.onClose();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    snapshotTimer?.cancel();
    closing = true;
    if (Platform.isMacOS) _keys.setMethodCallHandler(null);
    connection?.close();
    selection.dispose();
    focus.dispose();
    super.dispose();
  }

  void write(String data) {
    if (shell == null || closing) return;
    if (ctrl && data.length == 1) {
      final c = data.toUpperCase().codeUnitAt(0);
      if (c >= 64 && c <= 95) data = String.fromCharCode(c & 31);
      if (c == 32) data = '\x00';
    }
    if (alt) data = '\x1b$data';
    if (ctrl || alt) {
      setState(() {
        ctrl = alt = false;
      });
    }
    shell!.write(utf8.encode(data));
  }

  void ended(SSHClient client, String reason) {
    if (!mounted || closing || connection != client) return;
    connection = null;
    client.close();
    setState(() {
      issue = reason;
      connecting = files = false;
      shell = null;
    });
    resetPreview();
    widget.status('Disconnected');
  }

  Future<void> connect() async {
    if (connecting || closing) return;
    setState(() {
      connecting = true;
      issue = null;
    });
    try {
      final client = await connectSsh(widget.server.device!);
      if (!mounted || closing) {
        client.close();
        return;
      }
      connection = client;
      unawaited(
        client.done
            .catchError((_) {})
            .then((_) => ended(client, 'SSH disconnected.')),
      );
      await openShell(client);
    } catch (error) {
      if (!mounted || closing) return;
      setState(() {
        issue = explain(error);
        connecting = false;
      });
      widget.status('Disconnected');
    }
  }

  Future<void> openShell(SSHClient client) async {
    try {
      final channel = await client
          .shell(
            pty: SSHPtyConfig(
              type: 'xterm-256color',
              width: terminal.viewWidth,
              height: terminal.viewHeight,
            ),
          )
          .timeout(const Duration(seconds: 15));
      if (!mounted || closing || connection != client) {
        channel.close();
        return;
      }
      shell = channel;
      for (final stream in [channel.stdout, channel.stderr]) {
        stream
            .cast<List<int>>()
            .transform(const Utf8Decoder(allowMalformed: true))
            .listen((text) {
              if (mounted && !closing && shell == channel) {
                terminal.write(text);
                if (!files) schedulePreview();
              }
            }, onError: (_) => ended(client, 'SSH disconnected.'));
      }
      unawaited(
        channel.done.catchError((_) {}).then((_) {
          if (!mounted || closing || shell != channel) return;
          setState(() {
            shell = null;
            issue = 'Shell ended.';
          });
          if (!files) widget.status('Shell ended');
        }),
      );
      setState(() {
        connecting = false;
        issue = null;
      });
      widget.status('SSH');
      resetPreview();
      if (widget.selected && !mobile) focus.requestFocus();
    } catch (_) {
      if (!mounted || closing || connection != client) return;
      setState(() {
        connecting = false;
        issue =
            'Shell unavailable. Check that the host allows terminal access.';
        files = true;
        hasOpenedFiles = files;
      });
      widget.status('SFTP');
      resetPreview();
    }
  }

  Future<void> copy() async {
    final range = selection.selection;
    if (range == null) return;
    final text = terminal.buffer.getText(range);
    selection.clearSelection();
    await Clipboard.setData(ClipboardData(text: text));
  }

  Future<void> paste() async {
    final active = shell;
    final text = (await Clipboard.getData('text/plain'))?.text;
    if (!mounted ||
        text == null ||
        active == null ||
        shell != active ||
        !widget.selected) {
      return;
    }
    if (text.contains(RegExp(r'[\r\n\x1b]'))) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Paste into terminal?'),
          content: const Text(
            'This text includes line breaks or escape characters and could run commands.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Paste'),
            ),
          ],
        ),
      );
      if (confirmed != true ||
          !mounted ||
          shell != active ||
          !widget.selected) {
        return;
      }
    }
    terminal.paste(text);
  }

  Widget terminalKeys() => SizedBox(
    height: 44,
    child: ListView(
      scrollDirection: Axis.horizontal,
      children: [
        for (final entry in {'Ctrl': ctrl, 'Alt': alt}.entries)
          TextButton(
            style: TextButton.styleFrom(
              backgroundColor: entry.value
                  ? design.iris.withValues(alpha: .22)
                  : null,
              minimumSize: const Size(48, 40),
            ),
            onPressed: () => setState(() {
              if (entry.key == 'Ctrl') {
                ctrl = !ctrl;
              } else {
                alt = !alt;
              }
            }),
            child: Text(entry.key),
          ),
        for (final entry in const {
          'Esc': TerminalKey.escape,
          'Tab': TerminalKey.tab,
          '←': TerminalKey.arrowLeft,
          '↑': TerminalKey.arrowUp,
          '↓': TerminalKey.arrowDown,
          '→': TerminalKey.arrowRight,
          'Home': TerminalKey.home,
          'End': TerminalKey.end,
          'PgUp': TerminalKey.pageUp,
          'PgDn': TerminalKey.pageDown,
          'Del': TerminalKey.delete,
        }.entries)
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(42, 40)),
            onPressed: () => terminal.keyInput(entry.value),
            child: Text(entry.key),
          ),
        IconButton(
          onPressed: focus.unfocus,
          tooltip: 'Hide keyboard',
          icon: const Icon(Icons.keyboard_hide_outlined),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !widget.selected,
    onPopInvokedWithResult: (popped, result) {
      if (popped || !widget.selected || closing) return;
      if (files) {
        changeMode();
      } else if (mobile && focus.hasFocus) {
        focus.unfocus();
      } else {
        widget.library();
      }
    },
    child: Scaffold(
      backgroundColor: design.bg,
      body: SafeArea(
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: 'Library',
                  onPressed: widget.library,
                  icon: const Icon(Icons.grid_view_rounded),
                ),
                if (MediaQuery.sizeOf(context).width > 540) ...[
                  design.IconWell(
                    files ? Icons.folder_open_rounded : Icons.terminal_rounded,
                    size: 32,
                    color: design.sky,
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    widget.server.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                if (!files && shell != null) ...[
                  IconButton(
                    tooltip: 'Copy selection',
                    onPressed: copy,
                    icon: const Icon(Icons.copy_rounded, size: 19),
                  ),
                  IconButton(
                    tooltip: 'Paste',
                    onPressed: paste,
                    icon: const Icon(Icons.paste_rounded, size: 19),
                  ),
                ],
                IconButton(
                  tooltip: files ? 'Terminal' : 'SFTP files',
                  onPressed: connection == null || connecting
                      ? null
                      : changeMode,
                  icon: Icon(
                    files ? Icons.terminal_rounded : Icons.folder_open_rounded,
                    color: design.iris,
                  ),
                ),
                IconButton(
                  tooltip: 'Toggle switcher',
                  onPressed: widget.toggleSwitcher,
                  icon: Icon(
                    Icons.view_carousel_outlined,
                    color: widget.showSwitcher ? design.iris : null,
                  ),
                ),
                IconButton(
                  tooltip: 'Disconnect',
                  onPressed: close,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (connecting) const LinearProgressIndicator(),
            if (issue != null && !files)
              ListTile(
                title: Text(issue!),
                trailing: TextButton(
                  onPressed: () {
                    if (connection == null) {
                      connect();
                    } else {
                      setState(() {
                        connecting = true;
                        issue = null;
                      });
                      openShell(connection!);
                    }
                  },
                  child: const Text('Reconnect'),
                ),
              ),
            Expanded(
              child: NotificationListener<ScrollEndNotification>(
                onNotification: (_) {
                  schedulePreview();
                  return false;
                },
                child: RepaintBoundary(
                  key: previewKey,
                  child: Material(
                    color: design.bg,
                    child: IndexedStack(
                      index: files ? 1 : 0,
                      children: [
                        TerminalView(
                          terminal,
                          controller: selection,
                          focusNode: focus,
                          readOnly: shell == null,
                          backgroundOpacity: .42,
                          textStyle: TerminalStyle(fontSize: mobile ? 12 : 14),
                          onKeyEvent: (node, event) {
                            if (event is KeyDownEvent &&
                                HardwareKeyboard.instance.isMetaPressed) {
                              if (event.logicalKey == LogicalKeyboardKey.keyC) {
                                copy();
                                return KeyEventResult.handled;
                              }
                              if (event.logicalKey == LogicalKeyboardKey.keyV) {
                                paste();
                                return KeyEventResult.handled;
                              }
                            }
                            return KeyEventResult.ignored;
                          },
                          onSecondaryTapDown: (_, _) =>
                              selection.selection == null ? paste() : copy(),
                        ),
                        if (connection != null && (files || hasOpenedFiles))
                          SftpBrowser(
                            key: ObjectKey(connection),
                            open: connection!.sftp,
                            label: widget.server.label,
                            profile: widget.server.previewId,
                            active: active && files,
                            onChanged: () {
                              if (files) schedulePreview(immediate: true);
                            },
                          )
                        else
                          const SizedBox.shrink(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (!files && mobile && shell != null) terminalKeys(),
          ],
        ),
      ),
    ),
  );
  bool hasOpenedFiles = false;
}
