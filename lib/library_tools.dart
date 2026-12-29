import 'package:flutter/material.dart';

import 'design.dart';
import 'screen_art.dart';

enum LibraryOrder {
  suggested('Recommended', Icons.auto_awesome_outlined),
  recent('Recently opened', Icons.history_rounded),
  name('Name A–Z', Icons.sort_by_alpha_rounded),
  server('Server name', Icons.dns_outlined);

  const LibraryOrder(this.label, this.icon);
  final String label;
  final IconData icon;
}

class LibrarySort extends StatelessWidget {
  final LibraryOrder order;
  final ValueChanged<LibraryOrder> onChanged;
  final VoidCallback? clearRecent;
  const LibrarySort(this.order, this.onChanged, this.clearRecent, {super.key});
  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
    tooltip: 'Sort screens',
    icon: Icon(
      order == LibraryOrder.suggested ? Icons.sort_rounded : order.icon,
      color: order == LibraryOrder.suggested
          ? Colors.white60
          : Theme.of(context).colorScheme.primary,
    ),
    onSelected: (s) {
      if (s == 'clear') {
        clearRecent?.call();
        return;
      }
      onChanged(LibraryOrder.values.byName(s));
    },
    itemBuilder: (_) => [
      for (final o in LibraryOrder.values)
        CheckedPopupMenuItem(
          value: o.name,
          checked: order == o,
          child: Text(o.label),
        ),
      if (clearRecent != null) ...[
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: 'clear',
          child: Text('Clear recent history'),
        ),
      ],
    ],
  );
}

