import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'peer_desktop.dart';

/// The OS is the source of truth, including changes made in System Settings.
class MacLoginItem extends StatefulWidget {
  const MacLoginItem({super.key});
  @override
  State<MacLoginItem> createState() => _MacLoginItemState();
}

class _MacLoginItemState extends State<MacLoginItem> {
  late final AppLifecycleListener life;
  String? status, error;
  bool changing = false;

  @override
  void initState() {
    super.initState();
    life = AppLifecycleListener(onResume: update);
    update();
  }

  @override
  void dispose() {
    life.dispose();
    super.dispose();
  }

  Future<void> update([bool? enabled]) async {
    if (changing) return;
    if (enabled != null) setState(() => changing = true);
    try {
      final result = await hostPlatform.invokeMethod<String>(
        'loginItem',
        enabled,
      );
      if (!mounted) return;
      status = result;
      error = null;
    } on PlatformException catch (e) {
      error = e.message ?? 'Could not change Login Items.';
    } on MissingPluginException {
      status = 'unsupported';
    } finally {
      if (mounted) setState(() => changing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final approval = status == 'approval';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Open at login'),
          value: status == 'enabled' || approval,
          onChanged:
              changing ||
                  status == 'unsupported' ||
                  status == 'unavailable' ||
                  status == null
              ? null
              : update,
          subtitle: Text(
            error ??
                switch (status) {
                  'unsupported' => 'Add Hermes Screens in System Preferences → Users & Groups → Login Items.',
                  'unavailable' =>
                    'Move Hermes Screens to Applications and reopen it.',
                  'approval' =>
                    'Allow Hermes Screens in Login Items to finish setup.',
                  _ => 'Launch Hermes Screens when you sign in to this Mac.',
                },
          ),
        ),
        if (approval || error != null || status == 'unavailable')
          TextButton.icon(
            onPressed: () => hostPlatform.invokeMethod<void>('loginSettings'),
            icon: const Icon(Icons.open_in_new),
            label: const Text('Open Login Items'),
          ),
      ],
    );
  }
}
