import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import 'design.dart' as design;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

import 'hermes.dart';
import 'library.dart';
import 'ssh.dart';
import 'sftp.dart';
import 'transfers.dart' show fileBridge;

class SshViewer extends StatefulWidget {
  final Server server;
  final bool selected, showSwitcher;
  final VoidCallback toggleSwitcher, library, onClose;
  final ValueChanged<String> status;
  const SshViewer(
    this.server, {
    super.key,
    required this.selected,
    required this.showSwitcher,
    required this.toggleSwitcher,
    required this.library,
    required this.onClose,
    required this.status,
  });
  @override
  State<SshViewer> createState() => _SshViewerState();
}

class _SshViewerState extends State<SshViewer> {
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
  bool get mobile =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android;
  @override
  void initState() {
    super.initState();
    if (Platform.isMacOS) {
      _keys.setMethodCallHandler((call) async {
        if (call.method == 'close') close();
      });
    }
    terminal.onOutput = write;
    terminal.onResize = (w, h, x, y) => shell?.resizeTerminal(w, h, x, y);
    connect();
  }

  @override
  void didUpdateWidget(SshViewer old) {
    super.didUpdateWidget(old);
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
              if (mounted && !closing && shell == channel) terminal.write(text);
            }, onError: (_) => ended(client, 'SSH disconnected.'));
      }
      unawaited(
        channel.done.catchError((_) {}).then((_) {
          if (!mounted || closing || shell != channel) return;
          setState(() {
            shell = null;
            issue = 'Shell ended.';
          });
          widget.status('SFTP');
        }),
      );
      setState(() {
        connecting = false;
        issue = null;
      });
      widget.status('SSH');
      if (widget.selected && !mobile) focus.requestFocus();
    } catch (_) {
      if (!mounted || closing || connection != client) return;
      setState(() {
        connecting = false;
        issue =
            'Shell unavailable. Check that the host allows terminal access.';
        files = Platform.isIOS || Platform.isMacOS;
        hasOpenedFiles = files;
      });
      widget.status('SFTP');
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
        setState(() => files = false);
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
                if (Platform.isIOS || Platform.isMacOS)
                  IconButton(
                    tooltip: files ? 'Terminal' : 'SFTP files',
                    onPressed: connection == null || connecting
                        ? null
                        : () {
                            focus.unfocus();
                            setState(() {
                              files = !files;
                              hasOpenedFiles = true;
                              ctrl = alt = false;
                            });
                            if (!files && !mobile) focus.requestFocus();
                          },
                    icon: Icon(
                      files
                          ? Icons.terminal_rounded
                          : Icons.folder_open_rounded,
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
              child: IndexedStack(
                index: files ? 1 : 0,
                children: [
                  Column(
                    children: [
                      Expanded(
                        child: TerminalView(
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
                      ),
                      if (mobile && shell != null) terminalKeys(),
                    ],
                  ),
                  if (connection != null && (files || hasOpenedFiles))
                    _Files(connection!, key: ObjectKey(connection))
                  else
                    const SizedBox.shrink(),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
  bool hasOpenedFiles = false;
}

class _Files extends StatefulWidget {
  final SSHClient client;
  const _Files(this.client, {super.key});
  @override
  State<_Files> createState() => _FilesState();
}

class _FilesState extends State<_Files> {
  SftpClient? sftp;
  SftpTransfer? transfer;
  List<SftpName> entries = [];
  String path = '.', message = '';
  bool busy = false;
  double? progress;
  @override
  void initState() {
    super.initState();
    run(() => load('.'));
  }

  @override
  void dispose() {
    transfer?.canceled = true;
    unawaited(sftp?.close().catchError((_) {}));
    super.dispose();
  }

  Future<void> load(String dir) async {
    final client = sftp ??= await widget.client.sftp().timeout(
      const Duration(seconds: 12),
    );
    if (!mounted) {
      await client.close();
      return;
    }
    final full = await client.absolute(dir);
    final items = await client.listdir(full);
    items.removeWhere(
      (e) =>
          e.filename == '.' || e.filename == '..' || e.filename.contains('/'),
    );
    items.sort(
      (a, b) => a.attr.isDirectory == b.attr.isDirectory
          ? a.filename.toLowerCase().compareTo(b.filename.toLowerCase())
          : a.attr.isDirectory
          ? -1
          : 1,
    );
    if (mounted) {
      setState(() {
        path = full;
        entries = items;
      });
    }
  }

  Future<void> run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      await task();
    } catch (error) {
      message = error is Problem
          ? error.message
          : error is FileSystemException
          ? 'Check the destination and choose a new name if the file exists.'
          : 'SFTP failed. Check access, SFTP support and existing files.';
    } finally {
      if (mounted) {
        setState(() {
          transfer = null;
          progress = null;
          busy = false;
        });
      }
    }
  }

  SftpTransfer start() {
    final timer = Stopwatch()..start();
    setState(() {
      progress = 0;
    });
    return transfer = SftpTransfer(sftp!, (n, total) {
      if (mounted && (n == total || timer.elapsedMilliseconds >= 80)) {
        timer.reset();
        setState(() => progress = total == 0 ? 1 : (n / total).clamp(0, 1));
      }
    });
  }

  Future<void> upload() async {
    final paths = await fileBridge.invokeListMethod<String>('pickFiles');
    if (paths == null || paths.isEmpty) return;
    try {
      if (!mounted) return;
      final task = start();
      for (final file in paths) {
        task.check();
        await task.upload(File(file), path);
      }
    } finally {
      if (Platform.isIOS) {
        for (final name in paths) {
          try {
            await File(name).delete();
          } catch (_) {}
        }
      }
      if (mounted) await load(path);
    }
    message = 'Upload complete.';
  }

  Future<void> download(String name) async {
    final folder = Platform.isIOS
        ? await Directory.systemTemp.createTemp('sftp-')
        : null;
    try {
      final destination =
          folder?.path ?? await fileBridge.invokeMethod<String>('destination');
      if (!mounted || destination == null) return;
      final file = await start().download(path, name, Directory(destination));
      if (!mounted) return;
      await fileBridge.invokeMethod(
        Platform.isIOS ? 'export' : 'reveal',
        file.path,
      );
    } finally {
      await folder?.delete(recursive: true);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Row(
        children: [
          IconButton(
            tooltip: 'Parent folder',
            onPressed: busy || path == '/'
                ? null
                : () => run(() => load('$path/..')),
            icon: const Icon(Icons.arrow_upward),
          ),
          Expanded(
            child: Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
          ),
          IconButton(
            tooltip: 'Refresh files',
            onPressed: busy ? null : () => run(() => load(path)),
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: 'Upload files',
            onPressed: busy || sftp == null || path == '.'
                ? null
                : () => run(upload),
            icon: const Icon(Icons.upload_file_rounded),
          ),
        ],
      ),
      if (busy)
        Row(
          children: [
            Expanded(child: LinearProgressIndicator(value: progress)),
            if (transfer != null)
              TextButton(
                onPressed: () => transfer?.canceled = true,
                child: const Text('Cancel'),
              ),
          ],
        ),
      if (message.isNotEmpty)
        Padding(padding: const EdgeInsets.all(12), child: Text(message)),
      Expanded(
        child: ListView.builder(
          itemCount: entries.length,
          itemBuilder: (_, i) {
            final e = entries[i],
                dir = e.attr.isDirectory,
                file = e.attr.isFile;
            return ListTile(
              leading: Icon(
                dir ? Icons.folder : Icons.insert_drive_file_outlined,
                color: dir ? design.iris : null,
              ),
              title: Text(
                e.filename,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: file ? Text('${e.attr.size ?? 0} bytes') : null,
              trailing: Icon(
                dir
                    ? Icons.chevron_right
                    : file
                    ? Icons.download_rounded
                    : Icons.block,
              ),
              enabled: !busy && (dir || file),
              onTap: () => run(
                () => dir ? load('$path/${e.filename}') : download(e.filename),
              ),
            );
          },
        ),
      ),
    ],
  );
}
