import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'hermes.dart';
import 'peer_host.dart';
import 'desktop_login_item.dart';
import 'peer_desktop.dart' show hostPlatform;
import 'peer_signal.dart';
import 'pairing_widgets.dart';

class HostingBar extends StatelessWidget {
  const HostingBar(this.host, this.open, {super.key});
  final PeerHost host;
  final VoidCallback open;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (_, _) => host.running || host.waiting
        ? Material(
            color: host.waiting
                ? const Color(0xff433518)
                : const Color(0xff123c34),
            child: SafeArea(
              bottom: false,
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  const Icon(Icons.screen_share_outlined, size: 19),
                  const SizedBox(width: 10),
                  Expanded(
                    child: InkWell(
                      onTap: open,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Text(
                          host.waiting
                              ? host.notice ?? 'Hosting paused'
                              : host.connected == null
                              ? host.allowControl && Platform.isAndroid
                                    ? 'Remote control allowed'
                                    : 'Hosting · ${host.endpoint}'
                              : !host.streaming
                              ? 'Connecting…'
                              : '${host.allowControl ? "Remote control allowed" : "Viewing"} · ${host.connected}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                  TextButton(onPressed: open, child: const Text('Manage')),
                  TextButton(
                    onPressed: host.stop,
                    child: const Text('Stop hosting'),
                  ),
                ],
              ),
            ),
          )
        : const SizedBox.shrink(),
  );
}

class HostPanel extends StatefulWidget {
  const HostPanel(this.host, {super.key});
  final PeerHost host;
  @override
  State<HostPanel> createState() => _HostPanelState();
}

class _HostPanelState extends State<HostPanel> {
  PeerHost get host => widget.host;
  final _login = GlobalKey<DesktopLoginItemState>();
  String? error, source, hostname;
  Map<String, String> displays = {};
  bool control = false,
      loading = true,
      remote = true,
      keepReady = false,
      remember = Platform.isMacOS;
  AppLifecycleListener? _life;
  bool _waitingForAccess = false;
  Future<void> _checkAccess() async {
    if (!_waitingForAccess) return;
    final ready =
        await hostPlatform.invokeMethod<bool>('androidAccess') == true;
    if (!mounted || !_waitingForAccess) return;
    setState(() {
      _waitingForAccess = false;
      control = ready;
      error = ready ? null : 'Control is off. Enable ScreenRobin remote control in Android Accessibility, or share view-only.';
    });
  }

