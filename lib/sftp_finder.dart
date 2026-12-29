part of 'sftp_browser.dart';

const _accent = Color(0xff76baff),
    _canvas = Color(0xff14151d),
    _chrome = Color(0xff1d1f29),
    _hairline = Color(0xff30323e);
const _subtle = TextStyle(fontSize: 12, color: design.muted, letterSpacing: 0);

enum _Order {
  name('Name'),
  modified('Date modified'),
  size('Size'),
  kind('Kind');

  const _Order(this.label);
  final String label;
}

int _byName(SftpName a, SftpName b) {
  final rank = a.filename.toLowerCase().compareTo(b.filename.toLowerCase());
  return rank != 0 ? rank : a.filename.compareTo(b.filename);
}

String _basename(String dir) =>
    dir == '/' ? 'File system' : dir.split('/').last;

String _size(SftpName e) {
  if (!e.attr.isFile || e.attr.size == null) return '—';
  return bytesLabel(e.attr.size!);
}

String bytesLabel(int bytes) {
  var value = bytes.toDouble();
  for (final unit in ['B', 'KB', 'MB', 'GB', 'TB', 'PB']) {
    if (value < 1000 || unit == 'PB') {
      return '${value.toStringAsFixed(unit == 'B' || value >= 100 || value == value.round() ? 0 : 1)} $unit';
    }
    value /= 1000;
  }
  return '—';
}

String _modified(BuildContext context, SftpName item) {
  final time = item.attr.modifyTime;
  if (time == null) return '—';
  final date = DateTime.fromMillisecondsSinceEpoch(time * 1000);
  final loc = MaterialLocalizations.of(context);
  final today = DateTime.now();
  if (DateUtils.isSameDay(date, today)) {
    return 'Today, ${TimeOfDay.fromDateTime(date).format(context)}';
  }
  if (DateUtils.isSameDay(
    date,
    DateTime(today.year, today.month, today.day - 1),
  )) {
    return 'Yesterday, ${TimeOfDay.fromDateTime(date).format(context)}';
  }
  return loc.formatShortDate(date);
}

