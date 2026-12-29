part of 'sftp_browser.dart';

const _drops = MethodChannel('dev.hermesscreens/sftp-drag');
_SftpBrowserState? _receiver;

class _Selection {
  final String from;
  final List<SftpName> items;
  const _Selection(this.from, this.items);
}

// Unique across tabs in an engine. A delayed Finder request must never
// resolve against a newer drag from a different SSH connection.
int _nextExport = 0;

class _Export {
  final String from;
  final Map<int, SftpName> remaining;
  final idle = Stopwatch()..start();
  String? failure;

  _Export(_Selection group)
    : from = group.from,
      remaining = Map.of(group.items.asMap());
}

extension _Drag on _SftpBrowserState {
  // Desktop engines may keep multiple SSH tabs mounted. Only the visible
  // file browser owns native drops. A hidden tab cannot unregister its successor.
  void registerDrops(bool enabled) {
    if (!Platform.isMacOS && !pcDesktop) return;
    if (enabled) {
      _receiver = this;
      _drops.setMethodCallHandler(receiveDrop);
    } else if (_receiver == this) {
      _receiver = null;
      _drops.setMethodCallHandler(null);
    } else {
      return;
    }
    unawaited(_drops.invokeMethod<void>('enabled', enabled).catchError((_) {}));
  }

  bool get canDrop =>
      mounted &&
      widget.active &&
      !busy &&
      !prompting &&
      path != '.' &&
      ModalRoute.of(context)?.isCurrent == true;

