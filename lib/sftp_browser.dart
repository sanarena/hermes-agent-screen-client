import 'package:flutter/foundation.dart' show listEquals;

import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';

import 'sftp_jobs.dart';
import 'sftp_documents.dart';
import 'sftp_parcel.dart';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/gestures.dart'
    show kPrimaryButton, kDoubleTapTimeout, PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderMetaData;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart' as design;
import 'hermes.dart';
import 'peer_desktop.dart';
import 'sftp.dart';
import 'sftp_actions.dart';
import 'sftp_icons.dart';
import 'sftp_menu.dart';
import 'transfers.dart' show validRelativeName, localName;

part 'sftp_finder.dart';
part 'sftp_drag.dart';
part 'sftp_selection.dart';
part 'sftp_sessions.dart';
part 'sftp_preview.dart';
part 'sftp_extras.dart';

class SftpBrowser extends StatefulWidget {
  final Future<SftpClient> Function() open;
  final bool active;
  final String label;
  final String? profile;
  final VoidCallback? closePane;
  final VoidCallback onChanged;

  const SftpBrowser({
    super.key,
    required this.open,
    required this.active,
    this.label = 'SFTP',
    this.profile,
    this.closePane,
    required this.onChanged,
  });

  @override
  State<SftpBrowser> createState() => _SftpBrowserState();
}

class _SftpBrowserState extends State<SftpBrowser> {
  SftpClient? sftp;
  SftpTransfer? transfer;
  List<SftpName> entries = [];
  String path = '.', message = '';
  bool busy = false, polling = false, stale = false, prompting = false;
  double? progress;
  Timer? poll;
  int revision = 0;
  final focus = FocusNode();
  bool selecting = false, cut = false, draggingItems = false;
  final exports = <int, _Export>{};
  final owner = base64Url.encode(
    List.generate(16, (_) => math.Random.secure().nextInt(256)),
  );
  late final SftpQueue queue;
  int serial = 0;
  final parcels = <String, SftpParcel>{};
  final history = <(String, SftpName, String, String)>[];
  Directory? readyDrag;
  Timer? spring;
  final otherPane = GlobalKey<_SftpBrowserState>();
  bool split = false;
  final thumbs = <String, Future<Uint8List?>>{};
  bool previews = true;
  Future<void> thumbTail = Future.value();
  final selected = <String, SftpName>{};
  String? anchor, lastClick;
  Timer? clickTimeout;
  Offset? clickPoint;
  PointerDownEvent? itemDown;
  final fileScroll = ScrollController();
  _Marquee? marquee;
  String sourceDir = '';
  final clipboard = <String, SftpName>{};

  final search = TextEditingController();
  final searchFocus = FocusNode();
  final back = <String>[], forward = <String>[], recent = <String>[];
  final pins = <String>{};
  String? home;
  bool grid = false, sidebar = true, showHidden = true, ascending = true;
  _Order order = _Order.name;
  List<SftpName> visible = [];
  Timer? previewTimer;

  void viewChanged(VoidCallback change) {
    setState(change);
    previewTimer?.cancel();
    previewTimer = Timer(const Duration(milliseconds: 300), () {
      if (mounted && widget.active) widget.onChanged();
    });
  }

  void applyFilter() {
    final query = search.text.trim().toLowerCase();
    visible = entries
        .where(
          (e) =>
              (showHidden || !e.filename.startsWith('.')) &&
              (query.isEmpty || e.filename.toLowerCase().contains(query)),
        )
        .toList();
    if (order != _Order.name || !ascending) {
      visible.sort((a, b) {
        if (a.attr.isDirectory != b.attr.isDirectory) {
          return a.attr.isDirectory ? -1 : 1;
        }
        final rank = switch (order) {
          _Order.name => 0,
          _Order.kind => FileKind.of(a).label.compareTo(FileKind.of(b).label),
          _Order.modified => (a.attr.modifyTime ?? -1).compareTo(
            b.attr.modifyTime ?? -1,
          ),
          _Order.size => (a.attr.size ?? -1).compareTo(b.attr.size ?? -1),
        };
        final result = rank == 0 ? _byName(a, b) : rank;
        return ascending ? result : -result;
      });
    }
    if (selected.isNotEmpty || anchor != null) {
      final current = {for (final e in visible) e.filename: e.attr};
      selected.removeWhere(
        (name, e) =>
            current[name] == null || !sameSftpItem(e.attr, current[name]!),
      );
      if (!current.containsKey(anchor)) anchor = null;
    }
  }