  Future<void> _androidControl(bool enabled) async {
    if (!enabled) {
      setState(() {
        control = false;
        error = null;
        _waitingForAccess = false;
      });
      return;
    }
    final ready =
        await hostPlatform.invokeMethod<bool>('androidAccess') == true;
    if (!mounted) return;
    final allow = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: const EdgeInsets.all(16),
        scrollable: true,
        title: const DialogHeading(
          Icons.touch_app_outlined,
          'Allow remote control?',
        ),
        content: SizedBox(
          width: 380,
          child: Text(
            'During this share, a paired helper can use Android Accessibility to tap, swipe, open apps and enter text on your unlocked phone. They can see the entire shared display and act as you. This includes previously paired helpers.\n\n'
            'ScreenRobin does not read the screen hierarchy or monitor your keystrokes. On Android 13 and later, it uses the focused editor to insert the helper’s text.\n\n'
            'Stop sharing or lock the phone to end control.'
            '${ready ? '' : '\n\nIn Accessibility, select ScreenRobin remote control and enable it, then return here.'}',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ready ? 'Allow for this share' : 'Open Accessibility'),
          ),
        ],
      ),
    );
    if (!mounted || allow != true) return;
    if (ready) {
      setState(() {
        control = true;
        error = null;
      });
      return;
    }
    _waitingForAccess = true;
    try {
      await hostPlatform.invokeMethod<void>('androidSettings');
    } on PlatformException catch (e) {
      _waitingForAccess = false;
      if (mounted) setState(() => error = e.message);
    }
  }

  @override
  void dispose() {
    _life?.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (host.savedHost case final plan?) {
      remember = true;
      control = plan.control;
      remote = plan.remote;
    }
    if (Platform.isAndroid) {
      _life = AppLifecycleListener(onResume: _checkAccess);
    }
    load();
  }

  Future<void> load() async {
    if (Platform.isMacOS) {
      try {
        final name = await hostPlatform.invokeMethod<String>('localHostname');
        if (name != null && name.isNotEmpty) hostname = '$name.local:$peerPort';
      } on PlatformException {
        // The numeric addresses remain usable if Bonjour is unavailable.
      } on MissingPluginException {
        // Older app builds only supply the numeric addresses.
      }
    } else if (!phoneHost) {
      try {
        displays = await hostDisplays();
        if (displays.length == 1) source = displays.keys.single;
        if (displays.containsKey(host.selectedDisplay)) {
          source = host.selectedDisplay;
        }
      } catch (_) {
        error = 'Cannot list displays. Check your screen sharing permissions.';
      }
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> start() async {
    setState(() => error = null);
    try {
      await host.start(
        keepReady: keepReady,
        remember: !phoneHost && source != portalDisplay && remember,
        remote: remote,
        control: control,
        source: source,
      );
      if (Platform.isAndroid) control = false;
    } on PlatformException {
      error = 'Screen sharing needs your approval. Please open this app and try again.';
    } on SocketException {
      error = 'Could not start the listener. Check port $peerPort.';
    } on Problem catch (e) {
      error = e.toString();
    } catch (_) {
      error = 'Could not start hosting. Check secure storage and privacy permissions.';
    }
    if (!mounted) return;
    setState(() {});
    if (error == null && host.running && !phoneHost) {
      await _login.currentState?.offer(resumesHosting: host.savedHost != null);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (_, _) => AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      title: DialogHeading(
        Icons.screen_share_outlined,
        host.running ? 'Sharing your screen' : hostTitle,
        tint: host.running ? mint : iris,
      ),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!host.running) ...[
              Text(
                phoneHost
                    ? Platform.isIOS
                          ? 'Share ScreenRobin while this app is open. Your helper can watch but cannot control your iPhone or iPad.'
                          : control
                          ? 'Share your full screen with a trusted helper. Stop sharing to end access.'
                          : 'Share an app or your whole screen. Your helper can only watch unless you allow remote control.'
                    : 'Give the code only to someone you trust. Stop hosting when you’re finished.',
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Allow remote support'),
                subtitle: Text(
                  remote ? 'Pair over the internet or on any local network.' : 'Listen on all local networks and VPNs without the relay.',
                ),

                value: remote,
                onChanged: host.busy ? null : (v) => setState(() => remote = v),
              ),
              if (loading) const LinearProgressIndicator(),
              if (!Platform.isMacOS && !phoneHost && !loading) ...[
                const SizedBox(height: 12),
                if (source == portalDisplay)
                  const ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.desktop_windows_outlined),
                    title: Text('Wayland · Choose a monitor'),
                    subtitle: Text(
                      'Your desktop will ask which monitor to share when you start hosting.',
                    ),
                  )
                else if (displays.isEmpty)
                  const Text(
                    'No displays available. Check screen sharing permissions and reopen this panel.',
                  )
                else
                  DropdownButtonFormField<String>(
                    initialValue: source,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Share display',
                    ),
                    items: [
                      for (final item in displays.entries)
                        DropdownMenuItem(
                          value: item.key,
                          child: Text(item.value),
                        ),
                    ],
                    onChanged: host.busy
                        ? null
                        : (v) => setState(() => source = v),
                  ),
              ],
              if (Platform.isIOS)
                const ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text('Why is this view only?'),
                  children: [
                    Text(
                      'iOS and iPadOS do not let ScreenRobin send taps or typing to other apps. Where available, you can share your screen in a FaceTime call with a trusted contact and approve their request for control. This is separate from ScreenRobin.',
                    ),
                  ],
                ),
              if (Platform.isAndroid)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Allow remote control'),
                  subtitle: Text(
                    control
                        ? 'Full screen · Stop sharing or lock to end access.'
                        : 'Let a trusted helper tap, swipe and navigate this phone.',
                  ),
                  value: control,
                  onChanged: host.busy ? null : _androidControl,
                ),
              if (!phoneHost)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: control,
                  onChanged: host.busy
                      ? null
                      : (v) => setState(() => control = v),
                  title: const Text('Allow remote control'),
                  subtitle: const Text(
                    'Paired viewers can use the mouse and keyboard, automatically sync clipboard contents and request file transfers.',
                  ),
                ),
              if (source == portalDisplay)
                Text(
                  control
                      ? 'Approve both keyboard and pointer access. If your desktop only supports screen capture, turn off remote control.'
                      : 'Only the display will be shared. No keyboard or pointer access is requested.',
                )
              else if (Platform.isLinux && !loading)
                const Text(
                  'Remote control requires an X11 session with XTEST enabled.',
                ),
              if (Platform.isMacOS)
                const Text(
                  'macOS requires Screen Recording. Remote control also needs permission to send input.',
                ),
            ] else ...[
              Text(
                host.allowControl ? 'Remote control allowed' : 'View only',
                style: Theme.of(context).textTheme.labelLarge,
              ),

              if (host.connected case final viewer?)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(viewer),
                  subtitle: Text(
                    host.streaming ? 'Sharing now' : 'Connecting…',
                  ),
                  trailing: TextButton(
                    onPressed: host.disconnect,
                    child: const Text('Disconnect'),
                  ),
                )
              else if (host.code case final code?) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Icon(
                      host.online ? Icons.public : Icons.lan_outlined,
                      size: 16,
                      color: host.online ? mint : iris,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        host.online
                            ? 'Ready for remote support'
                            : host.remoteEnabled
                            ? 'Connecting to the relay…'
                            : 'Local network only',
                      ),
                    ),
                  ],
                ),
                if (host.expires case final expires?)
                  Invitation(code, expires, key: ValueKey(code)),
                Text(
                  host.online
                      ? 'Only share this code with someone you trust. Ask them to choose “Enter a code”.'
                      : host.endpoints.isEmpty
                      ? host.remoteEnabled
                            ? 'Waiting for a network connection.'
                            : 'Waiting for a local network.'
                      : 'For local access, use the address below with this code.',
                ),
              ] else ...[
                const SizedBox(height: 8),
                Text(
                  host.devices.isEmpty
                      ? 'Get a new code to pair a device.'
                      : host.online
                      ? 'Ready for paired devices · Local and remote'
                      : host.remoteEnabled
                      ? 'Connecting to the relay…'
                      : 'Ready for paired devices · Local only',
                ),
              ],
              CheckboxListTile(
                value: host.permanently,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Pair permanently'),
                subtitle: Text(
                  host.permanently
                      ? 'The paired device can reconnect while hosting is on.'
                      : 'The paired device can connect only once.',
                ),
                onChanged: host.renewing
                    ? null
                    : (v) => host.renew(permanent: v),
              ),
              OutlinedButton.icon(
                onPressed: host.renewing ? null : host.renew,
                icon: const Icon(Icons.refresh),
                label: const Text('Get new pairing code'),
              ),
              const SizedBox(height: 6),
              const Text(
                'Changing the checkbox or getting a new code disconnects viewers and revokes all previous pairings.',
                style: TextStyle(fontSize: 13),
              ),
              if (host.endpoints.isNotEmpty)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Local connection'),
                  children: [
                    if (hostname case final name?) ...[
                      Row(
                        children: [
                          Expanded(child: SelectableText(name)),
                          CopyValue(name, 'Copy hostname'),
                        ],
                      ),
                      const Text(
                        'On a network with Bonjour, this name follows the Mac when its IP changes.',
                      ),
                      const Divider(),
                    ],
                    for (final endpoint in host.endpoints)
                      Row(
                        children: [
                          Expanded(child: SelectableText(endpoint)),
                          CopyValue(endpoint, 'Copy address'),
                        ],
                      ),
                    const Text('SHA-256 fingerprint'),
                    SelectableText(
                      host.pin.replaceAllMapped(
                        RegExp('.{4}'),
                        (m) => '${m[0]} ',
                      ),
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              if (host.notice != null) Text(host.notice!),
              if (host.devices.isNotEmpty) ...[
                const Divider(),
                Text(
                  host.permanently
                      ? 'Paired devices'
                      : 'Waiting for one connection',
                ),
                for (final item in host.devices.entries)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(item.value),
                    trailing: TextButton(
                      onPressed: () async {
                        try {
                          await host.revoke(item.key);
                        } catch (_) {
                          host.stop();
                          if (mounted) {
                            setState(
                              () => error = 'Hosting stopped. Could not save the change in Keychain.',
                            );
                          }
                        }
                      },
                      child: const Text('Revoke'),
                    ),
                  ),
              ],
            ],
            if (!phoneHost) ...[
              const Divider(height: 24),
              if (Platform.isMacOS ||
                  (!loading && source != portalDisplay && displays.isNotEmpty))
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Resume hosting automatically'),
                  subtitle: Text(
                    Platform.isMacOS
                        ? 'Resume when the app reopens or this Mac unlocks. Stop hosting turns this off.'
                        : 'Resume sharing this display when the app reopens or you unlock. Stop hosting turns this off.',
                  ),
                  value: host.running ? host.savedHost != null : remember,
                  onChanged: host.busy || host.waiting
                      ? null
                      : (value) {
                          setState(() => remember = value);
                          if (host.running) host.rememberHosting(value);
                        },
                ),
              if (Platform.isMacOS)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Keep capture ready'),
                  subtitle: const Text(
                    'Keep the sharing indicator on between visits so paired devices can reconnect without a new capture prompt. Stops on lock or Stop hosting. macOS may ask again when hosting resumes.',
                  ),
                  value: host.running
                      ? host.captureReady
                      : host.savedHost?.keepReady ?? keepReady,
                  onChanged: host.busy || host.waiting || host.connected != null
                      ? null
                      : (value) async {
                          setState(() {
                            keepReady = value;
                            error = null;
                          });
                          if (!host.running) return;
                          try {
                            await host.setKeepReady(value);
                          } catch (e) {
                            if (!mounted) return;
                            setState(
                              () => error = e is Problem ? e.message : 'Allow Screen Recording for ScreenRobin and try again.',
                            );
                          }
                        },
                ),
              if (control && !host.running || host.running && host.allowControl)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('File clipboard for trusted devices'),
                  subtitle: Text(
                    host.connected != null
                        ? 'Disconnect the viewer to change this setting.'
                        : 'Allow permanently paired controllers to copy selected files and paste files into this desktop without a local picker. One-time viewers still need approval.',
                  ),
                  value: host.fileClipboard,
                  onChanged: host.busy || host.connected != null
                      ? null
                      : (value) async {
                          try {
                            await host.setFileClipboard(value);
                          } catch (e) {
                            if (mounted) setState(() => error = explain(e));
                          }
                        },
                ),
              DesktopLoginItem(key: _login),
            ],
            if (!host.running && error == null && host.notice != null)
              Text(host.notice!),
            if (error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: host.busy ? null : () => Navigator.pop(context),
          child: Text(host.running ? 'Done' : 'Cancel'),
        ),
        if (host.running || host.waiting)
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xffffa4a9),
              foregroundColor: const Color(0xff360d18),
            ),
            onPressed: host.stop,
            child: const Text('Stop hosting'),
          ),
        if (!host.running)
          FilledButton(
            onPressed:
                host.busy ||
                    loading ||
                    !Platform.isMacOS && !phoneHost && source == null
                ? null
                : start,
            child: Text(
              host.busy
                  ? source == portalDisplay
                        ? 'Waiting for permission…'
                        : 'Starting…'
                  : host.waiting
                  ? 'Retry'
                  : 'Start hosting',
            ),
          ),
      ],
    ),
  );
}
