import 'package:flutter/material.dart';

const _mint = Color(0xff70ead1), _muted = Color(0xff9aa9bb);
const noThumbnail = Center(
  child: Icon(Icons.desktop_windows_outlined, size: 16, color: _muted),
);

class ScreenTab {
  final Object id;
  final String title, host, status;
  final VoidCallback select;
  final Widget? preview;
  const ScreenTab(
    this.id,
    this.title,
    this.host,
    this.select, {
    this.preview,
    this.status = '',
  });
}

class ScreenStrip extends StatelessWidget {
  final List<ScreenTab> entries;
  final Object? selected;
  final VoidCallback library;
  const ScreenStrip(this.entries, this.selected, this.library, {super.key});

  @override
  Widget build(BuildContext context) {
    final previews = entries.any((e) => e.preview != null);
    return Material(
      color: const Color(0xff101924),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: previews ? 56 : 48,
          child: Row(
            children: [
              IconButton(
                tooltip: 'Screen library',
                onPressed: library,
                color: selected == null ? _mint : _muted,
                icon: const Icon(Icons.grid_view_rounded),
              ),
              const VerticalDivider(width: 1, indent: 8, endIndent: 8),
              Expanded(
                child: LayoutBuilder(
                  builder: (_, box) {
                    final width = previews
                        ? (box.maxWidth / 2).clamp(132.0, 170.0)
                        : 112.0;
                    return SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final e in entries)
                            _Tile(
                              e,
                              width,
                              e.id == selected,
                              key: ValueKey(e.id),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Tile extends StatefulWidget {
  final ScreenTab item;
  final double width;
  final bool active;
  const _Tile(this.item, this.width, this.active, {super.key});
  @override
  State<_Tile> createState() => _TileState();
}

class _TileState extends State<_Tile> {
  void reveal() {
    if (!widget.active) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) {
        Scrollable.ensureVisible(
          context,
          alignment: .5,
          duration: const Duration(milliseconds: 160),
        );
      }
    });
  }

  @override
  void initState() {
    super.initState();
    reveal();
  }

  @override
  void didUpdateWidget(_Tile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active || widget.width != oldWidget.width) {
      reveal();
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item, active = widget.active;
    return Semantics(
      selected: active,
      button: true,
      label: '${item.title} · ${item.host} · ${item.status}',
      child: InkWell(
        onTap: item.select,
        canRequestFocus: false,
        child: Container(
          width: widget.width,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: active ? _mint.withValues(alpha: .09) : null,
            border: Border(
              top: BorderSide(
                width: 2,
                color: active ? _mint : Colors.transparent,
              ),
            ),
          ),
          child: Row(
            children: [
              if (item.preview != null) ...[
                Container(
                  width: 54,
                  height: 36,
                  padding: const EdgeInsets.all(1.5),
                  decoration: BoxDecoration(
                    color: const Color(0xff080d15),
                    border: Border.all(
                      color: active ? _mint : const Color(0xff293443),
                      width: 1.3,
                    ),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: RepaintBoundary(child: item.preview),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: ExcludeSemantics(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: active ? _mint : Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Row(
                        children: [
                          if (item.status.isNotEmpty) ...[
                            Tooltip(
                              message: item.status,
                              child: Icon(
                                Icons.circle,
                                size: 7,
                                color: switch (item.status) {
                                  'Control' || 'SSH' || 'SFTP' => _mint,
                                  'Away' => Colors.amber,
                                  'In use' => Colors.orange,
                                  'Offline' ||
                                  'Disconnected' => Colors.redAccent,
                                  _ => _muted,
                                },
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              item.host,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: _muted,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
