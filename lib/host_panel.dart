import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'hermes.dart';
import 'peer_host.dart';
import 'peer_signal.dart';
import 'pairing_widgets.dart';

class HostingBar extends StatelessWidget {
  const HostingBar(this.host, this.open, {super.key});
  final PeerHost host;
  final VoidCallback open;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (_, _) => host.running
        ? Material(
            color: const Color(0xff123c34),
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
                          host.connected == null
                              ? host.endpoint.startsWith('127.0.0.1:')
                                    ? 'Hosting'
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
  final addresses = <String, String>{};
  String? selected, error, source;
  Map<String, String> displays = {};
  bool control = false, loading = true, remote = true;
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
      if (!Platform.isMacOS && !phoneHost) {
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
        selected == null
            ? InternetAddress.loopbackIPv4
            : InternetAddress(selected!),
        remote: remote,
        control: control,
        source: source,
      );
    } on PlatformException {
      error = 'Screen sharing needs your approval. Please open this app and try again.';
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
                          ? 'Share Hermes Screens while this app is open. Your helper can watch but cannot control your iPhone or iPad.'
                          : 'Approve Android’s prompt to share an app or your screen. Your helper can watch but cannot control your phone.'
                    : 'Give the code only to someone you trust. Stop hosting when you’re finished.',
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Allow remote support'),
                subtitle: const Text(
                  'Connect by code over the internet. Turn off for local connections only.',
                ),
                value: remote,
                onChanged: host.busy ? null : (v) => setState(() => remote = v),
              ),
              if (loading)
                const LinearProgressIndicator()
              else if (selected == null)
                Text(
                  remote
                      ? 'Remote only · no private network available.'
                      : 'Connect to Wi-Fi or enable remote support.',
                )
              else if (addresses.length > 1)
                DropdownButtonFormField<String>(
                  initialValue: selected,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Local network'),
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
              if (!phoneHost)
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
                      : host.endpoint.startsWith('127.0.0.1:')
                      ? 'Waiting for an internet connection. Keep this window open.'
                      : 'For local access, use the address below with this code.',
                ),
              ] else if (host.devices.isEmpty)
                const Text(
                  'The code expired or was cancelled. Get a new code to pair.',
                ),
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
              if (!host.endpoint.startsWith('127.0.0.1:'))
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Local connection'),
                  children: [
                    SelectableText(host.endpoint),
                    CopyValue(host.endpoint, 'Copy address'),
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
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xffffa4a9),
              foregroundColor: const Color(0xff360d18),
            ),
            onPressed: host.stop,
            child: const Text('Stop hosting'),
          )
        else
          FilledButton(
            onPressed:
                host.busy ||
                    loading ||
                    (selected == null && !remote) ||
                    !Platform.isMacOS && !phoneHost && source == null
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
