import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Instructions only. Installation runs in Hermes on the Linux gateway.
class ScreenSetup extends StatefulWidget {
  final String? host;
  final bool unavailable;
  const ScreenSetup({super.key, this.host, this.unavailable = false});

  @override
  State<ScreenSetup> createState() => _ScreenSetupState();
}

class _ScreenSetupState extends State<ScreenSetup> {
  String? copied;

  Widget section(String title, String body) => Padding(
    padding: const EdgeInsets.only(top: 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: Theme.of(context).textTheme.titleSmall?.copyWith(
            color: Theme.of(context).colorScheme.primary,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 5),
        Text(body),
      ],
    ),
  );

  Widget command(String action) {
    final text = 'hermes computer-use screen $action';
    return Container(
      padding: const EdgeInsets.only(left: 12),
      margin: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        color: const Color(0xff0a121d),
      ),
      child: Row(
        children: [
          Expanded(
            child: SelectableText(
              text,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
            ),
          ),
          IconButton(
            tooltip: copied == action ? 'Copied' : 'Copy $action command',
            icon: Icon(
              copied == action ? Icons.check_rounded : Icons.copy_rounded,
              size: 19,
            ),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (mounted) setState(() => copied = action);
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
    backgroundColor: const Color(0xff18212e),
    title: const Text('Agent Screen setup'),
    scrollable: true,
    content: SizedBox(
      width: 460,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.host != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                widget.host!,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          const Text(
            'Agent Screen gives each Hermes profile its own remote desktop. Watch your agent work, take control, then hand it back. Your main desktop stays separate.',
          ),
          if (widget.unavailable)
            section(
              'Check your server first',
              'This server does not offer Screen. Check that the Hermes gateway runs on Linux and has a version that includes Screen. For a managed server, ask the provider about screen support.',
            ),
          section(
            'Install with Hermes',
            'On a self-managed Linux server, open your agent in Hermes, choose Screen, then Install on host. Review the packages and approve the installation in Hermes if prompted.',
          ),
          section(
            'Or use the server terminal',
            'On the Linux machine running Hermes, run the install command, then check the result. Hermes installs TigerVNC and Xfce and may ask for administrator approval.',
          ),
          command('install'),
          command('status'),
          section(
            'Start a screen',
            'Refresh the server here. Open All profiles, choose a profile, then select Start & connect.',
          ),
          const SizedBox(height: 14),
          const Text(
            'If Install is unavailable or the server runs in a container, ask the administrator to provide a desktop-enabled host or image.',
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Close'),
      ),
      if (widget.host != null)
        FilledButton.icon(
          onPressed: () => Navigator.pop(context, true),
          icon: const Icon(Icons.refresh_rounded, size: 18),
          label: const Text('Refresh server'),
        ),
    ],
  );
}
