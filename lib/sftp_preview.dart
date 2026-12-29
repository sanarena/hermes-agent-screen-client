part of 'sftp_browser.dart';

extension _Quick on _SftpBrowserState {
  Future<void> preview(SftpName item, {bool edit = false}) async {
    final files = visible.where((e) => e.attr.isFile && selectable(e)).toList();
    final index = files.indexWhere((e) => e.filename == item.filename);
    if (index < 0) return;
    await prompt(
      () => showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => _Preview(files, index, path, widget.open, edit, (e) {
          if (mounted) viewChanged(() => selectOnly(e));
        }),
      ),
    );
    if (mounted) {
      focus.requestFocus();
      schedule(immediate: true);
    }
  }
}

class _Preview extends StatefulWidget {
  final List<SftpName> files;
  final int start;
  final String dir;
  final Future<SftpClient> Function() open;
  final bool edit;
  final ValueChanged<SftpName> select;
  const _Preview(
    this.files,
    this.start,
    this.dir,
    this.open,
    this.edit,
    this.select,
  );
  @override
  State<_Preview> createState() => _PreviewState();
}

_PreviewState? _currentPreview;

class _PreviewState extends State<_Preview> {
  final text = TextEditingController();
  final focus = FocusNode();
  late int index;
  SftpName get item => widget.files[index];
  FileKind get kind => FileKind.of(item);
  bool get media =>
      [FileKind.pdf, FileKind.audio, FileKind.video].contains(kind);
  RemoteDocument? document;
  Uint8List? image;
  String? error, note;
  bool loading = true,
      editing = false,
      saving = false,
      dirty = false,
      checking = false;
  bool get locked => saving || loading;
  Directory? scratch;
  File? external;
  Timer? watcher;
  Uint8List? pending;
  FileStat? watchedStat;
  SftpClient? client;
  @override
  void initState() {
    super.initState();
    _currentPreview = this;
    index = widget.start;
    load(edit: widget.edit);
  }

  @override
  void dispose() {
    if (_currentPreview == this) _currentPreview = null;
    watcher?.cancel();
    focus.dispose();
    text.dispose();
    unawaited(client?.close().catchError((_) {}));
    unawaited(clean());
    super.dispose();
  }

  Future<void> clean() async {
    try {
      await scratch?.delete(recursive: true);
    } catch (_) {}
    scratch = null;
  }