class LibraryStart extends StatelessWidget {
  const LibraryStart({
    required this.add,
    required this.pair,
    required this.share,
    required this.shareLabel,
    required this.setup,
    required this.local,
    required this.shortcuts,
    super.key,
  });
  final VoidCallback add, pair, setup;
  final VoidCallback? share, local, shortcuts;
  final String shareLabel;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final row =
        size.width >= 760 && MediaQuery.textScalerOf(context).scale(16) < 21;
    final short = size.height < 500;
    final wide = row && !short;
    Widget option(
      IconData icon,
      String name,
      String detail,
      Color color,
      VoidCallback onTap,
    ) {
      final label = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            name,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: row ? 19 : 17,
              letterSpacing: -.42,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            detail,
            style: TextStyle(
              color: const Color(0xffb4b6ca),
              fontSize: row ? 14 : 13,
              height: 1.4,
            ),
          ),
        ],
      );
      final mark = IconWell(icon, color: color, size: row ? 48 : 44);
      final arrow = Icon(
        row ? Icons.arrow_outward_rounded : Icons.chevron_right_rounded,
        color: color,
        size: 21,
      );
      return Material(
        color: panel,
        shape: outline(20),
        clipBehavior: Clip.antiAlias,
        child: Ink(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [color.withValues(alpha: .08), Colors.transparent],
            ),
          ),
          child: InkWell(
            onTap: onTap,
            hoverColor: color.withValues(alpha: .085),
            child: Padding(
              padding: EdgeInsets.all(row ? 21 : 15),
              child: row
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(children: [mark, const Spacer(), arrow]),
                        const SizedBox(height: 23),
                        label,
                      ],
                    )
                  : Row(
                      children: [
                        mark,
                        const SizedBox(width: 14),
                        Expanded(child: label),
                        const SizedBox(width: 5),
                        arrow,
                      ],
                    ),
            ),
          ),
        ),
      );
    }

    final tiles = [
      if (share != null)
        option(
          Icons.screen_share_outlined,
          shareLabel,
          'Get a code to share with someone you trust.',
          iris,
          share!,
        ),
      option(
        Icons.pin_outlined,
        'Enter a code',
        'Connect to someone who needs your help.',
        mint,
        pair,
      ),
      option(
        Icons.add_to_queue_rounded,
        'Add your first server',
        'Connect to Hermes, OpenClaw, Agent Zero, Proxmox, RDP, VNC, WebRTC or SSH.',
        sky,
        add,
      ),
    ];
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: row ? 960 : 520),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: wide ? (size.height * .08).clamp(24, 92) : 20),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'Get started',
                          style: TextStyle(
                            color: ink,
                            fontSize: wide ? 52 : 30,
                            letterSpacing: wide ? -2 : -1.1,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (!short) ...[
                        const SizedBox(height: 6),
                        Text(
                          'Connect or share a screen.',
                          style: TextStyle(
                            fontSize: wide ? 19 : 14,
                            color: muted,
                            height: 1.38,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (!short)
                  SizedBox(
                    width: wide ? 380 : (size.width * .42).clamp(118, 216),
                    child: const AspectRatio(
                      aspectRatio: 440 / 248,
                      child: RepaintBoundary(
                        child: CustomPaint(painter: ScreenArt.welcome()),
                      ),
                    ),
                  ),
              ],
            ),
            SizedBox(height: wide ? 34 : 20),
            if (row)
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final tile in tiles) ...[
                      if (tile != tiles.first) const SizedBox(width: 16),
                      Expanded(child: tile),
                    ],
                  ],
                ),
              )
            else
              for (final tile in tiles) ...[
                if (tile != tiles.first) const SizedBox(height: 12),
                tile,
              ],
            SizedBox(height: wide ? 28 : 14),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              children: [
                if (local != null)
                  TextButton.icon(
                    icon: const Icon(Icons.cast_rounded, size: 17),
                    onPressed: local,
                    label: const Text('Local iOS broadcast'),
                  ),
                TextButton.icon(
                  icon: const Icon(Icons.help_outline_rounded, size: 17),
                  onPressed: setup,
                  label: const Text('What is Agent Screen?'),
                ),
                if (shortcuts != null)
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: muted),
                    icon: const Icon(Icons.keyboard_outlined, size: 18),
                    onPressed: shortcuts,
                    label: const Text('Keyboard shortcuts'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class LibraryShortcuts extends StatelessWidget {
  const LibraryShortcuts({required this.apple, super.key});
  final bool apple;
  @override
  Widget build(BuildContext context) {
    final mod = apple ? 'Cmd' : 'Ctrl';
    final rows = {
      'Search screens': '$mod K  /  $mod F',
      'Open first match': 'Enter',
      'Clear search or filters': 'Esc',
      'Add server': '$mod N',
      'Enter a code': '$mod J',
      'Refresh': '$mod R  /  F5',
      'Keyboard shortcuts': 'F1',
    };
    return AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      title: const DialogHeading(Icons.keyboard_outlined, 'Library shortcuts'),
      scrollable: true,
      content: SizedBox(
        width: 360,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final entry in rows.entries)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    Expanded(child: Text(entry.key)),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          entry.value,
                          textAlign: TextAlign.end,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const Divider(height: 28),
            const Text(
              'Right-click a screen for more actions. In a session, right-click the zoom button for precise adjustments.',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

/// Keep hover feedback local to the frame, leaving preview decoding alone.
class ScreenCard extends StatefulWidget {
  const ScreenCard({
    required this.open,
    required this.expanded,
    required this.child,
    super.key,
  });
  final bool open, expanded;
  final Widget child;
  @override
  State<ScreenCard> createState() => _ScreenCardState();
}

class _ScreenCardState extends State<ScreenCard> {
  bool hovering = false, focused = false;
  @override
  Widget build(BuildContext context) {
    final active = hovering || focused;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (v) => setState(() => focused = v),
      child: MouseRegion(
        onEnter: (_) => setState(() => hovering = true),
        onExit: (_) => setState(() => hovering = false),
        child: Material(
          color: active ? raised : panel,
          shape: outline(
            widget.expanded ? 21 : 15,
            focused
                ? iris
                : widget.open
                ? const Color(0xff8274cb)
                : hovering
                ? const Color(0xff645d88)
                : line,
          ),
          animationDuration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 140),
          clipBehavior: Clip.antiAlias,
          child: widget.child,
        ),
      ),
    );
  }
}