extension _Finder on _SftpBrowserState {
  Widget finder(BoxConstraints bounds) {
    final wide = bounds.maxWidth >= 940;
    final rail = wide && sidebar;
    final width = bounds.maxWidth - (rail ? 192 : 0);
    final compact = width < 680;
    final short = bounds.maxHeight < 280;
    final tools = path != '.' && !busy;
    final showStatus =
        !short || (bounds.maxHeight >= 195 && (message.isNotEmpty || stale));
    final details = !grid && !compact && !short;
    if (bounds.maxHeight < 126 || bounds.maxWidth < 255) {
      return Align(alignment: Alignment.topCenter, child: searchBox());
    }
    return ColoredBox(
      color: _canvas,
      child: Row(
        children: [
          if (rail) sidePanel(),
          Expanded(
            child: Column(
              children: [
                if (!compact ||
                    bounds.maxHeight >= 225 ||
                    !searchFocus.hasFocus)
                  toolbar(wide, compact, tools, width),
                if (compact &&
                    (bounds.maxHeight >= 225 || searchFocus.hasFocus))
                  compactTools(tools),
                if (readyDrag != null) preparedBar(readyDrag!),
                if (selecting && !busy) selectionBar(),
                if (!busy && !selecting) shareBar(),
                if (busy)
                  Row(
                    children: [
                      Expanded(
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 2,
                        ),
                      ),
                      if (transfer != null)
                        TextButton(
                          onPressed: () => transfer?.canceled = true,
                          child: const Text('Cancel'),
                        ),
                    ],
                  ),
                if (details) headers(width),
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onSecondaryTapUp: (d) => menu(null, d.globalPosition),
                    onLongPress: stagedFiles ? () => menu(null, null) : null,
                    child: dropTarget(
                      path,
                      selectionArea(files(width, compact)),
                      background: true,
                    ),
                  ),
                ),
                if (draggingItems && bounds.maxHeight > 170)
                  dragBar()
                else if (showStatus)
                  statusBar(compact),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget tool(
    String label,
    IconData icon,
    VoidCallback? action, {
    bool active = false,
    double size = 34,
  }) => IconButton(
    tooltip: label,
    onPressed: action,
    style: IconButton.styleFrom(
      minimumSize: Size.square(size),
      fixedSize: Size.square(size),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      foregroundColor: active ? Colors.white : const Color(0xffd9dce6),
      backgroundColor: active ? const Color(0xff444857) : null,
      disabledForegroundColor: const Color(0xff656877),
    ),
    icon: Icon(icon, size: size >= 40 ? 21 : 19),
  );

  Widget searchBox() {
    final edge = OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xff3a3c48)),
    );
    return SizedBox(
      height: 35,
      child: TextField(
        controller: search,
        focusNode: searchFocus,
        autocorrect: false,
        enableSuggestions: false,
        style: const TextStyle(fontSize: 14, color: design.ink),
        textInputAction: TextInputAction.search,
        onTapOutside: (_) => searchFocus.unfocus(),
        onChanged: (_) => viewChanged(applyFilter),
        decoration: InputDecoration(
          isDense: true,
          hintText: 'Search',
          hintStyle: const TextStyle(fontSize: 14, color: design.muted),
          prefixIcon: const Icon(
            Icons.search_rounded,
            size: 19,
            color: design.muted,
          ),
          prefixIconConstraints: const BoxConstraints.tightFor(
            width: 34,
            height: 35,
          ),
          suffixIconConstraints: const BoxConstraints.tightFor(width: 32),
          suffixIcon: search.text.isEmpty
              ? null
              : tool('Clear search', Icons.cancel, () {
                  search.clear();
                  viewChanged(applyFilter);
                }, size: 30),
          fillColor: const Color(0xff15161e),
          filled: true,
          border: edge,
          enabledBorder: edge,
          focusedBorder: edge.copyWith(
            borderSide: const BorderSide(color: _accent, width: 1.4),
          ),
          contentPadding: const EdgeInsets.only(right: 8),
        ),
      ),
    );
  }

  List<Widget> actions(bool ready, {required bool compact}) {
    final size = compact ? 42.0 : 34.0;
    return [
      tool(
        selecting ? 'Done selecting' : 'Select items',
        selecting
            ? Icons.check_circle_rounded
            : Icons.check_circle_outline_rounded,
        ready
            ? () => viewChanged(() {
                if (selecting) {
                  clearSelection();
                } else {
                  selecting = true;
                }
              })
            : null,
        active: selecting,
        size: size,
      ),
      tool(
        'New folder',
        Icons.create_new_folder_outlined,
        ready ? createFolder : null,
        size: size,
      ),
      tool(
        'Upload files',
        Icons.file_upload_outlined,
        ready ? upload : null,
        size: size,
      ),
      tool(
        'Refresh files',
        Icons.refresh_rounded,
        busy ? null : () => run(() => load(path)),
        size: size,
      ),
    ];
  }

  Widget compactTools(bool ready) => ColoredBox(
    color: _chrome,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 6, 7),
      child: Row(
        children: [
          Expanded(child: searchBox()),
          const SizedBox(width: 5),
          ...actions(ready, compact: true),
        ],
      ),
    ),
  );

  Widget toolbar(bool wide, bool compact, bool ready, double width) {
    final navSize = compact ? 40.0 : 32.0;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 12,
        vertical: compact ? 5 : 7,
      ),
      color: _chrome,
      child: Row(
        children: [
          if (wide) ...[
            tool(
              'Toggle sidebar',
              Icons.view_sidebar_outlined,
              () => viewChanged(() => sidebar = !sidebar),
            ),
            const SizedBox(width: 8),
          ],
          if (!compact || back.isNotEmpty)
            tool(
              'Back',
              Icons.chevron_left_rounded,
              ready && back.isNotEmpty
                  ? () => navigate(back.last, step: -1)
                  : null,
              size: navSize,
            ),
          if (!compact || forward.isNotEmpty && width >= 380)
            tool(
              'Forward',
              Icons.chevron_right_rounded,
              ready && forward.isNotEmpty
                  ? () => navigate(forward.last, step: 1)
                  : null,
              size: navSize,
            ),
          tool(
            'Parent folder',
            Icons.arrow_upward_rounded,
            ready && path != '/' ? () => navigate('$path/..') : null,
            size: navSize,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Tooltip(
              message: 'Go to folder',
              child: InkWell(
                onTap: ready ? goToFolder : null,
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                  height: 36,
                  child: Row(
                    children: [
                      if (!compact || width > 380) ...[
                        const FileGlyph(FileKind.folder, 25),
                        const SizedBox(width: 8),
                      ],
                      Flexible(
                        child: Text(
                          path == '.' ? 'SFTP' : _basename(path),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: compact ? 18 : 16,
                            letterSpacing: -.35,
                            fontWeight: FontWeight.w600,
                            color: design.ink,
                          ),
                        ),
                      ),
                      const SizedBox(width: 3),
                      const Icon(
                        Icons.expand_more_rounded,
                        color: design.muted,
                        size: 15,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (!compact) ...[
            if (wide && width >= 800)
              tool(
                pins.contains(path) ? 'Unpin folder' : 'Pin folder',
                pins.contains(path)
                    ? Icons.star_rounded
                    : Icons.star_border_rounded,
                ready ? togglePin : null,
              ),
            ...actions(ready, compact: false),
            Container(
              width: 1,
              height: 19,
              color: const Color(0xff41434f),
              margin: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ],
          DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xff14161e),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  tool(
                    'List view',
                    Icons.view_list_rounded,
                    () => viewChanged(() => grid = false),
                    active: !grid,
                    size: compact ? 36 : 31,
                  ),
                  tool(
                    'Icon view',
                    Icons.grid_view_rounded,
                    () => viewChanged(() => grid = true),
                    active: grid,
                    size: compact ? 36 : 31,
                  ),
                ],
              ),
            ),
          ),
          if (width >= 360) transferButton(),
          moreMenu(ready, compact, width),
          if (!compact) ...[
            const SizedBox(width: 6),
            SizedBox(width: width > 950 ? 200 : 144, child: searchBox()),
          ],
        ],
      ),
    );
  }

  void togglePin() => viewChanged(() {
    if (!pins.remove(path)) pins.add(path);
    savePins();
  });

  Widget moreMenu(
    bool ready,
    bool compact,
    double width,
  ) => PopupMenuButton<Object>(
    tooltip: 'View options',
    enabled: ready,
    padding: EdgeInsets.zero,
    iconSize: 21,
    icon: const Icon(Icons.more_horiz_rounded),
    onSelected: (value) {
      if (value is _Order) {
        sortBy(value);
        return;
      }
      if (value is String) {
        navigate(value);
        return;
      }
      if (value == Icons.swap_vert_rounded) showTransfers();
      if (value == Icons.vertical_split) togglePane();
      if (value == Icons.undo) undoMove();
      if (value == Icons.photo_outlined) {
        viewChanged(() => previews = !previews);
      }
      if (value == Icons.visibility_outlined) toggleHidden();
      if (value == Icons.chevron_right_rounded && forward.isNotEmpty) {
        navigate(forward.last, step: 1);
      }
      if (value == Icons.star_outline_rounded) togglePin();
      if (value == Icons.drive_folder_upload_outlined) goToFolder();
    },
    itemBuilder: (_) => [
      const PopupMenuItem(
        enabled: false,
        height: 30,
        child: Text('Sort by', style: _subtle),
      ),
      for (final value in _Order.values)
        PopupMenuItem(
          value: value,
          height: 42,
          child: Row(
            children: [
              SizedBox(
                width: 28,
                child: order == value
                    ? Icon(
                        ascending
                            ? Icons.arrow_upward_rounded
                            : Icons.arrow_downward_rounded,
                        size: 16,
                        color: _accent,
                      )
                    : null,
              ),
              Text(value.label),
            ],
          ),
        ),
      const PopupMenuDivider(),
      for (final item in [
        (
          Icons.visibility_outlined,
          showHidden ? 'Hide hidden files' : 'Show hidden files',
        ),
        (
          Icons.star_outline_rounded,
          pins.contains(path) ? 'Unpin folder' : 'Pin folder',
        ),
        (Icons.drive_folder_upload_outlined, 'Go to folder'),
        if (width < 360) (Icons.swap_vert_rounded, 'Transfers'),
        if (!stagedFiles && (width >= 720 || split || widget.closePane != null))
          (
            Icons.vertical_split,
            split || widget.closePane != null
                ? 'Close split view'
                : 'Split view',
          ),
        if (history.isNotEmpty) (Icons.undo, 'Undo last move or rename'),
        (
          Icons.photo_outlined,
          previews ? 'Hide image previews' : 'Show image previews',
        ),
      ])
        PopupMenuItem(
          value: item.$1,
          child: Row(
            children: [
              Icon(item.$1, color: _accent, size: 18),
              const SizedBox(width: 10),
              Flexible(child: Text(item.$2)),
            ],
          ),
        ),
      if (compact && width < 380 && forward.isNotEmpty)
        const PopupMenuItem(
          value: Icons.chevron_right_rounded,
          child: Text('Forward'),
        ),
      if (compact || !sidebar || MediaQuery.sizeOf(context).width < 940) ...[
        const PopupMenuDivider(),
        for (final dir in {?home, '/', ...pins})
          PopupMenuItem(
            value: dir,
            child: Row(
              children: [
                const FileGlyph(FileKind.folder, 21),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    dir == '/'
                        ? 'File system'
                        : dir == home
                        ? 'Home'
                        : dir,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
      ],
    ],
  );

  Widget sidePanel() {
    Widget section(String title) => Padding(
      padding: const EdgeInsets.fromLTRB(11, 17, 0, 6),
      child: Text(
        title,
        style: _subtle.copyWith(fontWeight: FontWeight.w600, fontSize: 11.5),
      ),
    );
    Widget link(String dir, IconData icon, {String? title}) {
      final current = dir == path;
      return dropTarget(
        dir,
        Tooltip(
          message: dir,
          child: Material(
            color: current ? const Color(0xff333d54) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            child: InkWell(
              onTap: busy ? null : () => navigate(dir),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Icon(icon, color: _accent, size: 18),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        title ?? _basename(dir),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: design.ink,
                          fontSize: 13.5,
                          fontWeight: current
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    final history = recent.where(
      (dir) => dir != home && dir != '/' && !pins.contains(dir),
    );
    return Container(
      width: 192,
      decoration: const BoxDecoration(
        color: Color(0xff1a1c26),
        border: Border(right: BorderSide(color: _hairline)),
      ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
        children: [
          section('Locations'),
          if (home != null && home != '/')
            link(home!, Icons.home_outlined, title: 'Home'),
          link('/', Icons.dns_outlined),
          section('Favorites'),
          for (final dir in pins) link(dir, Icons.folder_outlined),
          if (!pins.contains(path) && path != '.')
            InkWell(
              onTap: busy ? null : togglePin,
              borderRadius: BorderRadius.circular(8),
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                child: Row(
                  children: [
                    Icon(
                      Icons.add_circle_outline_rounded,
                      color: design.muted,
                      size: 17,
                    ),
                    SizedBox(width: 9),
                    Expanded(child: Text('Pin this folder', style: _subtle)),
                  ],
                ),
              ),
            ),
          if (history.isNotEmpty) ...[
            section('Recent folders'),
            for (final dir in history.take(7)) link(dir, Icons.folder_outlined),
          ],
        ],
      ),
    );
  }

  Widget headers(double width) {
    Widget head(_Order value) => InkWell(
      onTap: () => sortBy(value),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Flexible(
              child: Text(
                value.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _subtle.copyWith(
                  color: order == value ? design.ink : design.muted,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (order == value)
              Icon(
                ascending ? Icons.expand_less : Icons.expand_more,
                size: 15,
                color: _accent,
              ),
          ],
        ),
      ),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 22),
      decoration: const BoxDecoration(
        border: Border.symmetric(horizontal: BorderSide(color: _hairline)),
      ),
      child: Row(
        children: [
          Expanded(child: head(_Order.name)),
          SizedBox(width: 170, child: head(_Order.modified)),
          SizedBox(width: 98, child: head(_Order.size)),
          if (width >= 770) SizedBox(width: 125, child: head(_Order.kind)),
          const SizedBox(width: 26),
        ],
      ),
    );
  }

  Widget statusBar(bool compact) {
    final note = stale
        ? 'Refresh failed. Showing the last listing. Retrying…'
        : message;
    final count = visible.length;
    return Container(
      decoration: const BoxDecoration(
        color: _chrome,
        border: Border(top: BorderSide(color: _hairline)),
      ),
      padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 18),
      child: Row(
        children: [
          if (note.isNotEmpty) ...[
            Icon(
              stale ? Icons.sync_problem_rounded : Icons.info_outline_rounded,
              size: 16,
              color: stale ? design.amber : _accent,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Tooltip(
                message: note,
                child: Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: _subtle.copyWith(color: design.ink),
                ),
              ),
            ),
            tool(
              'Dismiss',
              Icons.close,
              () => viewChanged(() {
                message = '';
                stale = false;
              }),
            ),
          ] else ...[
            Expanded(
              child: InkWell(
                onTap: busy || path == '.' ? null : goToFolder,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.folder_open_rounded,
                        size: 16,
                        color: _accent,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          path,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _subtle,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
          if (note.isEmpty || (selected.isNotEmpty && !selecting)) ...[
            const SizedBox(width: 12),
            Text(
              selected.isNotEmpty && !selecting
                  ? '${selected.length} selected'
                  : '$count ${count == 1 ? 'item' : 'items'}',
              style: _subtle,
            ),
          ],
        ],
      ),
    );
  }

  Widget files(double width, bool compact) {
    if (visible.isEmpty) {
      final filtered = search.text.isNotEmpty || entries.isNotEmpty;
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                const SizedBox.shrink()
              else ...[
                if (filtered)
                  const Icon(
                    Icons.search_off_rounded,
                    color: design.muted,
                    size: 43,
                  )
                else
                  const FileGlyph(FileKind.folder, 62),
                const SizedBox(height: 8),
                Text(
                  path == '.'
                      ? 'Folder unavailable'
                      : filtered
                      ? 'No matching items'
                      : 'This folder is empty.',
                  style: const TextStyle(color: design.muted, fontSize: 14),
                ),
                if (filtered)
                  TextButton(
                    onPressed: () => viewChanged(() {
                      search.clear();
                      showHidden = true;
                      applyFilter();
                    }),
                    child: const Text('Show all items'),
                  ),
              ],
            ],
          ),
        ),
      );
    }
    final key = ValueKey((
      path,
      search.text,
      grid,
      showHidden,
      order,
      ascending,
    ));
    // Share one immutable snapshot across all selected desktop rows.
    late final group = _Selection(
      path,
      selected.values.toList(growable: false),
      owner,
    );
    Widget buildEntry(BuildContext context, int index) {
      final e = visible[index], kind = FileKind.of(e);
      final checked = selected.containsKey(e.filename);
      final moving =
          cut && sourceDir == path && clipboard.containsKey(e.filename);
      final enabled = !busy && selectable(e);
      final radius = BorderRadius.circular(grid ? 12 : 7);
      Widget tile = GestureDetector(
        key: ValueKey(e.filename),
        onSecondaryTapUp: (d) => menu(e, d.globalPosition),
        onLongPress: () {
          if (itemDown?.kind != PointerDeviceKind.mouse) menu(e, null);
        },
        child: Material(
          borderRadius: radius,
          color: checked
              ? const Color(0xff225ba6)
              : !grid && !compact && index.isOdd
              ? const Color(0xff1e202b)
              : Colors.transparent,
          child: InkWell(
            borderRadius: radius,
            onTap: enabled ? () => clickItem(e) : null,
            hoverColor: const Color(0x14b8d7ff),
            child: Opacity(
              opacity: moving
                  ? .56
                  : selectable(e)
                  ? 1
                  : .48,
              child: grid
                  ? iconTile(e, kind, checked, compact)
                  : listRow(e, kind, checked, compact, width, moving),
            ),
          ),
        ),
      );
      if (enabled && !stagedFiles) {
        tile = dragSource(e, tile, group: checked ? group : null);
      }
      if (enabled && e.attr.isDirectory) {
        tile = dropTarget(remoteChild(path, e.filename), tile);
      }
      if (stagedFiles) return tile;
      return MetaData(
        metaData: e,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) => itemDown = event,
          child: tile,
        ),
      );
    }

    return grid
        ? GridView.builder(
            key: key,
            controller: stagedFiles ? null : fileScroll,
            primary: false,
            padding: const EdgeInsets.all(12),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: ((width - 24) / (compact ? 108 : 138))
                  .floor()
                  .clamp(1, 20),
              mainAxisExtent:
                  (compact ? 80 : 92) +
                  MediaQuery.textScalerOf(context).scale(14) * 3,
              mainAxisSpacing: 8,
              crossAxisSpacing: 6,
            ),
            itemCount: visible.length,
            itemBuilder: buildEntry,
          )
        : ListView.builder(
            key: key,
            controller: stagedFiles ? null : fileScroll,
            primary: false,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 8 : 10,
              vertical: 6,
            ),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            itemCount: visible.length,
            itemBuilder: buildEntry,
          );
  }

  Widget checkMark(bool checked) => Icon(
    checked ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
    size: 20,
    color: checked ? Colors.white : design.muted,
  );

  Widget iconTile(SftpName e, FileKind kind, bool checked, bool compact) =>
      Stack(
        children: [
          Positioned.fill(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                thumbnail(e, kind, compact ? 59 : 70),
                const SizedBox(height: 7),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    e.filename,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.24,
                      color: design.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (selecting && selectable(e))
            Positioned(top: 6, left: 6, child: checkMark(checked)),
          if (stagedFiles && selecting && checked)
            Positioned(
              top: 2,
              right: 2,
              child: dragHandle(e, const SizedBox.shrink()),
            ),
        ],
      );

  Widget listRow(
    SftpName e,
    FileKind kind,
    bool checked,
    bool compact,
    double width,
    bool moving,
  ) {
    final dir = e.attr.isDirectory;
    final detail = _subtle.copyWith(
      fontSize: compact ? 12 : 13,
      color: checked ? Colors.white : design.muted,
    );
    Widget field(String value, double width) => SizedBox(
      width: width,
      child: Text(
        value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: detail,
      ),
    );
    return Container(
      constraints: BoxConstraints(minHeight: compact ? 62 : 36),
      decoration: compact
          ? const BoxDecoration(
              border: Border(
                bottom: BorderSide(color: Color(0x75383946), width: .6),
              ),
            )
          : null,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 7 : 12,
        vertical: compact ? 7 : 5,
      ),
      child: Row(
        children: [
          if (selecting && selectable(e)) ...[
            checkMark(checked),
            const SizedBox(width: 10),
          ],
          FileGlyph(kind, compact ? 37 : 23),
          const SizedBox(width: 10),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.filename,
                    maxLines: compact ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: design.ink,
                      fontSize: compact ? 15 : 13.5,
                      letterSpacing: 0,
                      fontWeight: compact ? FontWeight.w500 : FontWeight.w400,
                    ),
                  ),
                  if (compact) ...[
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (e.attr.isFile) _size(e) else kind.label,
                        if (e.attr.modifyTime != null) _modified(context, e),
                      ].join('  ·  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: detail,
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (!compact) ...[
            field(_modified(context, e), 170),
            field(_size(e), 98),
            if (width >= 770) field(kind.label, 125),
          ],
          dragHandle(
            e,
            SizedBox(
              width: 26,
              child: Icon(
                !selectable(e)
                    ? Icons.block_rounded
                    : moving
                    ? Icons.content_cut_rounded
                    : dir
                    ? Icons.chevron_right_rounded
                    : Icons.file_download_outlined,
                size: compact ? 20 : 16,
                color: checked
                    ? Colors.white
                    : compact && !dir
                    ? _accent
                    : design.muted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
