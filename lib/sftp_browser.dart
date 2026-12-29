import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart' as design;
import 'hermes.dart';
import 'peer_desktop.dart';
import 'sftp.dart';
import 'sftp_actions.dart';
import 'sftp_menu.dart';
import 'transfers.dart' show validRelativeName;

class SftpBrowser extends StatefulWidget {
  final Future<SftpClient> Function() open;
  final bool active;
  final VoidCallback onChanged;

  const SftpBrowser({
    super.key,
    required this.open,
    required this.active,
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
  bool selecting = false, cut = false;
  final selected = <String, SftpName>{};
  String? anchor;
  String sourceDir = '';
  final clipboard = <String, SftpName>{};

  void clearSelection() {
    selecting = false;
    selected.clear();
    anchor = null;
  }

  void updateEntries(String dir, List<SftpName> items) {
    if (path != dir) {
      clearSelection();
    } else if (selecting) {
      final current = {for (final e in items) e.filename: e.attr};
      selected.removeWhere(
        (name, e) =>
            current[name] == null || !sameSftpItem(e.attr, current[name]!),
      );
      if (!current.containsKey(anchor)) anchor = null;
    }
    path = dir;
    entries = items;
  }

  @override
  void initState() {
    super.initState();
    run(() => load('.'));
  }

  @override
  void didUpdateWidget(SftpBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      if (widget.active && !prompting) focus.requestFocus();
      revision++;
      schedule(immediate: true);
    }
  }

  @override
  void dispose() {
    poll?.cancel();
    transfer?.canceled = true;
    unawaited(sftp?.close().catchError((_) {}));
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
      final rank = a.filename.toLowerCase().compareTo(b.filename.toLowerCase());
      return rank != 0 ? rank : a.filename.compareTo(b.filename);
    });
    return items;
  }

  Future<void> load(String dir) async {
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
      updateEntries(full, items);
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
    final paths = await choosePeerFiles();
    if (paths == null || paths.isEmpty) return;
    try {
      if (!mounted) return;
      final task = start();
      for (final file in paths) {
        task.check();
        await task.upload(File(file), path);
      }
    } finally {
      await discardImports(paths);
      if (mounted) await load(path);
    }
    message = 'Upload complete.';
  }

  Future<void> download(String name) async {
    final folder = stagedFiles
        ? await Directory.systemTemp.createTemp('sftp-')
        : null;
    try {
      final destination = folder?.path ?? await peerDestination();
      if (!mounted || destination == null) return;
      final file = await start().download(path, name, Directory(destination));
      if (!mounted) return;
      await finishDownload(file.path);
    } finally {
      await folder?.delete(recursive: true);
    }
  }

  bool selectable(SftpName e) =>
      (e.attr.isFile || e.attr.isDirectory) && validRemoteName(e.filename);

  void toggle(SftpName e) => setState(() {
    focus.requestFocus();
    selecting = true;
    final start = entries.indexWhere((v) => v.filename == anchor);
    if (start >= 0 && HardwareKeyboard.instance.isShiftPressed) {
      final end = entries.indexOf(e);
      final range = start < end
          ? entries.getRange(start, end + 1)
          : entries.getRange(end, start + 1);
      for (final item in range.where(selectable)) {
        selected[item.filename] = item;
      }
    } else {
      anchor = e.filename;
      if (selected.remove(e.filename) == null) selected[e.filename] = e;
    }
  });

  void selectAll({bool clear = false}) => setState(() {
    selecting = true;
    anchor = null;
    selected.clear();
    if (!clear) {
      for (final item in entries.where(selectable)) {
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
            if (items.length == 1) FileAction.rename,
            FileAction.copy,
            FileAction.cut,
          ] else
            FileAction.create,
          if (clipboard.isNotEmpty) ...[
            if (items.length == 1 && item!.attr.isDirectory) FileAction.into,
            if (!cut || sourceDir != path) FileAction.paste,
          ],
          if (item != null) FileAction.delete,
        ],
      ),
    );
    if (action != null && mounted) await perform(action, items);
  }

  Future<void> perform(FileAction action, List<SftpName> items) async {
    if (busy || prompting || !widget.active) return;
    switch (action) {
      case FileAction.create:
        await createFolder();
      case FileAction.select:
        toggle(items.single);
      case FileAction.copy:
      case FileAction.cut:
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
          forget(entry);
        });
      case FileAction.paste:
      case FileAction.into:
        if (clipboard.isEmpty) return;
        final folder = action == FileAction.into ? items.single : null;
        final dest = folder == null ? path : remoteChild(path, folder.filename);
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
          if (cut) clipboard.remove(entry.filename);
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
        event is! KeyDownEvent ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final command =
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed;
    final items = selected.values.toList();
    if (command && key == LogicalKeyboardKey.keyA) {
      selectAll();
    } else if (command &&
        key == LogicalKeyboardKey.keyV &&
        clipboard.isNotEmpty) {
      perform(FileAction.paste, []);
    } else if (key == LogicalKeyboardKey.escape &&
        (selecting || clipboard.isNotEmpty)) {
      setState(selecting ? clearSelection : clipboard.clear);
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
        items.isNotEmpty && entries.where(selectable).length == items.length;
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
          onPressed: () => setState(clipboard.clear),
          icon: const Icon(Icons.close_rounded),
        ),
      ],
    ),
  );

  Widget entryTile(SftpName e) {
    final dir = e.attr.isDirectory, enabled = !busy && selectable(e);
    final checked = selected.containsKey(e.filename);
    final moving =
        cut && sourceDir == path && clipboard.containsKey(e.filename);
    return GestureDetector(
      key: ValueKey(e.filename),
      onSecondaryTapUp: (details) => menu(e, details.globalPosition),
      onLongPress: () => menu(e, null),
      child: ListTile(
        selected: checked,
        selectedTileColor: design.raised,
        leading: selecting
            ? Checkbox(
                value: checked,
                onChanged: enabled ? (_) => toggle(e) : null,
              )
            : Icon(
                dir ? Icons.folder : Icons.insert_drive_file_outlined,
                color: dir ? design.iris : null,
              ),
        title: Text(e.filename, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: e.attr.isFile ? Text('${e.attr.size ?? 0} bytes') : null,
        trailing: Icon(
          !selectable(e)
              ? Icons.block
              : moving
              ? Icons.content_cut_rounded
              : selecting
              ? (dir ? Icons.folder_outlined : Icons.insert_drive_file_outlined)
              : dir
              ? Icons.chevron_right
              : Icons.download_rounded,
        ),
        enabled: enabled,
        onTap: () {
          final keys = HardwareKeyboard.instance;
          if (selecting ||
              keys.isControlPressed ||
              keys.isMetaPressed ||
              keys.isShiftPressed) {
            toggle(e);
          } else {
            run(
              () => dir
                  ? load(remoteChild(path, e.filename))
                  : download(e.filename),
            );
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focus,
    autofocus: widget.active,
    onKeyEvent: onKey,
    child: Column(
      children: [
        Row(
          children: [
            IconButton(
              tooltip: 'Parent folder',
              onPressed: busy || path == '.' || path == '/'
                  ? null
                  : () => run(() => load('$path/..')),
              icon: const Icon(Icons.arrow_upward),
            ),
            Expanded(
              child: Text(path, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            IconButton(
              tooltip: selecting ? 'Done selecting' : 'Select items',
              onPressed: busy || path == '.'
                  ? null
                  : () => setState(() {
                      if (selecting) {
                        clearSelection();
                      } else {
                        selecting = true;
                      }
                    }),
              icon: Icon(
                selecting ? Icons.close_rounded : Icons.checklist_rounded,
              ),
            ),
            IconButton(
              tooltip: 'New folder',
              onPressed: busy || path == '.' ? null : createFolder,
              icon: const Icon(Icons.create_new_folder_outlined),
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
        if (selecting && !busy) selectionBar(),
        if (clipboard.isNotEmpty && !busy && !selecting) clipboardBar(),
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
        if (stale || message.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              stale
                  ? 'Refresh failed. Showing the last listing. Retrying…'
                  : message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onSecondaryTapUp: (d) => menu(null, d.globalPosition),
            onLongPress: () => menu(null, null),
            child: !busy && entries.isEmpty && path != '.'
                ? const Center(child: Text('This folder is empty.'))
                : ListView.builder(
                    key: ValueKey(path),
                    itemCount: entries.length,
                    itemBuilder: (_, i) => entryTile(entries[i]),
                  ),
          ),
        ),
      ],
    ),
  );
}
