import 'dart:io';

import 'package:flutter/material.dart';

import 'hermes.dart';
import 'peer_host.dart';
import 'peer_signal.dart';

class HostingBar extends StatelessWidget {
  const HostingBar(this.host, this.open, {super.key});
  final PeerHost host;
  final VoidCallback open;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (_, _) => host.running
        ? Material(
            color: const Color(0xff174941),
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
                        host.connected == null
                            ? 'Hosting · ${host.endpoint}'
                            : '${host.allowControl ? "Remote control allowed" : "Viewing"} · ${host.connected}',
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
  final addresses = <String, String>{};
  String? selected, error, source;
  Map<String, String> displays = {};
  bool control = false, loading = true;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      for (final network in await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      )) {
        for (final ip in network.addresses.where(privateNetwork)) {
          addresses[ip.address] = network.name;
        }
      }
      selected = addresses.keys.firstOrNull;
      if (!Platform.isMacOS) {
        try {
          displays = await hostDisplays();
          if (displays.length == 1) source = displays.keys.single;
        } catch (_) {
          error =
              'Cannot list displays. Check your screen sharing permissions.';
        }
      }
    } catch (_) {
      error = 'Could not read network interfaces.';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> start() async {
    setState(() => error = null);
    try {
      await host.start(
        InternetAddress(selected!),
        control: control,
        source: source,
      );
    } on SocketException {
      error =
          'Could not listen on this address. Check the network and port $peerPort.';
    } on Problem catch (e) {
      error = e.toString();
    } catch (_) {
      error = 'Could not start hosting. Check secure storage and privacy permissions.';
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (_, _) => AlertDialog(
      title: Text(host.running ? 'Hosting · WebRTC' : hostTitle),
      scrollable: true,
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!host.running) ...[
              if (!Platform.isMacOS)
                const Text(
                  'Share one display with a paired viewer on your private network. Stop hosting before leaving this computer unattended.',
                )
              else
                const Text(
                  'Share the main display with one paired viewer over your private network. Hosting stops when this Mac locks or sleeps, or when you quit the app.',
                ),
              const SizedBox(height: 18),
              if (loading)
                const LinearProgressIndicator()
              else if (selected == null)
                const Text(
                  'Connect to a private IPv4 LAN or VPN and reopen this panel.',
                )
              else
                DropdownButtonFormField<String>(
                  initialValue: selected,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Listen on'),
                  items: [
                    for (final item in addresses.entries)
                      DropdownMenuItem(
                        value: item.key,
                        child: Text('${item.key} · ${item.value}'),
                      ),
                  ],
                  onChanged: host.busy
                      ? null
                      : (v) => setState(() => selected = v),
                ),
              if (!Platform.isMacOS && !loading) ...[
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
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: control,
                onChanged: host.busy
                    ? null
                    : (v) => setState(() => control = v),
                title: const Text('Allow remote control'),
                subtitle: const Text(
                  'Paired viewers can use this computer’s mouse, keyboard and clipboard and request file transfers.',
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
              SelectableText(
                host.endpoint,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              if (host.connected case final viewer?)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(viewer),
                  trailing: TextButton(
                    onPressed: host.disconnect,
                    child: const Text('Disconnect'),
                  ),
                )
              else if (host.code case final code?) ...[
                const SizedBox(height: 12),
                const Text(
                  'On the other device choose Add server → Hermes Screens · WebRTC. Compare the fingerprint before pairing.',
                ),
                const SizedBox(height: 12),
                const Text('SHA-256 fingerprint'),
                SelectableText(
                  host.pin.replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} '),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                ),
                const SizedBox(height: 12),
                const Text('One-time code · valid for 2 minutes'),
                SelectableText(
                  code.replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} '),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 25),
                ),
                TextButton(
                  onPressed: host.cancelInvite,
                  child: const Text('Cancel invitation'),
                ),
              ] else
                TextButton.icon(
                  onPressed: host.invite,
                  icon: const Icon(Icons.add),
                  label: Text(
                    host.devices.isEmpty
                        ? 'Create pairing code'
                        : 'Pair another device',
                  ),
                ),
              if (host.notice != null) Text(host.notice!),
              if (host.devices.isNotEmpty) ...[
                const Divider(),
                const Text('Paired devices can reconnect while hosting is on.'),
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
        if (host.running)
          FilledButton(onPressed: host.stop, child: const Text('Stop hosting'))
        else
          FilledButton(
            onPressed:
                host.busy ||
                    selected == null ||
                    !Platform.isMacOS && source == null
                ? null
                : start,
            child: Text(
              host.busy
                  ? source == portalDisplay
                        ? 'Waiting for permission…'
                        : 'Starting…'
                  : 'Start hosting',
            ),
          ),
      ],
    ),
  );
}