  String reason(Object e) => e is Problem
      ? e.message
      : 'Could not access this file. Check permissions and the connection.';
  Future<void> load({bool edit = false, bool reload = false}) async {
    setState(() {
      loading = true;
      editing = false;
      image = null;
      document = null;
      note = error = null;
      dirty = false;
    });
    try {
      final channel = client ?? await widget.open();
      if (!mounted) {
        await channel.close();
        return;
      }
      client = channel;
      final path = remoteChild(widget.dir, item.filename);
      final attrs = reload
          ? await channel.stat(path, followLink: false)
          : item.attr;
      if (!edit && media) return;
      final picture = !edit && kind == FileKind.image;
      final bytes = await readDocument(
        channel,
        path,
        attrs,
        picture ? 24 * 1024 * 1024 : editLimit,
      );
      if (!mounted) return;
      if (picture) {
        image = bytes;
      } else {
        text.text = plainText(bytes);
        document = RemoteDocument(
          channel,
          widget.dir,
          item.filename,
          attrs,
          bytes,
        );
        editing = edit;
      }
    } catch (e) {
      error = reason(e);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> move(int delta) async {
    if (editing ||
        locked ||
        index + delta < 0 ||
        index + delta >= widget.files.length) {
      return;
    }
    await clean();
    if (!mounted) return;
    index += delta;
    widget.select(item);
    await load();
  }

  Future<void> openMedia() async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await clean();
      final dir = await Directory.systemTemp.createTemp('screenrobin-preview-');
      scratch = dir;
      final name = item.filename;
      final ext = name.split('.').last.toLowerCase();
      if (item.attr.size == null || item.attr.size! > 256 * 1024 * 1024) {
        throw const Problem('Download files over 256 MB to view them.');
      }
      final task = SftpTransfer(client!, (_, _) {});
      await task.downloadItem(widget.dir, item, dir, asName: 'Preview.$ext');
      if (!mounted) return;
      final local = childPath(dir.path, 'Preview.$ext');
      if (pcDesktop) {
        final process = await Process.start(
          Platform.isWindows ? 'explorer.exe' : 'xdg-open',
          [local],
          mode: ProcessStartMode.detached,
        );
        if (process.pid <= 0) throw const Problem('No viewer available.');
        note = 'Keep this window open while viewing.';
      } else {
        await fileBridge.invokeMethod<void>('quickLook', local);
      }
    } catch (e) {
      if (mounted) error = reason(e);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> externalEdit() async {
    if (locked || dirty || document == null) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await clean();
      final folder = await Directory.systemTemp.createTemp('screenrobin-edit-');
      scratch = folder;
      final orig = item.filename;
      final name = validRelativeName(orig) ? orig : 'Document.txt';
      final file = File(childPath(folder.path, name));
      await file.writeAsBytes(document!.original, flush: true);
      if (Platform.isMacOS) {
        if (await fileBridge.invokeMethod<bool>('editText', file.path) !=
            true) {
          await clean();
          return;
        }
      } else {
        final app = await FileSelectorPlatform.instance.openFile(
          confirmButtonText: 'Choose text editor',
        );
        if (app == null) {
          await clean();
          return;
        }
        await Process.start(app.path, [
          file.path,
        ], mode: ProcessStartMode.detached);
      }
      if (!mounted) return;
      external = file;
      editing = true;
      note = 'Watching for saves. Close the editor before clicking Done.';
      watcher = Timer.periodic(
        const Duration(milliseconds: 800),
        (_) => checkEditor(),
      );
    } catch (e) {
      error = 'Unable to open the editor. Use the built-in editor.';
      await clean();
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<Uint8List> editorBytes() async {
    final file = external!;
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() > editLimit) {
      throw const Problem('Edited file is missing or larger than 2 MB.');
    }
    final bytes = await file.readAsBytes();
    plainText(bytes);
    return bytes;
  }

  Future<void> checkEditor() async {
    if (checking || locked || error != null) return;
    checking = true;
    try {
      final stat = await external!.stat();
      if (pending == null &&
          watchedStat?.size == stat.size &&
          watchedStat?.modified == stat.modified &&
          watchedStat?.changed == stat.changed) {
        return;
      }
      final bytes = await editorBytes();
      if (!mounted) return;
      watchedStat = stat;
      if (listEquals(bytes, document!.original)) {
        pending = null;
        return;
      }
      if (!listEquals(bytes, pending)) {
        pending = bytes;
        return;
      }
      pending = null;
      await save(data: bytes);
    } catch (e) {
      if (mounted) setState(() => error = reason(e));
    } finally {
      checking = false;
    }
  }

  Future<bool> save({Uint8List? data, bool copy = false}) async {
    if (locked || document == null) return false;
    setState(() {
      saving = true;
      note = error = null;
    });
    try {
      final doc = document!;
      final bom =
          doc.original.length >= 3 &&
          doc.original[0] == 239 &&
          doc.original[1] == 187 &&
          doc.original[2] == 191;
      final bytes =
          data ??
          (external != null
              ? await editorBytes()
              : utf8.encode('${bom ? '\ufeff' : ''}${text.text}'));
      if (!copy && listEquals(bytes, doc.original)) {
        dirty = false;
        return true;
      }
      final result = await doc.save(bytes, copy: copy);
      if (!mounted) return false;
      if (external != null) text.text = plainText(bytes);
      dirty = false;
      note = copy ? 'Saved ${_basename(result)}' : 'Saved to server';
      if (copy) {
        watcher?.cancel();
        external = null;
        editing = false;
        document = null;
      }
      return true;
    } catch (e) {
      dirty = true;
      error = reason(e);
      return false;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<bool> discard() async {
    if (!dirty && external == null) return true;
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Discard local changes?'),
            content: const Text('Unsaved edits will be lost.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Keep editing'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Discard'),
              ),
            ],
          ),
        ) ==
        true;
  }

  Future<void> close() async {
    if (locked || checking) return;
    if (external != null && error == null) {
      if (!await save()) return;
    } else if (!await discard()) {
      return;
    }
    if (mounted) Navigator.pop(context);
  }

  KeyEventResult key(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.escape ||
        (!editing && k == LogicalKeyboardKey.space)) {
      close();
    } else if (editing &&
        k == LogicalKeyboardKey.keyS &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      save();
    } else if (!editing &&
        (k == LogicalKeyboardKey.arrowRight ||
            k == LogicalKeyboardKey.arrowDown)) {
      move(1);
    } else if (!editing &&
        (k == LogicalKeyboardKey.arrowLeft ||
            k == LogicalKeyboardKey.arrowUp)) {
      move(-1);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget content() {
    if (loading) return const Center(child: CircularProgressIndicator());
    if (image != null) {
      return InteractiveViewer(
        maxScale: 8,
        child: Image.memory(
          image!,
          fit: BoxFit.contain,
          cacheWidth: 2048,
          errorBuilder: (_, _, _) =>
              const Center(child: Text('Unsupported image.')),
        ),
      );
    }
    if (document == null && media) {
      return Center(
        child: FilledButton.icon(
          onPressed: saving ? null : openMedia,
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('Open preview'),
        ),
      );
    }
    if (document == null && note == null) {
      return Center(child: FileGlyph(kind, 80));
    }
    return TextField(
      controller: text,
      autofocus: editing,
      expands: true,
      textAlignVertical: TextAlignVertical.top,
      maxLines: null,
      minLines: null,
      readOnly: !editing || external != null || saving,
      keyboardType: TextInputType.multiline,
      autocorrect: false,
      enableSuggestions: false,
      smartQuotesType: SmartQuotesType.disabled,
      smartDashesType: SmartDashesType.disabled,
      style: const TextStyle(
        fontFamily: 'monospace',
        fontSize: 14,
        height: 1.55,
      ),
      decoration: const InputDecoration(
        border: InputBorder.none,
        contentPadding: EdgeInsets.all(14),
      ),
      onChanged: (_) {
        if (!dirty || note != null) {
          setState(() {
            dirty = true;
            note = null;
          });
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) close();
    },
    child: Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 18),
      clipBehavior: Clip.antiAlias,
      child: Focus(
        autofocus: true,
        focusNode: focus,
        onKeyEvent: key,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 920, maxHeight: 750),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Close preview',
                      onPressed: locked ? null : close,
                      icon: const Icon(Icons.close),
                    ),
                    Expanded(
                      child: Text(
                        item.filename,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (!editing) ...[
                      IconButton(
                        tooltip: 'Previous file',
                        onPressed: index > 0 && !locked ? () => move(-1) : null,
                        icon: const Icon(Icons.chevron_left),
                      ),
                      IconButton(
                        tooltip: 'Next file',
                        onPressed: index + 1 < widget.files.length && !locked
                            ? () => move(1)
                            : null,
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ],
                ),
              ),
              if (saving) const LinearProgressIndicator(minHeight: 2),
              Expanded(
                child: ColoredBox(
                  color: _canvas,
                  child: SizedBox.expand(child: content()),
                ),
              ),
              if (note != null || error != null)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    error ?? note!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: _subtle.copyWith(
                      color: error != null ? design.amber : _accent,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(6),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 6,
                  children: [
                    if (!editing) Text(_size(item), style: _subtle),
                    if (document != null) ...[
                      if (!stagedFiles && !dirty && external == null)
                        TextButton(
                          onPressed: locked ? null : externalEdit,
                          child: const Text('Open in editor…'),
                        ),
                      if (!editing)
                        FilledButton.tonal(
                          onPressed: () => setState(() => editing = true),
                          child: const Text('Edit'),
                        ),
                      if (editing && error != null) ...[
                        if (external == null)
                          TextButton(
                            onPressed: locked
                                ? null
                                : () async {
                                    if (await discard() && mounted) {
                                      await load(edit: true, reload: true);
                                    }
                                  },
                            child: const Text('Reload'),
                          ),
                        TextButton(
                          onPressed: locked ? null : () => save(copy: true),
                          child: const Text('Save a copy'),
                        ),
                      ],
                      if (editing && external == null)
                        FilledButton(
                          onPressed: locked || !dirty ? null : () => save(),
                          child: const Text('Save'),
                        ),
                    ],
                    if (editing || document == null)
                      TextButton(
                        onPressed: locked ? null : close,
                        child: const Text('Done'),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
