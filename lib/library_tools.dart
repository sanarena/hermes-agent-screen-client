import 'package:flutter/material.dart';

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
    final theme = Theme.of(context);
    final mint = theme.colorScheme.primary;
    Widget option(
      IconData icon,
      String title,
      String detail,
      Color color,
      VoidCallback action,
    ) => Material(
      color: Color.alphaBlend(
        color.withValues(alpha: .055),
        const Color(0xff141e2b),
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: color.withValues(alpha: .20)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: action,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  color: color.withValues(alpha: .12),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(11),
                  child: Icon(icon, color: color, size: 25),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 17,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      detail,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.35,
                        color: Color(0xffb3c2d4),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, color: color, size: 22),
            ],
          ),
        ),
      ),
    );
    final wide = MediaQuery.sizeOf(context).width >= 750;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 580),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: wide ? 60 : 26),
            Text(
              'Get started',
              style: TextStyle(
                fontSize: wide ? 30 : 24,
                fontWeight: FontWeight.w700,
                letterSpacing: -.7,
              ),
            ),
            const SizedBox(height: 18),
            if (share != null) ...[
              option(
                Icons.screen_share_outlined,
                shareLabel,
                'Get a code to share with someone you trust.',
                mint,
                share!,
              ),
              const SizedBox(height: 12),
            ],
            option(
              Icons.pin_outlined,
              'Enter a code',
              'Connect to someone who needs your help.',
              const Color(0xff84bbff),
              pair,
            ),
            const SizedBox(height: 12),
            option(
              Icons.add_to_queue_rounded,
              'Add your first server',
              'Use an address for Hermes, RDP, VNC, WebRTC or SSH.',
              const Color(0xffc7b5ff),
              add,
            ),
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                if (shortcuts != null)
                  TextButton.icon(
                    icon: const Icon(Icons.keyboard_outlined, size: 18),
                    onPressed: shortcuts,
                    label: const Text('Keyboard shortcuts'),
                  ),
                if (local != null)
                  TextButton(
                    onPressed: local,
                    child: const Text('Local iOS broadcast'),
                  ),
                TextButton.icon(
                  icon: const Icon(Icons.help_outline_rounded, size: 17),
                  onPressed: setup,
                  label: const Text('What is Agent Screen?'),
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
      title: const Text('Library shortcuts'),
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