  void sortBy(_Order next) => viewChanged(() {
    ascending = order == next
        ? !ascending
        : next == _Order.name || next == _Order.kind;
    order = next;
    applyFilter();
  });

  void toggleHidden() => viewChanged(() {
    showHidden = !showHidden;
    applyFilter();
  });

  // Preserve shortcuts to a directory and its descendants after a local move.
  void relocate(String old, [String? replacement]) {
    bool affected(String dir) => dir == old || dir.startsWith('$old/');
    String remap(String dir) =>
        affected(dir) ? '$replacement${dir.substring(old.length)}' : dir;
    for (final paths in [back, forward, recent]) {
      if (replacement == null) {
        paths.removeWhere(affected);
      } else {
        for (var i = 0; i < paths.length; i++) {
          paths[i] = remap(paths[i]);
        }
      }
    }
    if (replacement == null) {
      pins.removeWhere(affected);
    } else {
      final moved = pins.map(remap).toSet();
      pins
        ..clear()
        ..addAll(moved);
    }
    if (home != null && affected(home!)) {
      home = replacement == null ? null : remap(home!);
    }
  }

  void navigate(String dir, {int step = 0}) {
    if (busy || prompting || dir == path) return;
    focus.requestFocus();
    run(() => load(dir, step: step));
  }

  void recordLocation(String dir, int step) {
    if (path == '.') home = dir;
    if (dir == path) return;
    if (step < 0) {
      back.removeLast();
      forward.add(path);
    } else if (path != '.') {
      if (step > 0) {
        forward.removeLast();
      } else {
        forward.clear();
      }
      back.add(path);
      if (back.length > 100) back.removeAt(0);
    }
    recent.remove(dir);
    recent.insert(0, dir);
    if (recent.length > 10) recent.removeLast();
    if (path != ".") savePins();
    search.clear();
    clearSelection();
  }

