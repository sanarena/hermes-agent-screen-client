part of 'sftp_browser.dart';

const _drops = MethodChannel('dev.hermesscreens/sftp-drag');
_SftpBrowserState? _receiver;

class _Selection {
  final String from;
  final List<SftpName> items;
  final String? source;
  const _Selection(this.from, this.items, [this.source]);
}

// Unique across tabs in an engine. A delayed Finder request must never
// resolve against a newer drag from a different SSH connection.
int _nextExport = 0;

class _Export {
  final String from;
  final Map<int, SftpName> remaining;
  final idle = Stopwatch()..start();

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
      final job = enqueue(
        'Finder',
        item.filename,
        (task) => task.downloadItem(
          batch.from,
          item,
          output.parent,
          asName: output.uri.pathSegments.last,
        ),
        retryable: false,
      );
      return job.result.future;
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
    for (final local in paths) {
      enqueue('Upload', localName(local), (task) async {
        if (await task.client.absolute(dest) != dest) {
          throw const Problem('Destination changed.');
        }
        await task.uploadDropped(local, dest);
      });
    }
    return true;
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
        'owner': owner,
        'items': [
          for (final item in group.items)
            {'name': item.filename, 'directory': item.attr.isDirectory},
        ],
      });
      if (accepted == true) return;
    } catch (_) {}
    exports.remove(id);
  }

  Future<void> cleanDrag(Directory? dir) async {
    if (dir == null) return;
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // The receiving file manager can still have an open handle.
    }
  }

  // GTK and the Windows shell accept real paths. Stage only on an explicit
  // request, so ordinary in-app drags never download the selection.
  Future<void> prepareDrag(List<SftpName> items) async {
    final from = path;
    enqueue('Prepare drag', items.first.filename, (task) async {
      final dir = await Directory.systemTemp.createTemp('screenrobin-drag-');
      try {
        for (final e in items) {
          await task.downloadItem(from, e, dir);
        }
        if (!mounted) {
          await cleanDrag(dir);
          return;
        }
        unawaited(cleanDrag(readyDrag));
        viewChanged(() => readyDrag = dir);
      } catch (_) {
        await cleanDrag(dir);
        rethrow;
      }
    });
  }

  Widget preparedBar(Directory dir) => ColoredBox(
    color: design.raised,
    child: Row(
      children: [
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) async {
              try {
                final paths = await dir
                    .list(followLinks: false)
                    .map((e) => e.path)
                    .toList();
                if (!mounted || readyDrag != dir) return;
                if (await _drops.invokeMethod<bool>('export', paths) != true) {
                  throw const Problem('Drag canceled.');
                }
              } catch (_) {
                if (mounted) {
                  viewChanged(() => message = 'Drag again or choose Download.');
                }
              }
            },
            child: const Row(
              children: [
                SizedBox(width: 10),
                Icon(Icons.drag_indicator, color: _accent),
                SizedBox(width: 6),
                Flexible(
                  child: Text(
                    'Drag to your file manager',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: 'Discard temporary copies',
          icon: const Icon(Icons.close),
          onPressed: () {
            viewChanged(() => readyDrag = null);
            unawaited(cleanDrag(dir));
          },
        ),
      ],
    ),
  );

  void dragging(bool value) {
    if (!mounted) return;
    spring?.cancel();
    poll?.cancel();
    revision++;
    viewChanged(() => draggingItems = value);
    if (!value) schedule();
  }

  Widget dragSource(SftpName e, Widget child, {_Selection? group}) {
    final checked = selected.containsKey(e.filename);
    final data =
        group ??
        _Selection(path, checked ? selected.values.toList() : [e], owner);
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
      onDragCompleted: () => dragging(false),
      onDraggableCanceled: (_, _) => dragging(false),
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
    spring?.cancel();
    if (!canDrop) return;
    if (data.source != owner && destination != null) {
      final source = _browsers[data.source];
      if (source != null) await importOffer(source.offer(data), destination);
      return;
    }
    if (destination == null) {
      final local = await prompt(peerDestination);
      if (local == null || !mounted || !widget.active) return;
      for (final e in data.items) {
        enqueue(
          'Download',
          e.filename,
          (task) => task.downloadItem(data.from, e, Directory(local)),
        );
      }
      return;
    }
    final keys = HardwareKeyboard.instance;
    final move = !keys.isAltPressed && !keys.isControlPressed;
    await change(data.items, move ? 'Moved' : 'Copied', (task, e) async {
      if (e == data.items.first) {
        if (await sftp!.absolute(data.from) != data.from ||
            await sftp!.absolute(destination) != destination ||
            !(await sftp!.stat(destination, followLink: false)).isDirectory) {
          throw const Problem('Destination changed. Refresh and try again.');
        }
        task.validatePaste(data.from, data.items, destination, cut: move);
      }
      final name = await task.pasteItem(data.from, e, destination, cut: move);
      if (move) {
        rememberMove(data.from, e, destination, name);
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

  Widget dropTarget(String? dir, Widget child, {bool background = false}) =>
      DragTarget<_Selection>(
        onWillAcceptWithDetails: (d) {
          if (!canDrop) return false;
          if (d.data.source == owner) {
            if (dir == d.data.from || (dir == path && !background)) {
              return false;
            }
            if (dir != null &&
                d.data.items.any(
                  (e) =>
                      e.attr.isDirectory &&
                      remoteChild(d.data.from, e.filename) == dir,
                )) {
              return false;
            }
          }
          if (dir != null && !background && !stagedFiles && dir != path) {
            spring?.cancel();
            spring = Timer(const Duration(milliseconds: 850), () {
              if (canDrop && _browsers[d.data.source]?.draggingItems == true) {
                navigate(dir);
              }
            });
          }
          return true;
        },
        onLeave: (_) {
          spring?.cancel();
        },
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
