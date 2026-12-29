import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'design.dart';
import 'peer_desktop.dart';

/// The OS is the source of truth, including changes made in System Settings.
class DesktopLoginItem extends StatefulWidget {
  const DesktopLoginItem({super.key});
  @override
  DesktopLoginItemState createState() => DesktopLoginItemState();
}

class DesktopLoginItemState extends State<DesktopLoginItem> {
  static const _asked = 'desktopLoginPromptShown';
  late Future<void> _refresh;
  bool get _mac => Theme.of(context).platform == TargetPlatform.macOS;
  late final AppLifecycleListener life;
  String? status, error;
  bool changing = false;

  @override
  void initState() {
    super.initState();
    life = AppLifecycleListener(
      onResume: () {
        if (!changing) _refresh = update();
      },
    );
    _refresh = update();
  }

  @override
  void dispose() {
    life.dispose();
    super.dispose();
  }

  Future<bool> _markAsked() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_asked) == true) return false;
      return await prefs.setBool(_asked, true);
    } catch (_) {
      // Preference storage must never block hosting or a manual change.
      return false;
    }
  }

  /// Called only after an explicit, successful Start hosting.
  Future<void> offer({required bool resumesHosting}) async {
    await _refresh;
    if (!mounted || changing || error != null) return;
    if (status == 'enabled' || status == 'approval') {
      await _markAsked();
      return;
    }
    if (status != 'disabled' || !await _markAsked() || !mounted) return;
    final enable = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        insetPadding: const EdgeInsets.all(16),
        title: const DialogHeading(
          Icons.power_settings_new_rounded,
          'Open Hermes Screens at login?',
        ),
        content: SizedBox(
          width: 380,
          child: Text(
            'Hermes Screens can open whenever you sign in. '
            '${resumesHosting ? 'With automatic resume on, this Mac will also start hosting again.' : 'You’ll still choose when to start hosting.'}'
            '\n\nYou can change this anytime in the hosting panel.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('No thanks'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Open at login'),
          ),
        ],
      ),
    );
    if (!mounted || enable != true) return;
    await _refresh;
    if (!mounted) return;
    await update(true);
    if (mounted && (status != 'enabled' || error != null)) {
      await Scrollable.ensureVisible(
        context,
        duration: const Duration(milliseconds: 200),
      );
    }
  }

  Future<void> update([bool? enabled]) async {
    if (changing || !mounted) return;
    setState(() => changing = true);
    try {
      if (enabled != null) await _markAsked();
      final result = await hostPlatform.invokeMethod<String>(
        'loginItem',
        enabled,
      );
      if (!mounted) return;
      if (result == 'error') {
        error = 'Could not change your startup entry. Check folder permissions and try again.';
        return;
      }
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
              !changing &&
                  const {
                    'enabled',
                    'disabled',
                    'approval',
                    'moved',
                  }.contains(status)
              ? update
              : null,
          subtitle: Text(
            error ??
                switch (status) {
                  'unsupported' when _mac => 'Add Hermes Screens in System Preferences → Users & Groups → Login Items.',
                  'unavailable' when _mac =>
                    'Move Hermes Screens to Applications and reopen it.',
                  'unavailable' || 'unsupported' =>
                    'Your desktop’s startup settings are unavailable.',
                  'conflict' => 'Another startup entry uses the same name. Rename it to manage this setting.',
                  'approval' =>
                    'Allow Hermes Screens in Login Items to finish setup.',
                  'moved' => 'The login entry points to another copy. Turn this on to use this copy.',
                  'enabled'
                      when Theme.of(context).platform ==
                          TargetPlatform.windows =>
                    'Shortcut added. Windows Settings → Apps → Startup must also allow it.',
                  _ when _mac =>
                    'Launch Hermes Screens when you sign in to this Mac.',
                  _ => 'Launch the app when you sign in. Start hosting separately.',
                },
          ),
        ),
        if (_mac && (approval || error != null || status == 'unavailable'))
          TextButton.icon(
            onPressed: () => hostPlatform.invokeMethod<void>('loginSettings'),
            icon: const Icon(Icons.open_in_new),
            label: const Text('Open Login Items'),
          ),
      ],
    );
  }
}