  Future<void> goToFolder() async {
    var value = path;
    final result = await prompt(
      () => showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const design.DialogHeading(
            Icons.folder_open_rounded,
            'Go to folder',
          ),
          scrollable: true,
          content: SizedBox(
            width: 420,
            child: TextFormField(
              initialValue: path,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.go,
              decoration: const InputDecoration(labelText: 'Remote path'),
              onChanged: (text) => value = text,
              onFieldSubmitted: (text) => Navigator.pop(context, text),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, value),
              child: const Text('Go'),
            ),
          ],
        ),
      ),
    );
    if (!mounted ||
        result == null ||
        result.isEmpty ||
        result.contains('\x00')) {
      return;
    }
    navigate(
      result.startsWith('/') ? result : '${path == '/' ? '' : path}/$result',
    );
  }

  void clearSelection() {
    lastClick = null;
    selecting = false;
    selected.clear();
    anchor = null;
  }

  void updateEntries(String dir, List<SftpName> items, {int step = 0}) {
    previewTimer?.cancel();
    recordLocation(dir, step);
    path = dir;
    entries = items;
    applyFilter();
  }

  @override
  void initState() {
    super.initState();
    join();
    focus.addListener(syncFileFocus);
    registerDrops(widget.active);
    run(() => load('.'));
  }

  @override
  void didUpdateWidget(SftpBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      if (!widget.active) endBox();
      registerDrops(widget.active);
      syncFileFocus();
      if (widget.active && !prompting) focus.requestFocus();
      revision++;
      schedule(immediate: true);
    }
  }

  @override
  void dispose() {
    registerDrops(false);
    leave();
    spring?.cancel();
    unawaited(cleanDrag(readyDrag));
    exports.clear();
    clickTimeout?.cancel();
    marquee?.scrollTimer?.cancel();
    fileScroll.dispose();
    poll?.cancel();
    transfer?.canceled = true;
    unawaited(sftp?.close().catchError((_) {}));
    previewTimer?.cancel();
    search.dispose();
    searchFocus.dispose();
    focus.removeListener(syncFileFocus);
    focus.dispose();
    super.dispose();
  }

  void schedule({bool immediate = false}) {
    poll?.cancel();
    if (!mounted ||
        !widget.active ||
        prompting ||
        busy ||
        polling ||
        draggingItems ||
        marquee != null ||
        path == '.') {
      return;
    }
    poll = Timer(
      immediate ? Duration.zero : const Duration(seconds: 10),
      refresh,
    );
  }

  // Never disable controls during a periodic check. A navigation or transfer
  // supersedes any outstanding result, even if it ends in the same folder.
  Future<void> refresh() async {
    final generation = revision;
    polling = true;
    try {
      final items = await listing(sftp!, path);
      if (!mounted || generation != revision) return;
      final changed = !sameEntries(items);
      if (changed || stale) {
        setState(() {
          updateEntries(path, items);
          stale = false;
        });
        widget.onChanged();
      }
    } catch (_) {
      if (mounted && generation == revision && !stale) {
        setState(() => stale = true);
      }
    } finally {
      polling = false;
      if (mounted) schedule(immediate: generation != revision);
    }
  }

  bool sameEntries(List<SftpName> items) {
    if (items.length != entries.length) return false;
    for (var i = 0; i < items.length; i++) {
      final a = entries[i], b = items[i];
      if (a.filename != b.filename || !sameSftpItem(a.attr, b.attr)) {
        return false;
      }
    }
    return true;
  }

  Future<List<SftpName>> listing(SftpClient client, String dir) async {
    final items = await client.listdir(dir);
    items.removeWhere(
      (e) =>
          e.filename == '.' || e.filename == '..' || e.filename.contains('/'),
    );
    items.sort((a, b) {
      if (a.attr.isDirectory != b.attr.isDirectory) {
        return a.attr.isDirectory ? -1 : 1;
      }
      return _byName(a, b);
    });
    return items;
  }

  Future<void> load(String dir, {int step = 0}) async {
    final client = sftp ??= await widget.open().timeout(
      const Duration(seconds: 12),
    );
    if (!mounted) {
      await client.close();
      return;
    }
    final full = await client.absolute(dir);
    if (!mounted) return;
    final items = await listing(client, full);
    if (!mounted) return;
    setState(() {
      updateEntries(full, items, step: step);
    });
    widget.onChanged();
  }

  Future<T?> prompt<T>(Future<T?> Function() show) async {
    if (busy || prompting || !mounted || !widget.active) return null;
    poll?.cancel();
    revision++;
    prompting = true;
    try {
      final result = await show();
      return mounted && widget.active ? result : null;
    } finally {
      prompting = false;
      if (mounted) schedule();
    }
  }

  Future<void> createFolder() async {
    final chosen = await prompt(() => folderName());
    if (chosen != null && mounted) await run(() => makeFolder(chosen));
  }

  Future<String?> folderName([String? original]) {
    final rename = original != null;
    final form = GlobalKey<FormState>();
    String name = '';
    return showDialog<String>(
      context: context,
      builder: (context) {
        void submit() {
          if (form.currentState!.validate()) Navigator.pop(context, name);
        }

        return AlertDialog(
          scrollable: true,
          title: design.DialogHeading(
            rename
                ? Icons.drive_file_rename_outline
                : Icons.create_new_folder_outlined,
            rename ? 'Rename' : 'New folder',
          ),
          content: SizedBox(
            width: 360,
            child: Form(
              key: form,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 16),
                  TextFormField(
                    initialValue: original,
                    autofocus: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      labelText: rename ? 'New name' : 'Folder name',
                      errorMaxLines: 3,
                    ),
                    onFieldSubmitted: (_) => submit(),
                    validator: (value) {
                      name = value?.trim() ?? '';
                      if (rename) {
                        if (!validRemoteName(name)) {
                          return 'Enter one name without a path.';
                        }
                        if (original == name) return 'Enter a different name.';
                      } else if (name.isEmpty) {
                        return 'Enter a folder name.';
                      } else if (name.contains('/') ||
                          !validRelativeName(name)) {
                        return 'Use one valid folder name without a path or leading dot.';
                      }
                      if (entries.any((item) => item.filename == name)) {
                        return 'That name is already in use.';
                      }
                      return null;
                    },
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: submit,
              child: Text(rename ? 'Rename' : 'Create'),
            ),
          ],
        );
      },
    );
  }

  Future<void> makeFolder(String chosen) async {
    try {
      await sftp!.mkdir(childPath(path, chosen));
    } on SftpStatusError catch (error) {
      throw Problem(
        error.code == SftpStatusCode.permissionDenied
            ? 'You don’t have permission to create a folder here.'
            : 'Could not create the folder. Check the name and permissions.',
      );
    }
    if (!mounted) return;
    try {
      await load(path);
      message = 'Created “$chosen”.';
    } catch (_) {
      throw const Problem('Folder created. Refresh to see the latest files.');
    }
  }

  Future<void> run(Future<void> Function() task) async {
    if (busy) return;
    poll?.cancel();
    revision++;
    setState(() {
      busy = true;
      stale = false;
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
        schedule();
      }
    }
  }

  SftpTransfer start({bool indeterminate = false}) {
    final timer = Stopwatch()..start();
    setState(() {
      progress = indeterminate ? null : 0;
    });
    return transfer = SftpTransfer(sftp!, (n, total) {
      if (mounted &&
          ((!indeterminate && n == total) || timer.elapsedMilliseconds >= 80)) {
        timer.reset();
        setState(() => progress = total == 0 ? 1 : (n / total).clamp(0, 1));
      }
    });
  }

  Future<void> upload() async {
    final dest = path;
    final paths = await prompt(() => choosePeerFiles());
    if (paths == null || paths.isEmpty) return;
    if (!mounted) {
      await discardImports(paths);
      return;
    }
    final results = <Future<bool>>[];
    for (final file in paths) {
      results.add(
        enqueue('Upload', localName(file), (task) async {
          if (await task.client.absolute(dest) != dest) {
            throw const Problem('Destination changed.');
          }
          await task.upload(File(file), dest);
        }, retryable: !stagedFiles).result.future,
      );
    }
    await Future.wait(results);
    await discardImports(paths);
  }

  Future<void> downloadItems(List<SftpName> items) async {
    final from = path;
    final dest = stagedFiles ? null : await prompt(peerDestination);
    if (!mounted || (!stagedFiles && dest == null)) return;
    for (final item in items) {
      enqueue('Download', item.filename, (task) async {
        final dir = dest == null
            ? await Directory.systemTemp.createTemp('sftp-')
            : Directory(dest);
        try {
          await task.downloadItem(from, item, dir);
          if (mounted && (stagedFiles || items.length == 1)) {
            await finishDownload(childPath(dir.path, item.filename));
          }
        } finally {
          if (dest == null) await dir.delete(recursive: true);
        }
      });
    }
  }

  bool selectable(SftpName e) =>
      (e.attr.isFile || e.attr.isDirectory) && validRemoteName(e.filename);

  void selectAll({bool clear = false}) => setState(() {
    lastClick = null;
    if (stagedFiles) selecting = true;
    anchor = null;
    selected.clear();
    if (!clear) {
      for (final item in visible.where(selectable)) {
        selected[item.filename] = item;
      }
    }
  });

  Future<void> menu(SftpName? item, Offset? position) async {
    if (busy ||
        prompting ||
        path == '.' ||
        (item != null && !selectable(item))) {
      return;
    }
    final group = item != null && selected.containsKey(item.filename);
    final items = group ? selected.values.toList() : [?item];
    final action = await prompt(
      () => fileMenu(
        context,
        position,
        items.length > 1 ? '${items.length} selected' : item?.filename ?? path,
        [
          if (item != null) ...[
            if (!group) FileAction.select,
            if (items.length == 1 && item.attr.isFile) ...[
              FileAction.preview,
              FileAction.edit,
            ],
            if (items.length == 1) FileAction.rename,
            FileAction.copy,
            FileAction.cut,
          ] else
            FileAction.create,
          if (clipboard.isNotEmpty || incoming != null) ...[
            if (items.length == 1 && item!.attr.isDirectory) FileAction.into,
            if (incoming != null || !cut || sourceDir != path) FileAction.paste,
          ],
          if (item != null) ...[
            FileAction.delete,
            FileAction.download,
            if (pcDesktop) FileAction.export,
            FileAction.duplicate,
            if (items.length == 1) FileAction.info,
          ],
        ],
      ),
    );
    if (action != null && mounted) await perform(action, items);
  }

  Future<void> perform(FileAction action, List<SftpName> items) async {
    if (busy || prompting || !widget.active) return;
    switch (action) {
      case FileAction.preview:
      case FileAction.edit:
        await preview(items.single, edit: action == FileAction.edit);
      case FileAction.info:
        await info(items.single);
      case FileAction.duplicate:
        await change(items, 'Duplicated', (task, e) async {
          await task.pasteItem(path, e, path, cut: false);
        });
      case FileAction.export:
        await prepareDrag(items);
      case FileAction.download:
        await downloadItems(items);
      case FileAction.create:
        await createFolder();
      case FileAction.select:
        toggle(items.single, explicit: true);
      case FileAction.copy:
      case FileAction.cut:
        publish({
          'offer': action == FileAction.copy
              ? offer(_Selection(path, items))
              : null,
        });
        setState(() {
          clipboard
            ..clear()
            ..addEntries(items.map((e) => MapEntry(e.filename, e)));
          sourceDir = path;
          cut = action == FileAction.cut;
          message = '';
          clearSelection();
        });
      case FileAction.rename:
        final item = items.single;
        final name = await prompt(() => folderName(item.filename));
        if (name == null || !mounted) return;
        await change(items, 'Renamed', (task, entry) async {
          await task.renameItem(path, entry, name);
          rememberMove(path, entry, path, name);
          if (entry.attr.isDirectory) {
            relocate(
              remoteChild(path, entry.filename),
              remoteChild(path, name),
            );
          }
          forget(entry);
        });
      case FileAction.delete:
        final confirm = await prompt(
          () => confirmFileDelete(
            context,
            path,
            items.map((e) => e.filename).toList(),
          ),
        );
        if (confirm != true || !mounted) return;
        await change(items, 'Deleted', (task, entry) async {
          await task.deleteItem(path, entry);
          if (entry.attr.isDirectory) {
            relocate(remoteChild(path, entry.filename));
          }
          forget(entry);
        });
      case FileAction.paste:
      case FileAction.into:
        final folder = action == FileAction.into ? items.single : null;
        final dest = folder == null ? path : remoteChild(path, folder.filename);
        final other = incoming;
        if (other != null) return importOffer(other, dest);
        if (clipboard.isEmpty) return;
        final sources = clipboard.values.toList();
        await change(sources, cut ? 'Moved' : 'Copied', (task, entry) async {
          if (entry == sources.first) {
            if (folder != null &&
                !(await sftp!.stat(dest, followLink: false)).isDirectory) {
              throw const Problem(
                'Destination changed. Refresh and try again.',
              );
            }
            if ((dest != path && await sftp!.absolute(dest) != dest) ||
                (sourceDir != path &&
                    await sftp!.absolute(sourceDir) != sourceDir)) {
              throw const Problem('Folder changed. Refresh and select again.');
            }
            task.validatePaste(sourceDir, sources, dest, cut: cut);
          }
          final result = await task.pasteItem(sourceDir, entry, dest, cut: cut);
          if (cut) {
            rememberMove(sourceDir, entry, dest, result);
            if (entry.attr.isDirectory) {
              relocate(
                remoteChild(sourceDir, entry.filename),
                remoteChild(dest, result),
              );
            }
            clipboard.remove(entry.filename);
          }
          if (result != entry.filename && sources.length == 1) {
            message = 'Copied as “$result”.';
          }
        });
    }
  }

  void forget(SftpName entry) {
    final old = remoteChild(path, entry.filename);
    if (sourceDir == path) {
      clipboard.remove(entry.filename);
    }
    if (sourceDir == old || sourceDir.startsWith('$old/')) clipboard.clear();
  }

  Future<void> change(
    List<SftpName> items,
    String verb,
    Future<void> Function(SftpTransfer, SftpName) operation,
  ) => run(() async {
    final task = start(indeterminate: true);
    int completed = 0;
    try {
      if (await sftp!.absolute(path) != path) {
        throw const Problem('Folder changed. Refresh and select again.');
      }
      for (final entry in items) {
        task.check();
        await operation(task, entry);
        completed++;
        selected.remove(entry.filename);
      }
      clearSelection();
      if (message.isEmpty) {
        message = '$verb $completed ${completed == 1 ? 'item' : 'items'}.';
      }
    } catch (error) {
      final reason = error is Problem
          ? error.message
          : 'Check permissions and refresh.';
      final count = completed > 0
          ? '$completed of ${items.length} complete. '
          : '';
      throw Problem('$count$reason Stopped at “${items[completed].filename}”.');
    } finally {
      if (mounted) {
        try {
          await load(path);
        } catch (_) {
          stale = true;
        }
      }
    }
  });

  KeyEventResult onKey(FocusNode node, KeyEvent event) {
    if (!widget.active ||
        busy ||
        prompting ||
        marquee != null ||
        draggingItems ||
        event is! KeyDownEvent ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    return dispatchKey(
      event.logicalKey,
      HardwareKeyboard.instance.isMetaPressed ||
          HardwareKeyboard.instance.isControlPressed,
      HardwareKeyboard.instance.isShiftPressed,
    );
  }

  KeyEventResult dispatchKey(LogicalKeyboardKey key, bool command, bool shift) {
    if (searchFocus.hasFocus) {
      if (key != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
      search.clear();
      viewChanged(applyFilter);
      focus.requestFocus();
      return KeyEventResult.handled;
    }
    if (command &&
        (key == LogicalKeyboardKey.digit1 ||
            key == LogicalKeyboardKey.digit2)) {
      viewChanged(() => grid = key == LogicalKeyboardKey.digit1);
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.period && shift) {
      toggleHidden();
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyF) {
      searchFocus.requestFocus();
      search.selection = TextSelection(
        baseOffset: 0,
        extentOffset: search.text.length,
      );
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyG && shift) {
      goToFolder();
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyR) {
      run(() => load(path));
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.arrowUp && path != '/') {
      navigate('$path/..');
      return KeyEventResult.handled;
    }
    final items = selected.values.toList();
    if (command && key == LogicalKeyboardKey.keyN && shift) {
      createFolder();
    } else if (command &&
        key == LogicalKeyboardKey.keyZ &&
        history.isNotEmpty) {
      undoMove();
    } else if (command && key == LogicalKeyboardKey.keyD && items.isNotEmpty) {
      perform(FileAction.duplicate, items);
    } else if (command && key == LogicalKeyboardKey.keyI && items.length == 1) {
      info(items.single);
    } else if (!command &&
        key == LogicalKeyboardKey.space &&
        items.length == 1) {
      if (items.single.attr.isFile) {
        preview(items.single);
      } else {
        info(items.single);
      }
    } else if (Platform.isMacOS &&
        !command &&
        key == LogicalKeyboardKey.enter &&
        items.length == 1) {
      perform(FileAction.rename, items);
    } else if (command && key == LogicalKeyboardKey.keyA) {
      selectAll();
    } else if (command &&
        key == LogicalKeyboardKey.keyV &&
        (clipboard.isNotEmpty || incoming != null)) {
      perform(FileAction.paste, []);
    } else if (key == LogicalKeyboardKey.escape &&
        (selecting ||
            items.isNotEmpty ||
            clipboard.isNotEmpty ||
            incoming != null)) {
      setState(selecting || items.isNotEmpty ? clearSelection : clearCopied);
    } else if (items.length == 1 &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            (command && key == LogicalKeyboardKey.arrowDown))) {
      openItem(items.single);
    } else if (items.isNotEmpty &&
        command &&
        (key == LogicalKeyboardKey.keyC || key == LogicalKeyboardKey.keyX)) {
      perform(
        key == LogicalKeyboardKey.keyC ? FileAction.copy : FileAction.cut,
        items,
      );
    } else if (items.length == 1 && key == LogicalKeyboardKey.f2) {
      perform(FileAction.rename, items);
    } else if (items.isNotEmpty &&
        (key == LogicalKeyboardKey.delete ||
            (command && key == LogicalKeyboardKey.backspace))) {
      perform(FileAction.delete, items);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget selectionBar() {
    final items = selected.values.toList();
    final all =
        items.isNotEmpty && visible.where(selectable).length == items.length;
    return ColoredBox(
      color: design.raised,
      child: Row(
        children: [
          IconButton(
            tooltip: all ? 'Deselect all' : 'Select all',
            onPressed: () => selectAll(clear: all),
            icon: Icon(all ? Icons.deselect : Icons.select_all),
          ),
          Expanded(
            child: Text(
              '${items.length} selected',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          for (final action in [
            if (items.length == 1) FileAction.rename,
            FileAction.copy,
            FileAction.cut,
            FileAction.delete,
          ])
            IconButton(
              tooltip: action.label,
              onPressed: items.isEmpty ? null : () => perform(action, items),
              icon: Icon(action.icon),
              color: action == FileAction.delete
                  ? Theme.of(context).colorScheme.error
                  : null,
            ),
        ],
      ),
    );
  }

  Widget clipboardBar() => ColoredBox(
    color: design.raised,
    child: Row(
      children: [
        const SizedBox(width: 14),
        Icon(
          cut ? Icons.content_cut_rounded : Icons.copy_rounded,
          size: 18,
          color: design.iris,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            '${clipboard.length} to ${cut ? 'move' : 'copy'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        TextButton.icon(
          icon: const Icon(Icons.content_paste_rounded, size: 18),
          label: const Text('Paste'),
          onPressed: cut && sourceDir == path
              ? null
              : () => perform(FileAction.paste, []),
        ),
        IconButton(
          tooltip: 'Clear clipboard',
          onPressed: () => setState(clearCopied),
          icon: const Icon(Icons.close_rounded),
        ),
      ],
    ),
  );

  void openItem(SftpName e) {
    lastClick = null;
    if (e.attr.isDirectory) {
      navigate(remoteChild(path, e.filename));
    } else {
      downloadItems([e]);
    }
  }

  void togglePane() {
    if (widget.closePane != null) {
      widget.closePane!();
      return;
    }
    if (split &&
        (otherPane.currentState?.queue.jobs.any((job) => !job.finished) ??
            false)) {
      showTransfers();
      return;
    }
    viewChanged(() => split = !split);
    if (!split) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) {
          registerDrops(true);
          focus.requestFocus();
        }
      });
    }
  }

  void syncFileFocus() {
    if (!mounted || !Platform.isMacOS) return;
    unawaited(
      _busCall('focus', {
        'owner': owner,
        'focused': widget.active && focus.hasPrimaryFocus,
      }),
    );
  }

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: MouseRegion(
          onEnter: (_) {
            if (widget.active && _receiver != this) registerDrops(true);
          },
          child: Focus(
            focusNode: focus,
            autofocus: widget.active && widget.closePane == null,
            onKeyEvent: onKey,
            child: LayoutBuilder(builder: (_, bounds) => finder(bounds)),
          ),
        ),
      ),
      if (split) ...[
        const VerticalDivider(width: 1),
        Expanded(
          child: SftpBrowser(
            key: otherPane,
            open: widget.open,
            active: widget.active,
            label: widget.label,
            profile: widget.profile,
            closePane: togglePane,
            onChanged: widget.onChanged,
          ),
        ),
      ],
    ],
  );
}
