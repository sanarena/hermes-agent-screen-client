part of 'sftp_browser.dart';

const _places = FlutterSecureStorage();

extension _Extras on _SftpBrowserState {
  void clearCopied() {
    clipboard.clear();
    publish({'offer': null});
  }

  Future<void> readPins() async {
    try {
      final raw = await _places.read(key: 'sftp-${widget.profile}');
      if (raw == null || !mounted) return;
      final data = jsonDecode(raw) as Map;
      viewChanged(() {
        pins.addAll((data['pins'] as List).cast<String>());
        for (final name in (data['recent'] as List).cast<String>()) {
          if (!recent.contains(name) && recent.length < 10) recent.add(name);
        }
      });
    } catch (_) {}
  }

  Future<void> savePins() async {
    if (widget.profile == null) return;
    try {
      await _places.write(
        key: 'sftp-${widget.profile}',
        value: jsonEncode({'pins': pins.toList(), 'recent': recent}),
      );
    } catch (_) {
      if (mounted) {
        viewChanged(
          () => message = 'Places are available for this session only.',
        );
      }
    }
  }

  void rememberMove(String dir, SftpName old, String newDir, String name) {
    history.add((dir, old, newDir, name));
    if (history.length > 25) history.removeAt(0);
  }

  Future<void> undoMove() => run(() async {
    final (dir, item, from, name) = history.last;
    if (await sftp!.absolute(dir) != dir ||
        await sftp!.absolute(from) != from) {
      throw const Problem('Original folder changed.');
    }
    final current = SftpName(filename: name, longname: name, attr: item.attr);
    final task = start(indeterminate: true);
    if (dir == from) {
      await task.renameItem(from, current, item.filename);
    } else {
      await task.pasteItem(from, current, dir, cut: true);
    }
    if (item.attr.isDirectory) {
      relocate(remoteChild(from, name), remoteChild(dir, item.filename));
    }
    history.removeLast();
    clearSelection();
    await load(path);
    message = 'Restored “${item.filename}”.';
  });

  Future<void> info(SftpName item) async {
    final a = item.attr;
    final mode = (a.mode!.value & 0xfff).toRadixString(8).padLeft(4, '0');
    await prompt(
      () => showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Row(
            children: [
              FileGlyph(FileKind.of(item), 38),
              const SizedBox(width: 12),
              Expanded(child: Text(item.filename)),
            ],
          ),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (label, value) in [
                  ('Path', remoteChild(path, item.filename)),
                  ('Kind', FileKind.of(item).label),
                  if (a.isFile)
                    ('Size', '${_size(item)} (${a.size ?? 'unknown'} bytes)'),
                  ('Modified', _modified(context, item)),
                  ('Owner / group', '${a.userID ?? '—'} / ${a.groupID ?? '—'}'),
                  ('Permissions', mode),
                ]) ...[
                  Text(label, style: _subtle),
                  SelectableText(value),
                  const SizedBox(height: 12),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  Widget thumbnail(SftpName item, FileKind kind, double size) {
    final icon = FileGlyph(kind, size);
    if (!selectable(item) ||
        !previews ||
        kind != FileKind.image ||
        (item.attr.size ?? 0) <= 0 ||
        item.attr.size! > 512 * 1024) {
      return icon;
    }
    final full = remoteChild(path, item.filename);
    final key = '$full\n${item.attr.size}\n${item.attr.modifyTime}';
    final data = thumbs.putIfAbsent(key, () {
      if (thumbs.length >= 32) thumbs.remove(thumbs.keys.first);
      final read = thumbTail.then<Uint8List?>((_) async {
        if (!mounted ||
            !widget.active ||
            !grid ||
            !previews ||
            !thumbs.containsKey(key)) {
          return null;
        }
        try {
          return await readDocument(sftp!, full, item.attr, 512 * 1024);
        } catch (_) {
          return null;
        }
      });
      thumbTail = read.then((v) {
        if (v == null) thumbs.remove(key);
      });
      return read;
    });
    return SizedBox.square(
      dimension: size,
      child: FutureBuilder<Uint8List?>(
        future: data,
        builder: (_, snapshot) {
          if (snapshot.data == null) return icon;
          return ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Image.memory(
              snapshot.data!,
              cacheWidth: 220,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => icon,
            ),
          );
        },
      ),
    );
  }
}
