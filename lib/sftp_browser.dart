import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import 'design.dart' as design;
import 'hermes.dart';
import 'peer_desktop.dart';
import 'sftp.dart';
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

  @override
  void initState() {
    super.initState();
    run(() => load('.'));
  }

  @override
  void didUpdateWidget(SftpBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      revision++;
      schedule(immediate: true);
    }
  }

  @override
  void dispose() {
    poll?.cancel();
    transfer?.canceled = true;
    unawaited(sftp?.close().catchError((_) {}));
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
          entries = items;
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
      if (a.filename != b.filename ||
          a.attr.mode?.value != b.attr.mode?.value ||
          a.attr.size != b.attr.size ||
          a.attr.modifyTime != b.attr.modifyTime) {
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
      path = full;
      entries = items;
    });
    widget.onChanged();
  }

  Future<void> createFolder() async {
    if (busy || prompting) return;
    poll?.cancel();
    revision++;
    prompting = true;
    try {
      final chosen = await folderName();
      if (!mounted || !widget.active || chosen == null) return;
      await run(() => makeFolder(chosen));
    } finally {
      prompting = false;
      if (mounted) schedule();
    }
  }

  Future<String?> folderName() {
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
          title: const design.DialogHeading(
            Icons.create_new_folder_outlined,
            'New folder',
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
                    autofocus: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.done,
                    decoration: const InputDecoration(
                      labelText: 'Folder name',
                      errorMaxLines: 3,
                    ),
                    onFieldSubmitted: (_) => submit(),
                    validator: (value) {
                      name = value?.trim() ?? '';
                      if (name.isEmpty) return 'Enter a folder name.';
                      if (name.contains('/') || !validRelativeName(name)) {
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
            FilledButton(onPressed: submit, child: const Text('Create')),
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

  @override
  Widget build(BuildContext context) => Column(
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
        child: !busy && entries.isEmpty && path != '.'
            ? const Center(child: Text('This folder is empty.'))
            : ListView.builder(
                key: ValueKey(path),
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
                      () => dir
                          ? load(
                              path == '/'
                                  ? '/${e.filename}'
                                  : '$path/${e.filename}',
                            )
                          : download(e.filename),
                    ),
                  );
                },
              ),
      ),
    ],
  );
}