  Future<Object?> receiveDrop(MethodCall call) async {
    if (call.method == 'exportFailed') {
      if (mounted) {
        viewChanged(
          () => message =
              'Could not save the folder. Check the destination in Finder.',
        );
      }
      return true;
    }
    if (call.method == 'cancelPromise') {
      exports.remove(call.arguments);
      return true;
    }
    if (call.method == 'writePromise') {
      final args = call.arguments as Map;
      final batch = exports[args['id']];
      final item = batch?.remaining.remove(args['index']);
      if (batch == null || item == null) return false;
      batch.idle.reset();
      if (batch.remaining.isEmpty) exports.remove(args['id']);
      final output = File(args['path'] as String);
      // Finder can request all names concurrently, while the transfer
      // progress and cancel button belong to a single operation at a time.
      var ok = false;
      writing = writing.then((_) async {
        if (!mounted || busy || prompting) return;
        await run(() async {
          await start(indeterminate: true).downloadItem(
            batch.from,
            item,
            output.parent,
            asName: output.uri.pathSegments.last,
          );
          message = batch.failure ?? 'Download complete.';
          ok = true;
        });
        if (!ok) batch.failure = message;
      });
      await writing;
      return ok;
    }
    if (!canDrop || _receiver != this) return false;
    if (call.method != 'drop') return false;
    final paths = List<String>.from(call.arguments as List);
    if (paths.isEmpty) return false;
    final dest = path;
    final allow = await prompt(
      () => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const design.DialogHeading(
            Icons.file_upload_outlined,
            'Upload to server?',
          ),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(dest, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 12),
                for (final name in paths.take(5))
                  Text(
                    '• ${localName(name)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (paths.length > 5) Text('and ${paths.length - 5} more'),
                const SizedBox(height: 12),
                const Text(
                  'Existing files are never replaced. Folders exclude dotfiles, hidden directories and links.',
                  style: design.caption,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Upload'),
            ),
          ],
        ),
      ),
    );
    if (allow != true || !mounted || !widget.active || path != dest) {
      return false;
    }
    var completed = 0;
    await run(() async {
      final task = start(indeterminate: true);
      try {
        if (await task.client.absolute(dest) != dest) {
          throw const Problem('Destination changed. Refresh and try again.');
        }
        for (final local in paths) {
          await task.uploadDropped(local, dest);
          completed++;
        }
        message = 'Uploaded $completed ${completed == 1 ? 'item' : 'items'}.';
      } catch (error) {
        final reason = error is Problem
            ? error.message
            : 'Check access and existing names.';
        throw Problem('$completed of ${paths.length} uploaded. $reason');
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
    return completed == paths.length;
  }

  Future<void> startFinderDrag(_Selection group) async {
    // A receiver can accept a drag but request only part of the selection.
    // Already queued writes own their snapshots independently.
    exports.removeWhere(
      (_, batch) => batch.idle.elapsed > const Duration(minutes: 10),
    );
    final id = ++_nextExport;
    exports[id] = _Export(group);
    try {
      final accepted = await _drops.invokeMethod<bool>('promise', {
        'id': id,
        'items': [
          for (final item in group.items)
            {'name': item.filename, 'directory': item.attr.isDirectory},
        ],
      });
      if (accepted == true) return;
    } catch (_) {}
    exports.remove(id);
  }

  void dragging(bool value) {
    if (!mounted) return;
    poll?.cancel();
    revision++;
    viewChanged(() => draggingItems = value);
    if (!value) schedule();
  }

  Widget dragSource(SftpName e, Widget child, {_Selection? group}) {
    final checked = selected.containsKey(e.filename);
    final data =
        group ?? _Selection(path, checked ? selected.values.toList() : [e]);
    return Draggable<_Selection>(
      data: data,
      maxSimultaneousDrags: busy ? 0 : 1,
      allowedButtonsFilter: (buttons) => buttons == kPrimaryButton,
      onDragStarted: () {
        lastClick = null;
        if (!stagedFiles && !checked && !selecting) selectOnly(e);
        dragging(true);
        if (Platform.isMacOS && canDrop) unawaited(startFinderDrag(data));
      },
      onDragEnd: (_) => dragging(false),
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          margin: const EdgeInsets.only(left: 12, top: 10),
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 12),
          constraints: const BoxConstraints(maxWidth: 240),
          decoration: BoxDecoration(
            color: const Color(0xff255d9f),
            borderRadius: BorderRadius.circular(10),
            boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 10)],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FileGlyph(FileKind.of(e), 24),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  data.items.length == 1
                      ? e.filename
                      : '${data.items.length} items',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      ),
      child: child,
    );
  }

  Future<void> dropRemote(_Selection data, String? destination) async {
    if (!canDrop || path != data.from) return;
    if (destination == null) {
      final local = await prompt(peerDestination);
      if (local == null || !mounted || !widget.active) return;
      await change(
        data.items,
        'Downloaded',
        (task, e) => task.downloadItem(data.from, e, Directory(local)),
      );
      return;
    }
    final keys = HardwareKeyboard.instance;
    final move = !keys.isAltPressed && !keys.isControlPressed;
    await change(data.items, move ? 'Moved' : 'Copied', (task, e) async {
      if (e == data.items.first) {
        if (await sftp!.absolute(destination) != destination ||
            !(await sftp!.stat(destination, followLink: false)).isDirectory) {
          throw const Problem('Destination changed. Refresh and try again.');
        }
        task.validatePaste(data.from, data.items, destination, cut: move);
      }
      final name = await task.pasteItem(data.from, e, destination, cut: move);
      if (move) {
        if (e.attr.isDirectory) {
          relocate(
            remoteChild(data.from, e.filename),
            remoteChild(destination, name),
          );
        }
        forget(e);
      }
    });
  }

  Widget dropTarget(String? dir, Widget child) => DragTarget<_Selection>(
    onWillAcceptWithDetails: (d) =>
        canDrop &&
        d.data.from == path &&
        dir != path &&
        (dir == null ||
            !d.data.items.any(
              (item) =>
                  item.attr.isDirectory &&
                  remoteChild(path, item.filename) == dir,
            )),
    onAcceptWithDetails: (d) => dropRemote(d.data, dir),
    builder: (_, items, _) => DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9),
        border: items.isEmpty ? null : Border.all(width: 2, color: _accent),
        color: items.isEmpty ? null : const Color(0x28549eff),
      ),
      child: child,
    ),
  );

  Widget dragBar() => ColoredBox(
    color: _chrome,
    child: Row(
      children: [
        if (path != '/')
          Expanded(
            child: dropTarget(
              path.substring(0, path.lastIndexOf('/')).isEmpty
                  ? '/'
                  : path.substring(0, path.lastIndexOf('/')),
              const _DropLabel(
                Icons.drive_folder_upload_outlined,
                'Parent folder',
              ),
            ),
          ),
        if (!stagedFiles)
          Expanded(
            child: dropTarget(
              null,
              const _DropLabel(Icons.download_rounded, 'Download'),
            ),
          ),
        if (stagedFiles && path == '/')
          const Expanded(
            child: _DropLabel(Icons.folder_outlined, 'Drop on a folder'),
          ),
      ],
    ),
  );

  Widget dragHandle(SftpName e, Widget child) {
    if (!selectable(e) || busy) return child;
    if (stagedFiles && selecting && selected.containsKey(e.filename)) {
      return dragSource(
        e,
        const SizedBox.square(
          dimension: 32,
          child: Icon(Icons.drag_indicator_rounded, color: Colors.white),
        ),
      );
    }
    return child;
  }
}

class _DropLabel extends StatelessWidget {
  final IconData icon;
  final String label;
  const _DropLabel(this.icon, this.label);
  @override
  Widget build(BuildContext context) => SizedBox(
    height: 40,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 18, color: _accent),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            label,
            style: const TextStyle(color: _accent, fontWeight: FontWeight.w600),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );
}
