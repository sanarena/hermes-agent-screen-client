import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'ssh.dart';
import 'openclaw.dart';
import 'proxmox.dart';
import 'proxmox_picker.dart';
import 'host_panel.dart';
import 'peer_host.dart';
import 'peer_signal.dart';
import 'relay.dart';
import 'pairing_widgets.dart';
import 'ssh_viewer.dart';
import 'peer_desktop.dart';
import 'vnc_transport.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hermes.dart';
import 'design.dart';
import 'activity_view.dart';
import 'direct.dart';
import 'rdp.dart';
import 'phone_share.dart';
import 'library.dart';
import 'library_tools.dart';
import 'previews.dart';
import 'viewer.dart';
import 'desktop_switcher.dart';
import 'switcher.dart';
import 'screen_setup.dart';
import 'screen_art.dart';

const windows = MethodChannel('dev.hermesscreens/windows');
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isMacOS) {
    if (Platform.environment['SCREENROBIN_ACTIVITY_ONLY'] == '1') {
      final servers = await Library.activityServers(
        await SharedPreferences.getInstance(),
      );
      runApp(Screens.window(ActivityView(servers: servers)));
      return;
    }
    final item = await windows.invokeMapMethod<String, dynamic>('initial');
    if (item != null) {
      final server = Server(
        item['label'],
        Uri.parse(item['url']),
        item['pin'],
        () {},
        data: {'connectionId': item['connectionId']},
        device: item['device'] == null
            ? null
            : DirectDevice(
                DeviceKind.values.byName(item['device']),
                Uri.parse(item['url']),
                password: item['devicePassword'],
                keyAuth: item['keyAuth'] == true,
                via: item['via'],
                gateway: DirectDevice.readGateway(item['gateway']),
                username: item['deviceUser'] ?? '',
                signIn: RdpSignIn.saved(item['rdpSignIn']),
                fingerprint: item['pin'],
              ),
      )..locked = false;
      server.names[item['name']] = item['display'];
      server.setSwapButtons(item['name'], item['swapButtons'] == true);
      server.api.cookies.addAll(Map<String, String>.from(item['cookies']));
      server.api.plugin = item['plugin'];
      runApp(
        Screens.window(
          DesktopViewer(
            item['id'],
            server,
            item['name'],
            start: item['start'],
            watch: item['watch'],
          ),
        ),
      );
      return;
    }
  }
  runApp(
    Screens(
      Library(await SharedPreferences.getInstance()),
      trackWindow: Platform.isMacOS,
    ),
  );
}

class Screens extends StatelessWidget {
  final Library? library;
  final Widget? child;
  final bool trackWindow;
  const Screens(this.library, {super.key, this.trackWindow = false})
    : child = null;
  const Screens.window(this.child, {super.key})
    : library = null,
      trackWindow = false;
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'ScreenRobin',
    debugShowCheckedModeBanner: false,
    theme: screensTheme,
    home: child ?? Home(library!, trackWindow: trackWindow),
  );
}

class Home extends StatefulWidget {
  final Library library;
  final bool trackWindow;
  const Home(this.library, {super.key, this.trackWindow = false});
  @override
  State<Home> createState() => _HomeState();
}

typedef _Screen = ({Server server, String name});

class _Tab {
  final Server server;
  final String profile;
  bool watch;
  final bool start;
  int connectRevision = 0;
  final still = ValueNotifier<Uint8List?>(null);
  final String? previewId;
  String status = 'Connecting';
  _Tab(this.server, this.profile, this.watch, this.start)
    : previewId = server.direct ? server.previewId : null;
}

class _HomeState extends State<Home> {
  final tabs = <_Tab>[];
  _Tab? selected;
  bool get viewing => selected != null;
  bool libraryVisible = true;
  void visibility(bool visible) {
    if (mounted && libraryVisible != visible) {
      setState(() => libraryVisible = visible);
      if (visible && !viewing) unawaited(refresh(full: false));
    }
  }

  Future<void> watchVisibility() async {
    windows.setMethodCallHandler((call) async {
      if (call.method == 'swapButtons') {
        final data = call.arguments as Map;
        final String id = data['id'];
        for (final s in lib.servers) {
          final prefix = '${s.key}/';
          if (id.startsWith(prefix)) {
            s.setSwapButtons(
              id.substring(prefix.length),
              data['value'] as bool,
            );
            break;
          }
        }
      }
      if (call.method == 'deviceFrame' && showPreviews) {
        final data = call.arguments as Map;
        final id = data['id'];
        final host = lib.servers
            .where((s) => s.direct && s.previewId == id)
            .firstOrNull;
        if (host == null) return;
        if (data['bytes'] == null) {
          previews.disconnected(host);
        } else {
          previews.frame(
            host,
            id,
            data['bytes'],
            DateTime.fromMillisecondsSinceEpoch(data['taken']),
          );
        }
      }
      if (call.method == 'favorite') quick(call.arguments);
      if (call.method == 'openScreens' && mounted) {
        final ids = List<String>.from(call.arguments);
        setState(() {
          nativeOpen
            ..clear()
            ..addAll(ids);
        });
      }
      if (call.method == 'search') find();
      if (call.method == 'visibility') visibility(call.arguments as bool);
    });
    try {
      if (Platform.isMacOS) {
        visibility(await windows.invokeMethod<bool>('visible') ?? true);
        if (restore) {
          pending.addAll(
            await windows.invokeListMethod<String>('restore') ?? [],
          );
        }
      } else if (Platform.isIOS) {
        final id = await windows.invokeMethod<String>('ready');
        if (id != null) quick(id);
      }
      if (mounted) monitor();
    } on MissingPluginException {
      // No native window in widget tests.
    }
  }

  late bool restore = lib.prefs.getBool('restoreOpen') ?? true;
  late bool alerts = lib.prefs.getBool('agentAlerts') ?? false;
  bool get native => widget.trackWindow || Platform.isIOS;
  MethodChannel get notifications => native ? windows : hostPlatform;
  int releaseRevision = 0;
  final pending = <String>{};
  final alerted = <String>{};
  String? lastStars, requested;
  void saveTabs() {
    if (widget.trackWindow) return;
    lib.prefs.setStringList('openScreens', [
      for (final t in tabs)
        if (!t.server.direct) '${t.server.key}/${t.profile}',
    ]);
  }

  void quick(String id) {
    requested = id;
    monitor();
  }

  void monitor() {
    if (!mounted) return;
    final stars = <Map<String, String>>[];
    for (final s in lib.servers) {
      final ids = {...s.stars, ...s.running};
      for (final n in ids) {
        final id = '${s.key}/$n';
        if (s.stars.contains(n)) {
          stars.add({'title': s.names[n] ?? n, 'host': source(s), 'id': id});
        }
        if (s.locked || !s.fresh) continue;
        final explicit = requested == id && s.stars.contains(n);
        if (explicit ||
            !s.direct && pending.contains(id) && s.running.contains(n)) {
          if (explicit) requested = null;
          pending.remove(id);
          unawaited(open(s, n, watch: !explicit, restoring: !explicit));
        }
      }
      if (!s.fresh || s.locked) continue;
      alerted.removeWhere(
        (id) =>
            id.startsWith('${s.key}/') &&
            !s.api.waiting.contains(id.substring(s.key.length + 1)),
      );
      for (final n in s.api.waiting) {
        if (!alerts || !alerted.add('${s.key}/$n')) continue;
        final msg = '${s.names[n] ?? n} · ${source(s)}';
        unawaited(
          notifications.invokeMethod<void>('alert', msg).catchError((_) {}),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$msg needs your attention'),
            action: SnackBarAction(
              label: 'View',
              onPressed: () => open(s, n, watch: true),
            ),
          ),
        );
      }
    }
    if (native && stars.toString() != lastStars) {
      lastStars = stars.toString();
      unawaited(windows.invokeMethod<void>('favorites', stars));
    }
  }

  void handBackAll() {
    if (widget.trackWindow) {
      unawaited(windows.invokeMethod<void>('handBackAll'));
    }
    setState(() => releaseRevision++);
  }

  final hostService = PeerHost();
  bool phoneSharing = false;
  void updatePhoneSharing() {
    if (mounted && phoneSharing != hostService.running) {
      setState(() => phoneSharing = hostService.running);
    }
  }

  void openHost() => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => HostPanel(hostService),
  );
  PhoneShare? activeShare;
  bool sharingAppOnly = false;

  void continueSharing(PhoneShare share, bool appOnly) {
    share.status = (message) {
      if (!mounted || !identical(activeShare, share) || !share.ended) return;
      setState(() => activeShare = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    };
    setState(() {
      activeShare = share;
      sharingAppOnly = appOnly;
    });
  }

  Future<void> sharePhone() => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => SharePhone(onContinue: continueSharing),
  );

  Future<void> setup([Server? server]) async {
    final refreshServer = await showDialog<bool>(
      context: context,
      builder: (_) => ScreenSetup(
        host: server == null ? null : source(server),
        unavailable: server?.screenSupport == ScreenSupport.unsupported,
      ),
    );
    if (refreshServer == true && mounted) await server?.refresh();
  }

  void shortcuts() => showDialog<void>(
    context: context,
    builder: (_) => LibraryShortcuts(apple: Platform.isMacOS || Platform.isIOS),
  );

  Widget actions() => PopupMenuButton<String>(
    tooltip: 'Session options',
    icon: const Icon(Icons.more_vert_rounded, color: muted),
    onSelected: (key) async {
      if (key == 'pair') await byCode();
      if (key == 'manage') await manageConnections();
      if (key == 'share') await sharePhone();
      if (key == 'host') openHost();
      if (key == 'setup') await setup();
      if (key == 'shortcuts') shortcuts();
      if (key == 'release') handBackAll();
      if (key == 'restore') {
        setState(() => restore = !restore);
        lib.prefs.setBool('restoreOpen', restore);
        if (!restore) pending.clear();
      }
      if (key == 'alerts') {
        final ok =
            !alerts &&
            await notifications
                    .invokeMethod<bool>('allowAlerts')
                    .catchError((_) => false) ==
                true;
        if (!mounted) return;
        if (!ok && !alerts) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Allow notifications in system settings.'),
            ),
          );
        }
        setState(() => alerts = ok);
        lib.prefs.setBool('agentAlerts', alerts);
        monitor();
      }
    },
    itemBuilder: (_) => [
      const PopupMenuItem(value: 'pair', child: Text('Enter a code')),
      if (lib.servers.isNotEmpty)
        const PopupMenuItem(value: 'manage', child: Text('Edit connections')),
      CheckedPopupMenuItem(
        value: 'restore',
        checked: restore,
        child: const Text('Reopen screens in Watch'),
      ),
      CheckedPopupMenuItem(
        value: 'alerts',
        checked: alerts,
        child: const Text('Agent attention alerts'),
      ),
      if (canHostDesktop && activeShare == null)
        PopupMenuItem(value: 'host', child: Text(hostTitle)),
      if (Platform.isIOS && activeShare == null && !phoneSharing)
        const PopupMenuItem(value: 'share', child: Text('Local iOS broadcast')),
      if (!phoneHost)
        const PopupMenuItem(
          value: 'shortcuts',
          child: Text('Keyboard shortcuts'),
        ),
      const PopupMenuItem(value: 'setup', child: Text('Agent Screen setup')),
      const PopupMenuDivider(),
      const PopupMenuItem(
        value: 'release',
        child: Text('Hand back all screens'),
      ),
    ],
  );
  void showTab(_Tab? tab) {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => selected = tab);
    if (tab == null) unawaited(refresh(full: false));
  }

  void removeTab(_Tab tab, String? issue) {
    if (!mounted) return;
    setState(() {
      tabs.remove(tab);
      if (tab.server.direct) previews.disconnected(tab.server);
      tab.still.dispose();
      if (tab.server.device?.kind.viewOnly == true) {
        tab.server.device!.password = null;
        tab.server.locked = true;
      }
      saveTabs();
      if (selected == tab) selected = tabs.lastOrNull;
    });
    if (issue != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(issue)));
    }
    unawaited(tab.server.refresh(full: false));
  }

  Library get lib => widget.library;
  final search = TextEditingController();
  final focus = FocusNode();
  bool all = false, favorites = false;
  final scroll = ScrollController();
  bool reloading = false;
  late LibraryOrder order =
      LibraryOrder.values
          .where((o) => o.name == lib.prefs.getString('libraryOrder'))
          .firstOrNull ??
      LibraryOrder.suggested;
  late final recent =
      lib.prefs.getStringList('libraryRecent')?.toList() ?? <String>[];
  final nativeOpen = <String>{};
  final opening = <String>{};
  String screenId(Server server, String name) => '${server.key}/$name';
  String historyId(Server server, String name) =>
      digest(screenId(server, name));
  void remember(Server server, String name) {
    final id = historyId(server, name);
    if (recent.firstOrNull == id) return;
    recent
      ..remove(id)
      ..insert(0, id);
    if (recent.length > 60) recent.removeRange(60, recent.length);
    lib.prefs.setStringList('libraryRecent', recent);
    if (mounted && order == LibraryOrder.recent) setState(() {});
  }

  void top() {
    if (scroll.hasClients && scroll.offset > 0) scroll.jumpTo(0);
  }

  void resetFilters() {
    top();
    setState(() {
      search.clear();
      favorites = false;
      all = false;
    });
  }

  void find() {
    if (lib.servers.isEmpty) return;
    top();
    focus.requestFocus();
    search.selection = TextSelection(
      baseOffset: 0,
      extentOffset: search.text.length,
    );
  }

  Widget sortMenu() => LibrarySort(
    order,
    (value) {
      top();
      setState(() => order = value);
      lib.prefs.setString('libraryOrder', value.name);
    },
    recent.isEmpty
        ? null
        : () {
            final previous = recent.toList();
            setState(recent.clear);
            lib.prefs.remove('libraryRecent');
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  content: const Text('Recent history cleared.'),
                  action: SnackBarAction(
                    label: 'Undo',
                    onPressed: () {
                      if (!mounted) return;
                      setState(() {
                        recent.addAll(
                          previous
                              .where((id) => !recent.contains(id))
                              .take(60 - recent.length),
                        );
                      });
                      lib.prefs.setStringList('libraryRecent', recent);
                    },
                  ),
                ),
              );
          },
  );
  late final Timer timer;
  late final AppLifecycleListener life;
  @override
  void initState() {
    super.initState();
    if (phoneHost) {
      hostService.addListener(updatePhoneSharing);
      hostService.approveFiles = (mode, plan, canceled) async {
        if (!mounted ||
            WidgetsBinding.instance.lifecycleState !=
                AppLifecycleState.resumed) {
          return false;
        }
        final (title, details, accept) = switch (mode) {
          'receiveClipboard' => (
            'Share your clipboard?',
            'The connected viewer will receive the current text or media on your clipboard once. Check that it contains nothing private.',
            'Share once',
          ),
          'sendClipboard' => (
            'Replace your clipboard?',
            'The connected viewer wants to put text or media on your clipboard. This replaces the current item.',
            'Accept once',
          ),
          _ when plan == null => (
            'Choose what to share?',
            'The connected viewer requests ${mode == "receiveFolder" ? "a folder" : "files"}. Only items you select will be sent.',
            'Choose',
          ),
          _ => (
            'Receive files?',
            'The connected viewer wants to send ${plan.entries.length} items (${(plan.size / 1048576).toStringAsFixed(1)} MiB). You choose where to save them.',
            'Receive',
          ),
        };
        final navigator = Navigator.of(context, rootNavigator: true);
        final prompt = DialogRoute<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: Text(details),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Decline'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(accept),
              ),
            ],
          ),
        );
        unawaited(
          canceled.then((_) {
            if (navigator.mounted && prompt.isActive) {
              navigator.removeRoute(prompt);
            }
          }),
        );
        return await navigator.push(prompt) ?? false;
      };
    }
    if (widget.trackWindow || pcDesktop) {
      hostService.initializeDesktop(lib.prefs);
    }
    if (!widget.trackWindow && restore) {
      pending.addAll(lib.prefs.getStringList('openScreens') ?? []);
    }
    if (native) unawaited(watchVisibility());
    lib.addListener(monitor);
    WidgetsBinding.instance.addPostFrameCallback((_) => monitor());
    trackPreviews();
    lib.addListener(trackPreviews);
    timer = Timer.periodic(const Duration(seconds: 25), (_) {
      if ((libraryVisible || alerts) &&
          (!phoneHost ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed) &&
          (!viewing || alerts)) {
        refresh(full: false);
      }
    });
    life = AppLifecycleListener(
      onResume: () {
        if ((libraryVisible || alerts) && !viewing) refresh(full: false);
      },
    );
  }

  @override
  void dispose() {
    hostService.dispose();
    final share = activeShare;
    activeShare = null;
    share?.close();
    for (final tab in tabs) {
      tab.still.dispose();
    }
    lib.removeListener(monitor);
    if (native) {
      windows.setMethodCallHandler(null);
    }
    lib.removeListener(trackPreviews);
    previews.dispose();
    timer.cancel();
    life.dispose();
    focus.dispose();
    scroll.dispose();
    search.dispose();
    super.dispose();
  }

  Future<void> refresh({bool full = true}) async {
    await Future.wait(
      lib.servers.map((s) => s.locked ? s.prepare() : s.refresh(full: full)),
    );
  }

  Future<void> byCode() async {
    final server = await showDialog<Server>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RemotePair(lib),
    );
    if (mounted && server != null) await open(server, Server.desktop);
  }

  Future<Server?> signin([Server? existing]) async {
    if (existing?.restoringPassword != null) {
      await existing!.restoringPassword;
      if (!mounted || existing.removed) return null;
    }
    final added = await showDialog<Server>(
      context: context,
      barrierDismissible: false,
      builder: (_) => existing != null && relayId(existing.url) != null
          ? RemotePair(lib, existing: existing)
          : Login(lib, existing),
    );
    if (mounted && existing == null && added != null && added.direct) {
      await open(added, Server.desktop);
    }
    return added;
  }

  Future<void> open(
    Server s,
    String name, {
    bool watch = false,
    bool restoring = false,
  }) async {
    final id = screenId(s, name);
    if (!opening.add(id)) return;
    try {
      await openOnce(s, name, watch: watch, restoring: restoring);
    } finally {
      opening.remove(id);
    }
  }

  Future<void> openOnce(
    Server s,
    String name, {
    required bool watch,
    required bool restoring,
  }) async {
    if (s.locked && s.restoringPassword != null) {
      await s.restoringPassword;
      if (!mounted || s.removed) return;
    }
    if (s.locked &&
        Platform.isMacOS &&
        s.device?.kind.viewOnly == true &&
        await windows.invokeMethod<bool>('using', s.key) == true) {
      await windows.invokeMethod<void>('focus', '${s.key}/$name');
      return;
    }
    if (!mounted) return;
    if (s.device?.via != null) {
      final jump = lib.gateway(s.device!.via);
      if (jump == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Edit this connection to select an available SSH gateway.',
            ),
          ),
        );
        return;
      }
      await jump.restoringPassword;
      if (!mounted ||
          jump.removed ||
          (jump.locked && await signin(jump) == null)) {
        return;
      }
      if (!mounted || jump.removed || s.removed) return;
      s.device!.gateway = jump.device;
    }
    if (s.locked && await signin(s) == null) return;
    if (s.device?.kind.viewOnly == true) watch = true;
    if (!mounted || s.unavailable(name) != null) return;
    if (Platform.isMacOS) {
      try {
        final opened = await windows.invokeMethod<bool>('open', {
          'id': '${s.key}/$name',
          'swapButtons': s.swapsButtons(name),
          'previews': showPreviews,
          'url': s.endpoint,
          'serverKey': s.key,
          if (s.connectionId != null) 'connectionId': s.connectionId,
          'switcherHost': switcherHost(s),
          if (s.direct) 'device': s.device!.kind.name,
          if (s.direct) 'deviceUser': s.device!.username,
          if (s.direct) 'previewID': s.previewId,
          if (s.device?.usesSshLogin == true) 'keyAuth': s.device!.keyAuth,
          if (s.device?.via != null) ...{
            'via': s.device!.via,
            'gateway': s.device!.gateway!.gatewayParams(),
          },
          if (s.device?.kind == DeviceKind.rdp)
            'rdpSignIn': s.device!.signIn.name,
          if (s.direct && !s.device!.interactive)
            'devicePassword': s.device!.password,
          'name': name,
          'label': s.label,
          'title': s.direct
              ? '${s.label} · ${switcherHost(s)}'
              : '${s.names[name] ?? name}  ·  ${source(s)}',
          'display': s.names[name] ?? name,
          'pin': s.pin,
          'plugin': s.api.plugin,
          'cookies': s.api.cookies,
          'start': !s.direct && !s.running.contains(name),
          'watch': watch,
        });
        if (opened == true) {
          if (!restoring) remember(s, name);
          if (s.device?.kind.viewOnly == true) {
            s.device!.password = null;
            s.locked = true;
          }
          return;
        }
      } on MissingPluginException {
        /* The widget test runner has no native windows. */
      }
    }
    if (!mounted) return;
    final tab =
        tabs.where((t) => t.server == s && t.profile == name).firstOrNull ??
        _Tab(s, name, watch, !s.direct && !s.running.contains(name));
    if (!tabs.contains(tab)) {
      tabs.add(tab);
      saveTabs();
    } else if (!watch && !restoring) {
      // Explicitly opening a restored Watch tab must also request control.
      tab.watch = false;
      tab.connectRevision++;
    }
    if (restoring) {
      setState(() {});
      return;
    }
    remember(s, name);
    showTab(tab);
  }

  Future<void> manageConnections() async {
    final server = await showDialog<Server>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Edit connections'),
        children: [
          for (final s in lib.servers)
            ListTile(
              title: Text(s.label),
              subtitle: Text(
                relayId(s.url) != null
                    ? 'Remote support'
                    : [
                        if (s.account.isNotEmpty) s.account,
                        s.endpoint,
                      ].join(' · '),
              ),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () => Navigator.pop(c, s),
            ),
        ],
      ),
    );
    if (server != null && mounted) await edit(server);
  }

  Future<void> edit(Server s) async {
    await s.restoringPassword;
    final active = await inUse(s);
    if (!mounted || s.removed) return;
    final result = await showDialog<Server>(
      context: context,
      barrierDismissible: false,
      builder: (_) => relayId(s.url) != null
          ? RemotePair(lib, existing: s, editing: true, active: active)
          : Login(lib, s, editing: true, active: active),
    );
    if (!mounted || result == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          result.temporary
              ? 'Secure storage unavailable. Sign-in lasts until quit.'
              : active
              ? 'Saved. Reopen the viewer to use the changes.'
              : 'Connection saved.',
        ),
      ),
    );
  }

  Future<bool> inUse(Server s) async {
    bool using = tabs.any((t) => t.server == s);
    if (native && Platform.isMacOS) {
      try {
        using =
            using || await windows.invokeMethod<bool>('using', s.key) == true;
      } on MissingPluginException {
        /* No native window in widget tests. */
      }
    }
    return using;
  }

  Future<void> forget(Server s) async {
    if (lib.inUse(s)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Choose another gateway for the desktops using this SSH connection first.',
          ),
        ),
      );
      return;
    }
    final using = await inUse(s);
    if (!mounted) return;
    if (using) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Disconnect this server’s screens first.'),
        ),
      );
      return;
    }
    if (await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(
              'Forget ${s.label}${s.account.isEmpty ? '' : ' · ${s.account}'}?',
            ),
            content: const Text(
              'Sign out and remove this server and its saved screens from this device.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Forget server'),
              ),
            ],
          ),
        ) ==
        true) {
      if (!mounted || s.removed) return;
      for (final name in {...s.names.keys, ...s.running}) {
        recent.remove(historyId(s, name));
      }
      lib.prefs.setStringList('libraryRecent', recent);
      lib.remove(s);
    }
  }

  List<String> visible(Server s) {
    final q = search.text.trim().toLowerCase();
    final words = q.split(RegExp(r'\s+'));
    final kind = s.device?.kind;
    final address = relayId(s.url) != null
        ? 'relay remote support'
        : s.url.authority;
    final details =
        '${s.label} ${s.account} $address ${kind?.label ?? "Hermes"} ${kind?.name ?? ""} ${s.url.scheme}'
            .toLowerCase();
    final names =
        {
              ...s.running,
              if (s.direct || all || favorites || q.isNotEmpty) ...s.names.keys,
            }
            .where(
              (n) =>
                  (!favorites || s.stars.contains(n)) &&
                  words.every(
                    '$n ${s.names[n] ?? ""} $details'.toLowerCase().contains,
                  ),
            )
            .toList();
    int rank(String n) =>
        (s.stars.contains(n) ? 0 : 2) + (s.running.contains(n) ? 0 : 1);
    names.sort(
      (a, b) => rank(a) == rank(b) ? a.compareTo(b) : rank(a) - rank(b),
    );
    return names;
  }

  late bool combined = lib.prefs.getBool('combineServers') ?? true;
  bool get merging => combined && lib.servers.length > 1;
  String source(Server s) =>
      lib.servers.any((other) => other != s && other.label == s.label)
      ? relayId(s.url) == null
            ? [if (s.account.isNotEmpty) s.account, s.url.authority].join(' · ')
            : '${s.label} · ${lib.servers.indexOf(s) + 1}'
      : s.label;

  String switcherHost(Server s) => s.direct
      ? [if (s.account.isNotEmpty) s.account, s.device!.kind.label].join(' · ')
      : source(s);

  List<_Screen> screens(Iterable<Server> servers) {
    final list = [
      for (final server in servers)
        for (final name in visible(server)) (server: server, name: name),
    ];
    if (merging || order != LibraryOrder.suggested) {
      final ranks = {for (var i = 0; i < recent.length; i++) recent[i]: i};
      final recencies = <_Screen, int>{};
      int recency(_Screen e) => recencies.putIfAbsent(
        e,
        () => ranks[historyId(e.server, e.name)] ?? 61,
      );
      String label(_Screen item) =>
          (item.server.names[item.name] ?? item.name).toLowerCase();
      int priority(_Screen item) =>
          (item.server.running.contains(item.name) ? 0 : 4) +
          (item.server.locked ? 2 : 0) +
          (item.server.stars.contains(item.name) ? 0 : 1);
      list.sort((a, b) {
        final rank = switch (order) {
          LibraryOrder.suggested => priority(a).compareTo(priority(b)),
          LibraryOrder.recent => recency(a).compareTo(recency(b)),
          LibraryOrder.name => 0,
          LibraryOrder.server => source(
            a.server,
          ).toLowerCase().compareTo(source(b.server).toLowerCase()),
        };
        if (rank != 0) return rank;
        final name = label(a).compareTo(label(b));
        if (name != 0) return name;
        final server = source(a.server).compareTo(source(b.server));
        return server != 0 ? server : a.name.compareTo(b.name);
      });
    }
    return list;
  }

  bool hasPreview(_Screen item) =>
      showPreviews &&
      (item.server.direct ||
          (!item.server.locked && item.server.running.contains(item.name)));
  List<Server> get orderedServers {
    final servers = lib.servers.toList();
    if (order == LibraryOrder.server) {
      servers.sort(
        (a, b) => source(a).toLowerCase().compareTo(source(b).toLowerCase()),
      );
    }
    return servers;
  }

  void first() {
    final groups = merging
        ? [lib.servers]
        : [
            for (final s in orderedServers) [s],
          ];
    for (final group in groups) {
      final entries = screens(group)
          .where((item) => item.server.unavailable(item.name) == null)
          .toList();
      if (entries.isEmpty) continue;
      final item = order == LibraryOrder.suggested
          ? entries.firstWhere(hasPreview, orElse: () => entries.first)
          : entries.first;
      open(item.server, item.name);
      return;
    }
  }

  late bool showSwitcher = lib.prefs.getBool('showSwitcher') ?? true;
  void toggleSwitcher() {
    setState(() => showSwitcher = !showSwitcher);
    lib.prefs.setBool('showSwitcher', showSwitcher);
  }

  Widget switcher() => ListenableBuilder(
    listenable: lib,
    builder: (_, _) => ScreenStrip(
      [
        for (final tab in tabs)
          ScreenTab(
            tab,
            tab.server.names[tab.profile] ?? tab.profile,
            switcherHost(tab.server),
            () {
              remember(tab.server, tab.profile);
              showTab(tab);
            },
            status: tab.status,
            preview: !showPreviews
                ? null
                : tab.server.direct
                ? ValueListenableBuilder<Uint8List?>(
                    valueListenable: tab.still,
                    builder: (_, bytes, _) => bytes == null
                        ? noThumbnail
                        : Image.memory(
                            bytes,
                            fit: BoxFit.contain,
                            gaplessPlayback: true,
                          ),
                  )
                : PreviewSurface(
                    tab.server,
                    tab.profile,
                    previews,
                    revision,
                    key: ValueKey(('tab', tab.server, tab.profile)),
                    miniature: true,
                    fallback: noThumbnail,
                  ),
          ),
      ],
      selected,
      () => showTab(null),
    ),
  );

  ValueChanged<Uint8List>? thumbnailFor(_Tab tab) {
    if (!showPreviews || !showSwitcher || !tab.server.direct) return null;
    return (bytes) {
      if (mounted && showPreviews && showSwitcher && tabs.contains(tab)) {
        tab.still.value = bytes;
      }
    };
  }

  Future<void> Function(Uint8List, DateTime)? previewFor(_Tab tab) {
    if (!showPreviews || !tab.server.direct) return null;
    return (bytes, taken) async {
      if (mounted && showPreviews && tabs.contains(tab)) {
        previews.frame(tab.server, tab.previewId!, bytes, taken);
      }
    };
  }

  @override
  Widget build(BuildContext context) {
    Widget page(Object id, bool active, Widget child) => Offstage(
      key: ObjectKey(id),
      offstage: !active,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(excluding: !active, child: child),
      ),
    );
    return ColoredBox(
      color: bg,
      child: Column(
        children: [
          if (canHostDesktop) HostingBar(hostService, openHost),
          if (activeShare case final share?)
            SharingBar(share: share, appOnly: sharingAppOnly),
          Expanded(
            key: const ValueKey('workspace'),
            child: MediaQuery.removePadding(
              removeTop: activeShare != null || phoneSharing,
              context: context,
              removeBottom: tabs.isNotEmpty && showSwitcher,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  page(
                    lib,
                    !viewing,
                    TickerMode(
                      enabled: libraryVisible,
                      child: libraryView(context),
                    ),
                  ),
                  for (final tab in tabs)
                    page(
                      tab,
                      selected == tab,
                      tab.server.ssh
                          ? SshViewer(
                              tab.server,
                              selected: selected == tab,
                              showSwitcher: showSwitcher,
                              toggleSwitcher: toggleSwitcher,
                              library: () => showTab(null),
                              onClose: () => removeTab(tab, null),
                              thumbnail: thumbnailFor(tab),
                              libraryPreview: previewFor(tab),
                              status: (value) {
                                if (mounted && tabs.contains(tab)) {
                                  if (value == 'Disconnected') {
                                    previews.disconnected(tab.server);
                                  }
                                  setState(() => tab.status = value);
                                }
                              },
                            )
                          : Viewer(
                              tab.server,
                              tab.profile,
                              selected: selected == tab,
                              thumbnail: thumbnailFor(tab),
                              libraryVisible: !viewing && libraryVisible,
                              libraryPreview: previewFor(tab),
                              handBackAll: handBackAll,
                              releaseRevision: releaseRevision,
                              onStatus: (s) {
                                if (mounted && tab.server.direct && !s.active) {
                                  previews.disconnected(tab.server);
                                }
                                if (mounted && s.status != tab.status) {
                                  setState(() => tab.status = s.status);
                                }
                              },
                              showSwitcher: showSwitcher,
                              toggleSwitcher: toggleSwitcher,
                              library: () => showTab(null),
                              watch: tab.watch,
                              connectRevision: tab.connectRevision,
                              start: tab.start,
                              onClose: (issue) => removeTab(tab, issue),
                            ),
                    ),
                ],
              ),
            ),
          ),
          if (tabs.isNotEmpty &&
              showSwitcher &&
              MediaQuery.viewInsetsOf(context).bottom == 0)
            switcher(),
        ],
      ),
    );
  }

  final previews = PreviewCache();
  void trackPreviews() => previews.track(lib.servers);
  int revision = 0;
  late bool showPreviews = lib.prefs.getBool('showPreviews') ?? true;
  Future<void> reload() async {
    if (reloading || !mounted) return;
    setState(() {
      revision++;
      reloading = true;
    });
    try {
      await refresh();
    } finally {
      if (mounted) setState(() => reloading = false);
    }
  }

  void togglePreviews() {
    setState(() => showPreviews = !showPreviews);
    lib.prefs.setBool('showPreviews', showPreviews);
    if (!showPreviews) {
      previews.clear();
      for (final tab in tabs) {
        tab.still.value = null;
      }
    }
    if (widget.trackWindow) {
      unawaited(windows.invokeMethod<void>('previews', showPreviews));
    }
  }

  Widget libraryView(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final small =
        width < 750 || MediaQuery.textScalerOf(context).scale(16) > 20;
    final margin = small ? 16.0 : 32.0;
    final available = width.clamp(0, 1280) - 2 * margin;
    final columns = (available / 288).floor().clamp(1, 4);
    return PopScope(
      canPop: viewing || (search.text.isEmpty && !favorites && !all),
      onPopInvokedWithResult: (popped, result) {
        if (popped || viewing) return;
        focus.unfocus();
        if (search.text.isNotEmpty) {
          setState(search.clear);
        } else {
          resetFilters();
        }
      },
      child: CallbackShortcuts(
        bindings: {
          for (final meta in [false, true]) ...{
            for (final key in [
              LogicalKeyboardKey.keyK,
              LogicalKeyboardKey.keyF,
            ])
              SingleActivator(key, meta: meta, control: !meta): find,
            SingleActivator(
              LogicalKeyboardKey.keyN,
              meta: meta,
              control: !meta,
            ): () =>
                signin(),
            SingleActivator(
              LogicalKeyboardKey.keyR,
              meta: meta,
              control: !meta,
            ): reload,
            SingleActivator(
              LogicalKeyboardKey.keyJ,
              meta: meta,
              control: !meta,
            ): byCode,
          },
          const SingleActivator(LogicalKeyboardKey.f1): shortcuts,
          const SingleActivator(LogicalKeyboardKey.f5): reload,
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (search.text.isEmpty && !focus.hasFocus) resetFilters();
            search.clear();
            focus.unfocus();
            setState(() {});
          },
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            body: DecoratedBox(
              decoration: libraryLight,
              child: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1280),
                    child: ListenableBuilder(
                      listenable: lib,
                      builder: (context, _) => RefreshIndicator(
                        onRefresh: reload,
                        child: ListView(
                          controller: scroll,
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: EdgeInsets.fromLTRB(
                            margin,
                            small ? 14 : 28,
                            margin,
                            32,
                          ),
                          children: [
                            header(small),
                            if (lib.servers.isEmpty) ...[
                              LibraryStart(
                                shortcuts: phoneHost ? null : shortcuts,
                                add: signin,
                                pair: byCode,
                                share: canHostDesktop && activeShare == null
                                    ? openHost
                                    : null,
                                shareLabel: hostService.running
                                    ? 'Manage sharing'
                                    : hostTitle,
                                setup: () => setup(),
                                local:
                                    Platform.isIOS &&
                                        activeShare == null &&
                                        !phoneSharing
                                    ? sharePhone
                                    : null,
                              ),
                            ] else ...[
                              SizedBox(height: small ? 16 : 24),
                              searchBar(small),
                              if (lib.servers.length > 1 ||
                                  lib.servers.any((s) => !s.direct))
                                organization(),
                              ...libraryResults(columns, small),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> libraryResults(int columns, bool small) {
    final filtering = search.text.trim().isNotEmpty || favorites;
    final found = screens(lib.servers);
    if (filtering && found.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 30),
          child: Column(
            children: [
              Icon(
                favorites
                    ? Icons.star_outline_rounded
                    : Icons.search_off_rounded,
                size: 36,
                color: muted,
              ),
              const SizedBox(height: 10),
              Text(
                search.text.trim().isEmpty
                    ? 'No starred screens yet'
                    : favorites
                    ? 'No matching starred screens'
                    : 'No matching screens',
                style: heading,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                search.text.trim().isEmpty
                    ? 'Use the star on a screen to keep it here.'
                    : 'Try another name, address or protocol.',
                textAlign: TextAlign.center,
                style: caption,
              ),
              const SizedBox(height: 12),
              OutlinedButton(
                onPressed: resetFilters,
                child: const Text('Reset filters'),
              ),
            ],
          ),
        ),
      ];
    }
    final groups = <Server, List<_Screen>>{};
    for (final item in found) {
      (groups[item.server] ??= []).add(item);
    }
    final servers = orderedServers.where(
      (s) => !filtering || groups.containsKey(s),
    );
    if (merging) {
      return [
        for (final s in servers) ...serverNotices(s, small),
        ...results(found, columns),
      ];
    }
    return [
      for (final s in servers) ...group(s, columns, small, groups[s] ?? []),
    ];
  }

  Widget header(bool small) {
    final total = lib.servers
        .where((s) => s.fresh && !s.locked)
        .fold<int>(0, (n, s) => n + s.running.length);
    final servers = lib.servers.length;
    return Row(
      children: [
        CustomPaint(
          size: Size.square(small ? 36 : 43),
          painter: const ScreenMark(),
        ),
        SizedBox(width: small ? 10 : 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  'ScreenRobin',
                  style: TextStyle(
                    fontSize: small ? 20 : 25,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -.8,
                  ),
                ),
              ),
              if (servers != 0) ...[
                const SizedBox(height: 2),
                Text(
                  [
                    if (total > 0 && (!small || servers > 1)) '$total running',
                    '$servers ${servers == 1 ? "server" : "servers"}',
                  ].join('  ·  '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: caption,
                ),
              ],
            ],
          ),
        ),
        if (servers > 0) ...[
          if (!small) ...[
            const SizedBox(width: 16),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 15,
                ),
                backgroundColor: panel,
              ),
              onPressed: byCode,
              icon: const Icon(Icons.pin_outlined, size: 19),
              label: const Text('Enter a code'),
            ),
            const SizedBox(width: 12),
          ],
          if (canHostDesktop &&
              activeShare == null &&
              (!small || MediaQuery.sizeOf(context).width >= 380))
            IconButton(
              tooltip: hostTitle,
              onPressed: openHost,
              icon: const Icon(Icons.screen_share_outlined, size: 21),
            ),
          if (!small) refreshButton(),
          actions(),
          SizedBox(width: small ? 3 : 12),
          if (small)
            IconButton.filled(
              tooltip: 'Add server',
              onPressed: signin,
              icon: const Icon(Icons.add, color: bg),
            )
          else
            FilledButton.icon(
              onPressed: signin,
              icon: const Icon(Icons.add, size: 19),
              label: const Text('Add server'),
            ),
        ],
      ],
    );
  }

  Widget refreshButton() => IconButton(
    tooltip: 'Refresh',
    onPressed: reloading ? null : reload,
    icon: reloading
        ? const Icon(Icons.hourglass_top_rounded, size: 20, color: mint)
        : const Icon(Icons.refresh_rounded, size: 22, color: muted),
  );

  Widget searchBar(bool stack) {
    final field = TextField(
      controller: search,
      focusNode: focus,
      textInputAction: TextInputAction.search,
      autocorrect: false,
      onChanged: (_) {
        top();
        setState(() {});
      },
      onSubmitted: (_) => first(),
      style: const TextStyle(fontSize: 15),
      decoration: InputDecoration(
        isDense: true,
        fillColor: panel,
        contentPadding: const EdgeInsets.symmetric(vertical: 15),
        prefixIcon: const Icon(Icons.search_rounded, color: muted, size: 21),
        hintStyle: const TextStyle(fontSize: 14, color: muted),
        hintText: stack
            ? MediaQuery.sizeOf(context).width < 365
                  ? 'Find a screen'
                  : 'Find a screen or device'
            : 'Search name, address or protocol',
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: line),
        ),
        suffixIcon: search.text.isNotEmpty
            ? IconButton(
                tooltip: 'Clear search',
                icon: const Icon(Icons.close, size: 18),
                onPressed: () {
                  search.clear();
                  setState(() {});
                },
              )
            : !stack && MediaQuery.sizeOf(context).width > 910
            ? Padding(
                padding: const EdgeInsets.only(right: 11),
                child: Center(
                  widthFactor: 1,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: raised,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: line),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (Platform.isMacOS)
                          const Icon(
                            Icons.keyboard_command_key_rounded,
                            size: 13,
                            color: muted,
                          )
                        else
                          const Text('Ctrl', style: caption),
                        const Text(' K', style: caption),
                      ],
                    ),
                  ),
                ),
              )
            : null,
      ),
    );
    final hasHermes = lib.servers.any((s) => !s.direct);
    final current = favorites
        ? 'Starred'
        : all && hasHermes
        ? 'All profiles'
        : hasHermes
        ? 'Running'
        : 'Devices';
    final filters = Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xff11121a),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final choice in [
            if (hasHermes) ...['Running', 'All profiles'] else 'Devices',
            'Starred',
          ])
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: current == choice ? ink : muted,
                backgroundColor: current == choice
                    ? const Color(0xff3d3759)
                    : Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                minimumSize: const Size(0, 36),
                padding: EdgeInsets.symmetric(horizontal: stack ? 8 : 16),
              ),
              onPressed: () => setState(() {
                top();
                focus.unfocus();
                favorites = choice == 'Starred';
                all = choice == 'All profiles';
              }),
              child: Text(
                choice,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
    final layout = IconButton(
      tooltip: showPreviews ? 'Hide previews' : 'Show previews',
      onPressed: togglePreviews,
      icon: Icon(
        showPreviews ? Icons.view_list_outlined : Icons.grid_view_rounded,
        color: muted,
        size: 21,
      ),
    );
    if (!stack) {
      return Row(
        children: [
          Expanded(child: field),
          const SizedBox(width: 18),
          filters,
          const SizedBox(width: 8),
          sortMenu(),
          layout,
        ],
      );
    }
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: field),
            const SizedBox(width: 4),
            refreshButton(),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: FittedBox(fit: BoxFit.scaleDown, child: filters),
              ),
            ),
            sortMenu(),
            layout,
          ],
        ),
      ],
    );
  }

  Widget organization() => Padding(
    padding: const EdgeInsets.only(top: 10, bottom: 16),
    child: DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: line)),
      ),
      child: Wrap(
        spacing: 8,
        children: [
          if (lib.servers.length > 1)
            for (final choice in [true, false])
              Semantics(
                selected: combined == choice,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        width: 2,
                        color: combined == choice ? iris : Colors.transparent,
                      ),
                    ),
                  ),
                  child: TextButton.icon(
                    onPressed: () {
                      if (combined == choice) return;
                      setState(() => combined = choice);
                      lib.prefs.setBool('combineServers', choice);
                    },
                    style: TextButton.styleFrom(
                      foregroundColor: combined == choice ? iris : muted,
                      minimumSize: const Size(0, 42),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    icon: Icon(
                      choice ? Icons.layers_outlined : Icons.dns_outlined,
                      size: 17,
                    ),
                    label: Text(
                      choice ? 'All servers' : 'By server',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
          if (lib.servers.any((s) => !s.direct))
            TextButton.icon(
              onPressed: () async {
                final servers = {
                  for (final server in lib.servers)
                    if (!server.direct) server: source(server),
                };
                final result = await Navigator.of(context).push(
                  MaterialPageRoute<(Server, String)>(
                    builder: (_) => ActivityView(servers: servers),
                  ),
                );
                if (mounted &&
                    result != null &&
                    !result.$1.removed &&
                    result.$1.running.contains(result.$2)) {
                  await open(result.$1, result.$2, watch: true);
                }
              },
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 42),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              icon: const Icon(Icons.monitor_heart_outlined, size: 17),
              label: const Text(
                'Activity',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
        ],
      ),
    ),
  );

  List<Widget> group(Server s, int columns, bool small, List<_Screen> entries) {
    final hasLive = s.fresh && !s.locked;
    return [
      SizedBox(
        height: lib.servers.length > 1
            ? 6
            : small
            ? 16
            : 24,
      ),
      Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: hasLive
                  ? mint
                  : s.error != null
                  ? const Color(0xfff6b57d)
                  : muted,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Wrap(
              spacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(s.label, style: heading, overflow: TextOverflow.ellipsis),
                if (relayId(s.url) == null)
                  Text(
                    [
                      if (s.account.isNotEmpty) s.account,
                      s.url.authority,
                    ].join(' · '),
                    style: caption,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          if (!s.locked)
            Text(
              relayId(s.url) != null
                  ? 'Relay'
                  : s.direct
                  ? 'Direct'
                  : hasLive
                  ? '${s.running.length} running'
                  : s.loading
                  ? 'Checking…'
                  : 'Cached',
              style: caption,
            ),
          PopupMenuButton<String>(
            tooltip: 'Server options',
            icon: const Icon(Icons.more_horiz_rounded, color: muted),
            onSelected: (value) {
              if (value == 'edit') {
                edit(s);
              } else if (value == 'remove') {
                forget(s);
              } else {
                setState(() => revision++);
                s.locked ? s.prepare() : s.refresh();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'edit', child: Text('Edit connection')),
              PopupMenuItem(value: 'refresh', child: Text('Refresh server')),
              PopupMenuItem(value: 'remove', child: Text('Forget server')),
            ],
          ),
        ],
      ),
      const SizedBox(height: 6),
      ...serverNotices(s, small),
      ...results(entries, columns),
    ];
  }

  List<Widget> serverNotices(Server s, bool small) => s.direct
      ? []
      : [
          if (s.locked || s.error != null || s.temporary) notice(s, small),
          if (!s.locked && s.error == null && s.running.isEmpty)
            screenNotice(s),
        ];

  Widget screenNotice(Server s) {
    final checking = !s.fresh && s.loading;
    final support = s.fresh ? s.screenSupport : ScreenSupport.unknown;
    final idle = support == ScreenSupport.installed;
    final showProfiles =
        idle &&
        s.names.isNotEmpty &&
        (!all || favorites || search.text.isNotEmpty);
    final (icon, title, detail) = switch (support) {
      ScreenSupport.installed => (
        Icons.power_settings_new_rounded,
        'No screens running',
        'Agent Screen is installed. Choose a profile to start a screen.',
      ),
      ScreenSupport.missing => (
        Icons.download_outlined,
        'Agent Screen not installed',
        'Give each agent its own remote desktop on this server.',
      ),
      ScreenSupport.unsupported => (
        Icons.desktop_access_disabled_outlined,
        'Screens not supported',
        'Check your Hermes version and server platform.',
      ),
      ScreenSupport.unknown => (
        Icons.info_outline,
        checking ? 'Checking screen support…' : 'Screen support unknown',
        checking
            ? null
            : s.names.isEmpty
            ? 'No profiles available to check.'
            : 'Hermes did not report installation status.',
      ),
    };
    final color = idle
        ? mint
        : support == ScreenSupport.unknown
        ? muted
        : const Color(0xfff6b57d);
    return Container(
      key: ValueKey(('screenNotice', s)),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 14, 6, 14),
      decoration: BoxDecoration(
        color: panel,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: line),
      ),
      child: Row(
        children: [
          Icon(icon, size: 23, color: color),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (merging) ...[
                  Text(source(s), style: caption.copyWith(color: color)),
                  const SizedBox(height: 3),
                ],
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail != null) ...[
                  const SizedBox(height: 4),
                  Text(detail, style: caption),
                ],
                if (showProfiles || (!idle && !checking))
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 40),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: showProfiles
                        ? () => setState(() {
                            search.clear();
                            favorites = false;
                            all = true;
                          })
                        : () => setup(s),
                    child: Text(
                      showProfiles
                          ? 'Show all profiles'
                          : support == ScreenSupport.missing
                          ? 'How to install'
                          : 'Setup guide',
                    ),
                  ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Refresh ${source(s)}',
            onPressed: s.loading ? null : () => s.refresh(),
            icon: const Icon(Icons.refresh_rounded, color: muted, size: 20),
          ),
        ],
      ),
    );
  }

  Widget notice(Server s, bool small) => Container(
    margin: const EdgeInsets.only(bottom: 10),
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: panel,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: line),
    ),
    child: Stack(
      children: [
        if (s.locked)
          const Positioned.fill(child: DecoratedBox(decoration: libraryLight)),
        Padding(
          padding: EdgeInsets.fromLTRB(
            small ? 14 : 20,
            s.locked ? 24 : 12,
            14,
            s.locked ? 24 : 12,
          ),
          child: Row(
            children: [
              Icon(
                s.locked ? Icons.lock_outline : Icons.info_outline,
                color: s.locked ? mint : muted,
                size: 21,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  [
                    if (merging) source(s),
                    s.error ??
                        (s.locked
                            ? 'Sign in to see screens'
                            : 'Secure storage unavailable. Sign-in lasts until quit.'),
                  ].join(' · '),
                  style: TextStyle(
                    fontSize: small ? 13 : 14,
                    color: Colors.white.withValues(alpha: .85),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (s.locked)
                FilledButton(
                  onPressed: () => signin(s),
                  child: const Text('Sign in'),
                )
              else if (s.error != null)
                TextButton(onPressed: s.refresh, child: const Text('Retry')),
            ],
          ),
        ),
      ],
    ),
  );

  List<Widget> results(List<_Screen> names, int columns) {
    if (order != LibraryOrder.suggested && names.isNotEmpty) {
      // Keep ordered lists in visual reading order, including compact SSH and stopped profiles.
      final blocks = <Widget>[];
      for (int start = 0; start < names.length;) {
        final expanded = hasPreview(names[start]);
        var end = start + 1;
        while (end < names.length && hasPreview(names[end]) == expanded) {
          end++;
        }
        blocks.addAll(rows(names.sublist(start, end), columns));
        start = end;
      }
      return blocks;
    }
    return rows(names, columns);
  }

  List<Widget> rows(List<_Screen> names, int columns) {
    final tiles = names.where(hasPreview).toList();
    final compact = names.where((item) => !hasPreview(item)).toList();
    return [
      for (int start = 0; start < tiles.length; start += columns)
        Padding(
          key: ValueKey((tiles[start], 'grid')),
          padding: const EdgeInsets.only(bottom: 16),
          child: Row(
            children: [
              for (int i = 0; i < columns; i++) ...[
                if (i != 0) const SizedBox(width: 16),
                Expanded(
                  child: start + i < tiles.length
                      ? tile(tiles[start + i], true)
                      : const SizedBox(),
                ),
              ],
            ],
          ),
        ),
      for (final name in compact)
        Padding(
          key: ValueKey((name, 'list')),
          padding: const EdgeInsets.only(bottom: 8),
          child: tile(name, false),
        ),
    ];
  }

  Widget tile(_Screen item, bool expanded) {
    final s = item.server, n = item.name;
    final running = s.running.contains(n);
    final starred = s.stars.contains(n);
    final title = s.names[n] ?? n;
    final tab = tabs.where((t) => t.server == s && t.profile == n).firstOrNull;
    final opened = tab != null || nativeOpen.contains(screenId(s, n));
    final star = IconButton(
      tooltip: starred ? 'Unstar' : 'Star',
      onPressed: () => s.star(n),
      style: expanded
          ? IconButton.styleFrom(
              backgroundColor: const Color(0xdd0c0d16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Colors.white12),
              ),
              minimumSize: const Size(34, 34),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            )
          : null,
      icon: Icon(
        starred ? Icons.star_rounded : Icons.star_border_rounded,
        size: 20,
        color: starred
            ? const Color(0xffffcc72)
            : expanded
            ? Colors.white
            : muted,
      ),
    );
    final kind = s.device?.kind;
    final unavailable = s.unavailable(n);
    Future<void> handle(String action) async {
      if (!mounted || s.removed) return;
      switch (action) {
        case 'connect':
          await open(s, n);
        case 'copy':
          try {
            await Clipboard.setData(
              ClipboardData(
                text: s.url.scheme == 'wss' ? s.endpoint : s.url.authority,
              ),
            );
            if (mounted) {
              ScaffoldMessenger.of(context)
                ..hideCurrentSnackBar()
                ..showSnackBar(
                  const SnackBar(
                    content: Text('Address copied.'),
                    duration: Duration(seconds: 2),
                  ),
                );
            }
          } catch (_) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Could not copy the address.')),
              );
            }
          }
        case 'refresh':
          if (s.locked) {
            await s.prepare();
          } else {
            await s.refresh();
          }

        case 'swap':
          final value = !s.swapsButtons(n);
          s.setSwapButtons(n, value);
          if (widget.trackWindow) {
            await windows.invokeMethod<void>('swapButtons', {
              'id': '${s.key}/$n',
              'value': value,
            });
          }
        case 'remember':
          final password = s.device?.password;
          if (password == null || kind == null || kind.viewOnly) return;
          final remember = !s.remembersPassword;
          String result;
          try {
            await s.unlockDevice(password, remember: remember);
            result = s.remembersPassword
                ? 'Password saved securely.'
                : remember
                ? 'Secure storage unavailable. Password kept until quit.'
                : 'Saved password deleted. Available until you quit.';
          } on Problem catch (error) {
            result = error.message;
          }
          if (mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(result)));
          }
        case 'edit':
          await edit(s);
        case 'remove':
          forget(s);
        case 'watch':
          open(s, n, watch: true);
        case 'star':
          s.star(n);
      }
    }

    List<PopupMenuEntry<String>> items({bool contextMenu = false}) => [
      if (contextMenu && unavailable == null && kind?.viewOnly != true)
        PopupMenuItem(
          value: 'connect',
          child: Text(
            opened
                ? 'Return to screen'
                : s.locked && !s.direct
                ? 'Sign in'
                : 'Connect',
          ),
        ),
      if (!opened &&
              (contextMenu || !expanded && kind != null) &&
              kind?.viewOnly != true &&
              !s.ssh &&
              (s.direct || running && !s.locked) ||
          contextMenu && kind?.viewOnly == true)
        const PopupMenuItem(value: 'watch', child: Text('Watch')),
      if (contextMenu || !expanded && kind != null)
        PopupMenuItem(value: 'star', child: Text(starred ? 'Unstar' : 'Star')),
      if (kind?.viewOnly != true && !s.ssh)
        CheckedPopupMenuItem(
          value: 'swap',
          checked: s.swapsButtons(n),
          child: const Text('Swap left and right mouse buttons'),
        ),
      if (kind != null &&
          !kind.viewOnly &&
          !s.locked &&
          s.device?.password != null)
        CheckedPopupMenuItem(
          value: 'remember',
          checked: s.remembersPassword,
          child: Text(
            s.device?.usesSshLogin == true || kind == DeviceKind.proxmox
                ? 'Remember credentials'
                : kind == DeviceKind.rdp
                ? 'Remember password'
                : kind == DeviceKind.rtc || kind == DeviceKind.openclaw
                ? 'Remember pairing'
                : 'Remember VNC password',
          ),
        ),
      const PopupMenuDivider(),
      if (relayId(s.url) == null)
        const PopupMenuItem(value: 'copy', child: Text('Copy address')),
      if (!s.direct)
        const PopupMenuItem(value: 'refresh', child: Text('Refresh server')),
      const PopupMenuItem(value: 'edit', child: Text('Edit connection')),
      PopupMenuItem(
        value: 'remove',
        child: Text(
          s.direct ? 'Forget device' : 'Forget server',
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
    ];
    Future<void> contextMenu(Offset position) async {
      final overlay =
          Overlay.of(context).context.findRenderObject()! as RenderBox;
      final choice = await showMenu<String>(
        context: context,
        position: RelativeRect.fromRect(
          overlay.globalToLocal(position) & Size.zero,
          Offset.zero & overlay.size,
        ),
        items: items(contextMenu: true),
      );
      if (choice != null) await handle(choice);
    }

    final options = PopupMenuButton<String>(
      tooltip: kind == null ? 'Screen options' : 'Device options',
      icon: const Icon(Icons.more_horiz_rounded),
      style: expanded
          ? IconButton.styleFrom(
              backgroundColor: const Color(0xdd0c0d16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Colors.white12),
              ),
              minimumSize: const Size(34, 34),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            )
          : null,
      onSelected: handle,
      itemBuilder: (_) => items(),
    );
    final status = kind != null
        ? [
            s.ssh
                ? 'SSH'
                : kind == DeviceKind.rtc
                ? 'WebRTC'
                : kind == DeviceKind.rdp
                ? 'RDP'
                : kind == DeviceKind.proxmox
                ? (s.url.path.isEmpty
                      ? kind.label
                      : 'Proxmox VE · VM ${s.url.pathSegments.single}')
                : s.device!.agentDesktop
                ? kind.label
                : kind.viewOnly
                ? 'View only'
                : '${s.url.scheme.toUpperCase()} · ${kind.label}',
            if (s.account.isNotEmpty) s.account,
            if (s.device!.via != null)
              'via ${lib.gateway(s.device!.via)?.label ?? 'missing gateway'}',
            relayId(s.url) != null ? 'Remote support' : s.url.authority,
          ].join(' · ')
        : unavailable == ScreenSupport.missing
        ? 'Not installed'
        : unavailable == ScreenSupport.unsupported
        ? 'Not supported'
        : s.locked || !s.fresh
        ? 'Cached'
        : s.api.waiting.contains(n)
        ? 'Needs help'
        : opened
        ? 'Open'
        : running
        ? 'Running'
        : 'Stopped';
    final subtitle = [
      if (merging && !s.direct) source(s),
      status,
      if (!s.direct && title != n) n,
    ].join(' · ');
    final action = kind != null
        ? (opened
              ? 'Return'
              : kind.viewOnly
              ? 'Watch'
              : 'Connect')
        : s.locked
        ? 'Sign in'
        : opened
        ? 'Return'
        : running
        ? 'Connect'
        : 'Start & connect';
    return ScreenCard(
      key: ValueKey((s, n)),
      open: opened,
      expanded: expanded,
      child: Builder(
        builder: (cardContext) => InkWell(
          onSecondaryTapUp: (details) => contextMenu(details.globalPosition),
          onLongPress: !expanded
              ? () {
                  final box = cardContext.findRenderObject()! as RenderBox;
                  contextMenu(box.localToGlobal(box.size.center(Offset.zero)));
                }
              : null,
          onTap: unavailable == null ? () => open(s, n) : null,
          hoverColor: Colors.transparent,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (expanded)
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(15),
                    child: AspectRatio(
                      aspectRatio: 1.6,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          RepaintBoundary(
                            child: PreviewSurface(
                              s,
                              n,
                              previews,
                              revision,
                              key: ValueKey((
                                s,
                                n,
                                s.direct ? s.previewId : null,
                              )),
                              fallback: Stack(
                                fit: StackFit.expand,
                                children: [
                                  CustomPaint(
                                    painter: ScreenArt.placeholder(
                                      s.direct ? s.label : n,
                                    ),
                                  ),
                                  if (kind != null)
                                    Center(
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            switch (kind) {
                                              DeviceKind.ssh =>
                                                Icons.terminal_rounded,
                                              DeviceKind.proxmox =>
                                                Icons.dns_outlined,
                                              DeviceKind.openclaw ||
                                              DeviceKind.agentZero =>
                                                Icons.smart_toy_outlined,
                                              DeviceKind.ios =>
                                                Icons.phone_iphone_rounded,
                                              DeviceKind.android =>
                                                Icons.phone_android_rounded,
                                              DeviceKind.mac =>
                                                Icons.desktop_mac_rounded,
                                              DeviceKind.linux =>
                                                Icons.computer_rounded,
                                              DeviceKind.rtc =>
                                                Icons.screen_share_outlined,
                                              _ =>
                                                Icons.desktop_windows_rounded,
                                            },
                                            size: 34,
                                            color: ink,
                                          ),
                                          const SizedBox(height: 8),
                                          const Flexible(
                                            child: Text(
                                              'Connect to see a preview',
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w500,
                                                color: ink,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          Positioned(top: 8, left: 8, child: options),
                          Positioned(top: 8, right: 8, child: star),
                        ],
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  expanded ? 13 : 10,
                  12,
                  expanded ? 14 : 10,
                ),
                child: LayoutBuilder(
                  builder: (_, box) {
                    // Compact Hermes rows keep both the star and the card menu.
                    final narrow =
                        box.maxWidth < (!expanded && kind == null ? 454 : 345);
                    return Row(
                      children: [
                        if (!expanded && !narrow) ...[
                          IconWell(
                            s.ssh
                                ? Icons.terminal_rounded
                                : running || s.direct
                                ? Icons.desktop_windows_outlined
                                : Icons.power_settings_new_rounded,
                            color: s.ssh
                                ? sky
                                : running
                                ? mint
                                : iris,
                            size: 38,
                          ),
                          const SizedBox(width: 12),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TextStyle(
                                  fontSize: expanded ? 17 : 16,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -.35,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  if (!s.direct) ...[
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(
                                        color:
                                            s.fresh && s.api.waiting.contains(n)
                                            ? Colors.amber
                                            : running && s.fresh && !s.locked
                                            ? mint
                                            : muted,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                  Expanded(
                                    child: Tooltip(
                                      message: subtitle,
                                      excludeFromSemantics: true,
                                      triggerMode: TooltipTriggerMode.manual,
                                      child: Text(
                                        subtitle,
                                        style: const TextStyle(
                                          color: muted,
                                          fontSize: 12,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (s.direct && s.temporary)
                                const Text(
                                  'Password kept until quit',
                                  style: caption,
                                ),
                            ],
                          ),
                        ),
                        if (!expanded && kind == null) star,
                        if (!expanded) options,
                        if (!opened &&
                            (kind != null
                                ? expanded && !kind.viewOnly && !s.ssh
                                : running && !s.locked))
                          IconButton(
                            tooltip: 'Watch',
                            onPressed: () => open(s, n, watch: true),
                            icon: const Icon(
                              Icons.visibility_outlined,
                              size: 19,
                              color: muted,
                            ),
                          ),
                        const SizedBox(width: 3),
                        if (unavailable != null)
                          const Icon(
                            Icons.block_outlined,
                            size: 18,
                            color: muted,
                          )
                        else if (expanded || !narrow)
                          FilledButton(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 13,
                                vertical: 10,
                              ),
                              minimumSize: const Size(0, 38),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              backgroundColor: opened
                                  ? iris
                                  : const Color(0xff34304d),
                              foregroundColor: opened
                                  ? bg
                                  : const Color(0xffcec7ff),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            onPressed: () => open(s, n),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  action,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                  ),
                                ),
                                if (!narrow ||
                                    expanded && box.maxWidth >= 295) ...[
                                  const SizedBox(width: 5),
                                  const Icon(
                                    Icons.north_east_rounded,
                                    size: 15,
                                  ),
                                ],
                              ],
                            ),
                          )
                        else
                          IconButton(
                            tooltip: action,
                            onPressed: () => open(s, n),
                            icon: const Icon(
                              Icons.north_east_rounded,
                              size: 19,
                              color: iris,
                            ),
                          ),
                      ],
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

class Login extends StatefulWidget {
  final Library lib;
  final Server? server;
  final bool editing, active;
  const Login(
    this.lib,
    this.server, {
    this.editing = false,
    this.active = false,
    super.key,
  });
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> {
  final host = TextEditingController(),
      name = TextEditingController(),
      user = TextEditingController(text: 'admin'),
      password = TextEditingController();
  String? pin, error;
  bool get proxmox => kind == DeviceKind.proxmox;
  bool get rdp => kind == DeviceKind.rdp;
  bool get agentZero => kind == DeviceKind.agentZero;
  bool get claw => kind == DeviceKind.openclaw;
  bool get ssh => kind == DeviceKind.ssh || agentZero;
  ClawIdentity? identity;
  bool get clawTls {
    if (!claw || via != null) return false;
    try {
      return destination.scheme == 'openclaw';
    } on Problem {
      return true;
    }
  }

  bool get peer => kind == DeviceKind.rtc;
  bool get vnc => kind != null && !rdp && !ssh && !peer && !claw && !proxmox;
  late String transport = vnc ? widget.server?.url.scheme ?? 'vnc' : 'vnc';
  late String? via = widget.server?.device?.via;
  late bool keyAuth = widget.server?.device?.keyAuth ?? false;
  String? privateKey;
  bool get ve => vnc && transport == 'vencrypt';
  bool get pinTransport =>
      peer ||
      ssh ||
      rdp ||
      proxmox ||
      clawTls ||
      ve ||
      (vnc && transport == 'wss');
  bool get editing => widget.editing;
  Future<void> pickKey() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final key = await chooseSshKey();
      if (key != null) privateKey = key;
    } catch (_) {
      error = 'Unable to read this private key file.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String> probe(Uri uri) async {
    if (ssh) return inspectSsh(uri);
    if (ve) return inspectVeNCrypt(uri);
    if (!rdp) return inspectCertificate(uri);
    if (via == null) return inspectRdp(uri);
    final jump = widget.lib.gateway(via);
    await jump?.restoringPassword;
    if (jump == null || !mounted) throw const Problem('Choose an SSH gateway.');
    if (jump.locked) {
      if (await showDialog<Server>(
            context: context,
            builder: (_) => Login(widget.lib, jump),
          ) ==
          null) {
        throw const Problem('Unlock the SSH gateway to continue.');
      }
    }
    final tunnel = await DesktopTunnel.open(jump.device, uri);
    try {
      return await inspectRdp(tunnel.endpoint);
    } finally {
      await tunnel.close();
    }
  }

  bool get moved {
    final old = widget.server;
    if (old == null) return false;
    try {
      return destination != old.url || via != old.device?.via;
    } on Problem {
      return true;
    }
  }

  Uri get destination {
    if (kind == null) return address(host.text);
    final input = host.text.trim();
    final url = deviceAddress(
      vnc && !input.contains('://') ? '$transport://$input' : input,
      kind!,
    );
    if (proxmox) {
      final old = widget.server?.url;
      if (url.path.isNotEmpty && url != old) {
        throw const Problem('Enter the Proxmox address, then choose a VM.');
      }
      if (old != null && url.authority == old.authority) return old;
    }
    if (vnc && url.scheme != transport) {
      throw const Problem(
        'Select the matching VNC transport for this address.',
      );
    }
    return url;
  }

  bool get needsPin =>
      (pinTransport || kind == null) &&
      (widget.server == null || moved) &&
      pin == null;
  bool get sameAccount =>
      !(rdp || ssh || ve || proxmox) ||
      (user.text.trim() == widget.server?.device?.username &&
          keyAuth == widget.server?.device?.keyAuth);
  bool get hasPassword =>
      !moved && sameAccount && widget.server?.device?.password != null;
  bool reveal = false;
  late final String initialUser;

  @override
  void initState() {
    super.initState();
    final old = widget.server;
    if (old != null) {
      host.text = claw
          ? (old.url.scheme == 'openclaw'
                ? 'wss://${old.url.authority}'
                : 'ws://${old.url.authority}')
          : old.url.scheme == 'wss'
          ? old.endpoint
          : old.url.scheme == 'https' && old.url.port == 443
          ? '${old.url.authority}:443'
          : old.url.authority;
      name.text = old.label;
      if (rdp || ssh || ve || proxmox) {
        user.text = old.device!.interactive ? '' : old.device!.username;
      } else if (!old.direct && old.hermesUsername.isNotEmpty) {
        user.text = old.hermesUsername;
      }
    }
    initialUser = user.text;
  }

  late DeviceKind? kind = widget.server?.device?.kind;
  late bool remember = widget.server?.remembersPassword ?? false;
  bool busy = false;
  @override
  void dispose() {
    for (final c in [host, name, user, password]) {
      c.dispose();
    }
    super.dispose();
  }

  Server? get pairedGateway {
    if (!claw || widget.server != null || needsPin) return null;
    try {
      final url = destination;
      return widget.lib.servers
          .where(
            (s) =>
                s.device?.openclaw == true &&
                !s.locked &&
                !s.removed &&
                s.remembersPassword &&
                s.url == url &&
                s.pin == (pin ?? '') &&
                s.device?.via == via,
          )
          .firstOrNull;
    } on Problem {
      return null;
    }
  }

  Future<void> submitClaw(Uri url) async {
    final old = widget.server;
    final existing = moved ? null : old;
    final token = password.text.trim();
    if (widget.active && (moved || token.isNotEmpty)) {
      throw const Problem(
        'Disconnect this desktop before changing its Gateway or pairing.',
      );
    }
    if (existing != null && editing && token.isEmpty) {
      if (remember != existing.remembersPassword) {
        final saved = existing.device!.password;
        if (saved == null) {
          throw const Problem('Enter the Gateway token to pair.');
        }
        await existing.unlockDevice(saved, remember: remember);
      }
      existing.rename(name.text.trim().isEmpty ? url.host : name.text.trim());
      if (mounted) Navigator.pop(context, existing);
      return;
    }
    final saved = token.isEmpty ? pairedGateway?.device?.password : null;
    if (token.isEmpty && saved == null) {
      throw const Problem('Enter your OpenClaw Gateway token.');
    }
    final jump = widget.lib.gateway(via);
    if (via != null) {
      if (jump == null || url.scheme != 'openclaw+local') {
        throw const Problem(
          'Use 127.0.0.1 and the Gateway port on the SSH host.',
        );
      }
      await jump.restoringPassword;
      if (!mounted) return;
      if (jump.locked &&
          await showDialog<Server>(
                context: context,
                builder: (_) => Login(widget.lib, jump),
              ) ==
              null) {
        return;
      }
      if (!mounted || jump.removed) return;
    }
    final fingerprint = existing?.pin ?? pin ?? '';
    final device = DirectDevice(
      DeviceKind.openclaw,
      url,
      password: saved ?? token,
      fingerprint: fingerprint,
      via: via,
      gateway: jump?.device,
    );
    final client = await OpenClaw.open(
      device,
      identity: saved == null ? (identity ??= ClawIdentity()) : null,
    );
    final List<ClawTarget> targets;
    try {
      targets = await client.desktops();
      device.password = client.pairing;
    } finally {
      client.close();
    }
    if (!mounted) return;
    final available = targets
        .where(
          (t) => existing != null
              ? t.id == existing.account
              : !widget.lib.alreadySaved(url, via, t.id, except: old),
        )
        .toList();
    if (available.isEmpty) {
      throw Problem(
        existing == null
            ? 'All available OpenClaw desktops are already saved.'
            : 'This desktop is no longer available on the Gateway.',
      );
    }
    final choice = available.length == 1
        ? available.single
        : await showDialog<ClawTarget>(
            context: context,
            builder: (ctx) => SimpleDialog(
              title: const Text('Choose an OpenClaw desktop'),
              children: [
                for (final target in available)
                  ListTile(
                    leading: const Icon(Icons.desktop_windows_outlined),
                    title: Text(target.label),
                    subtitle: Text(target.id),
                    onTap: () => Navigator.pop(ctx, target),
                  ),
              ],
            ),
          );
    if (choice == null || !mounted || old?.removed == true) return;
    final label = name.text.trim().isNotEmpty
        ? name.text.trim()
        : '${choice.label} · ${url.host}';
    final card =
        existing ??
        Server(label, url, fingerprint, widget.lib.cache, device: device);
    await card.unlockDevice(
      client.pairing,
      remember: remember,
      account: choice.id,
    );
    if (existing == null) {
      widget.lib.install(card, replacing: old);
    } else if (editing) {
      card.rename(label);
    }
    if (mounted) Navigator.pop(context, card);
  }

  Future<void> submitProxmox(Uri url) async {
    final old = widget.server;
    final username = user.text.trim();
    final existing = moved ? null : old;
    if (widget.active && (moved || username != initialUser)) {
      throw const Problem(
        'Disconnect before changing this VM’s address or account.',
      );
    }
    if (existing != null &&
        widget.lib.alreadySaved(url, null, username, except: old)) {
      throw const Problem('This VM is already saved for that account.');
    }
    final fingerprint = existing?.pin ?? pin!;
    final secret = password.text.isEmpty && hasPassword
        ? existing!.device!.password!
        : password.text;
    final label = name.text.trim();
    if (existing != null &&
        editing &&
        sameAccount &&
        secret.isEmpty &&
        !remember) {
      existing.rename(label.isEmpty ? existing.label : label);
      if (mounted) Navigator.pop(context, existing);
      return;
    }
    DirectDevice profile(Uri address) => DirectDevice(
      DeviceKind.proxmox,
      address,
      fingerprint: fingerprint,
      username: username,
      password: secret,
    );
    final machines = await Proxmox.discover(profile(url));
    if (!mounted || old?.removed == true) return;
    if (machines.isEmpty) {
      throw const Problem(
        'No QEMU virtual machines are visible. Check VM.Audit permissions. Containers and templates are excluded.',
      );
    }
    if (existing != null) {
      if (!machines.any((vm) => vm.address(url) == url)) {
        throw const Problem('This VM is no longer visible to that account.');
      }
      await existing.unlockDevice(
        secret,
        remember: remember,
        account: username,
      );
      existing.rename(label.isEmpty ? existing.label : label);
      if (mounted) Navigator.pop(context, existing);
      return;
    }
    final selected = await showDialog<List<ProxmoxVm>>(
      context: context,
      builder: (_) => ProxmoxPicker(machines, {
        for (final vm in machines)
          if (widget.lib.alreadySaved(vm.address(url), null, username)) vm.id,
      }, single: editing),
    );
    if (!mounted || selected == null || old?.removed == true) return;
    Server? first;
    for (final vm in selected) {
      final target = vm.address(url);
      final title = label.isEmpty
          ? vm.name
          : selected.length == 1
          ? label
          : '$label · ${vm.name}';
      final card = Server(
        title,
        target,
        fingerprint,
        widget.lib.cache,
        device: profile(target),
      );
      await card.unlockDevice(secret, remember: remember);
      widget.lib.install(card, replacing: old);
      first ??= card;
    }
    if (mounted) Navigator.pop(context, first);
  }

  Future<void> submit() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final old = widget.server;
      final url = destination;
      final changed = old != null && moved;
      if (changed && widget.lib.inUse(old)) {
        throw const Problem(
          'Change the SSH gateway on dependent desktops first.',
        );
      }
      if (claw || proxmox) {
        if (needsPin) {
          pin = await probe(url);
          return;
        }
        if (proxmox) {
          await submitProxmox(url);
        } else {
          await submitClaw(url);
        }
        return;
      }
      final label = name.text.trim().isEmpty ? url.host : name.text.trim();
      final username = user.text.trim();
      var secret = password.text;
      // The first step only knows the destination. Check account duplicates
      // after the certificate step, when the username field is available.
      final accounts = Server.supportsAccounts(url);
      if ((!accounts || !needsPin) &&
          widget.lib.alreadySaved(url, via, username, except: old)) {
        if (accounts && username.isNotEmpty) {
          throw const Problem('This account is already saved on this server.');
        }
        throw const Problem('This server is already saved.');
      }
      if (widget.active &&
          (changed ||
              (accounts && username != initialUser) ||
              (kind == null && secret.isNotEmpty))) {
        throw const Problem(
          'Disconnect this card before changing its destination or account.',
        );
      }
      if (needsPin) {
        pin = await probe(url);
        return;
      }
      final existing = changed ? null : old;
      final fingerprint = existing?.pin ?? pin ?? '';
      if (kind != null) {
        if (ssh && keyAuth) {
          if (privateKey != null) {
            secret = jsonEncode({
              'pem': privateKey,
              'phrase': secret.isEmpty ? null : secret,
            });
            await decodeIdentity(secret);
          } else if (secret.isNotEmpty || !hasPassword && !editing) {
            throw const Problem('Choose an SSH private key first.');
          }
        }
        final keep = existing != null && sameAccount && secret.isEmpty;
        final interactive = rdp && username.isEmpty && secret.isEmpty;
        if (peer) {
          if (!keep || !editing) {
            if (secret.trim().isEmpty) {
              throw const Problem(
                'Enter the one-time pairing code from the host.',
              );
            }
            final enrollment = await PeerSignal.enroll(
              url,
              fingerprint,
              secret,
            );
            secret = enrollment.token;
            if (!enrollment.permanent) remember = false;
          }
        } else if (rdp && !interactive) {
          rdpAccount(username);
          if ((!keep && secret.isEmpty) || secret.contains('\x00')) {
            throw const Problem('Enter the account password.');
          }
        } else if (ssh || (ve && username.isNotEmpty)) {
          if (username.isEmpty || username.contains('\x00')) {
            throw const Problem('Enter the username.');
          }
          if ((!keep || !editing) && secret.isEmpty) {
            throw Problem(
              keyAuth ? 'Import an SSH private key.' : 'Enter the password.',
            );
          }
        } else if (!rdp &&
            (!keep || !editing) &&
            (secret.isEmpty ||
                secret.length > 8 ||
                secret.codeUnits.any((c) => c < 32 || c > 126))) {
          throw const Problem(
            'Enter the separate VNC password (1–8 printable ASCII characters).',
          );
        }
        final server =
            existing ??
            Server(
              label,
              url,
              fingerprint,
              widget.lib.cache,
              device: DirectDevice(
                kind!,
                url,
                fingerprint: fingerprint,
                via: via,
              ),
            );
        if (editing && keep && !hasPassword && !interactive) {
          // A locked card can still be renamed without entering credentials.
          if (remember) {
            throw const Problem('Enter the password to remember it.');
          }
          server.rename(label);
          if (mounted) Navigator.pop(context, server);
          return;
        }
        if (rdp) {
          final method = interactive
              ? RdpSignIn.windowsScreen
              : sameAccount && existing?.device?.signIn == RdpSignIn.tlsPassword
              ? RdpSignIn.tlsPassword
              : RdpSignIn.automatic;
          await server.configureRdp(
            method,
            username,
            secret,
            remember: remember,
          );
        } else if (!keep || remember != server.remembersPassword) {
          await server.unlockDevice(
            keep ? server.device!.password! : secret,
            remember: remember,
            account: ssh || ve ? username : null,
            keyAuth: keyAuth,
          );
        }
        if ((ssh || ve) && existing != null) widget.lib.cache();
        if (existing == null) {
          widget.lib.install(server, replacing: old);
        } else if (editing) {
          server.rename(label);
        }
        if (mounted) Navigator.pop(context, server);
        return;
      }
      if (editing &&
          existing != null &&
          secret.isEmpty &&
          username == initialUser) {
        existing.rename(label);
        if (mounted) Navigator.pop(context, existing);
        return;
      }
      if (username.isEmpty || secret.isEmpty) {
        throw const Problem('Enter your Hermes credentials.');
      }
      if (!editing && old != null) {
        await old.login(username, secret);
        if (mounted) Navigator.pop(context, old);
      } else {
        final server = await widget.lib.signInHermes(
          label,
          url,
          fingerprint,
          username,
          secret,
          replacing: old,
        );
        if (mounted) Navigator.pop(context, server);
      }
    } catch (e) {
      error = claw && e is TimeoutException
          ? 'OpenClaw took too long to respond.'
          : explain(e);
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  Widget visibilityButton() => IconButton(
    tooltip: reveal ? 'Hide password' : 'Show password',
    onPressed: () => setState(() => reveal = !reveal),
    icon: Icon(
      reveal ? Icons.visibility_off_outlined : Icons.visibility_outlined,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final initial = widget.server == null && pin == null;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      title: DialogHeading(
        editing
            ? Icons.edit_outlined
            : initial
            ? Icons.add_to_queue_rounded
            : Icons.lock_outline_rounded,
        editing
            ? 'Edit connection'
            : initial
            ? 'Add server'
            : kind != null
            ? 'Connect to ${widget.server?.label ?? host.text}'
            : 'Sign in to ${widget.server?.label ?? host.text}',
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (initial) ...[
                OutlinedButton.icon(
                  icon: const Icon(Icons.pin_outlined),
                  label: const Text('Enter a code'),
                  onPressed: busy
                      ? null
                      : () async {
                          final result = await showDialog<Server>(
                            context: context,
                            barrierDismissible: false,
                            builder: (_) => RemotePair(widget.lib),
                          );
                          if (context.mounted && result != null) {
                            Navigator.pop(context, result);
                          }
                        },
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  style: Theme.of(context).textTheme.bodyMedium,
                  initialValue: proxmox
                      ? 'proxmox'
                      : claw
                      ? 'openclaw'
                      : agentZero
                      ? 'agentZero'
                      : peer
                      ? 'rtc'
                      : ssh
                      ? 'ssh'
                      : rdp
                      ? 'rdp'
                      : kind == null
                      ? 'hermes'
                      : 'vnc',
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: 'Connect to',
                    prefixIcon:
                        MediaQuery.sizeOf(context).width < 380 ||
                            MediaQuery.textScalerOf(context).scale(16) > 18
                        ? null
                        : Icon(
                            proxmox
                                ? Icons.dns_outlined
                                : claw || agentZero
                                ? Icons.smart_toy_outlined
                                : peer
                                ? Icons.screen_share_outlined
                                : ssh
                                ? Icons.terminal_rounded
                                : rdp
                                ? Icons.desktop_windows_outlined
                                : kind == null
                                ? Icons.layers_outlined
                                : Icons.desktop_mac_outlined,
                            size: 20,
                          ),
                  ),
                  items: [
                    const DropdownMenuItem(
                      value: 'hermes',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('Hermes Agent Screens'),
                      ),
                    ),
                    for (final agent in [
                      DeviceKind.openclaw,
                      DeviceKind.agentZero,
                    ])
                      DropdownMenuItem(
                        value: agent.name,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            agent == DeviceKind.openclaw
                                ? 'OpenClaw · Gateway'
                                : 'Agent Zero · Desktop over SSH',
                          ),
                        ),
                      ),
                    const DropdownMenuItem(
                      value: 'rtc',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('ScreenRobin · WebRTC'),
                      ),
                    ),
                    const DropdownMenuItem(
                      value: 'proxmox',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('Proxmox VE · VM consoles'),
                      ),
                    ),
                    if (rdpAvailable)
                      const DropdownMenuItem(
                        value: 'rdp',
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text('RDP · Windows / xrdp'),
                        ),
                      ),
                    DropdownMenuItem(
                      value: 'ssh',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('SSH · Terminal & SFTP'),
                      ),
                    ),
                    const DropdownMenuItem(
                      value: 'vnc',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('VNC · Screen Sharing'),
                      ),
                    ),
                  ],
                  onChanged: busy
                      ? null
                      : (value) => setState(() {
                          kind = switch (value) {
                            'openclaw' => DeviceKind.openclaw,
                            'agentZero' => DeviceKind.agentZero,
                            'rtc' => DeviceKind.rtc,
                            'proxmox' => DeviceKind.proxmox,
                            'rdp' => DeviceKind.rdp,
                            'vnc' => DeviceKind.mac,
                            'ssh' => DeviceKind.ssh,
                            _ => null,
                          };
                          user.text = kind == null ? 'admin' : '';
                          transport = 'vnc';
                          via = null;
                          privateKey = null;
                          keyAuth = false;
                          password.clear();
                          error = null;
                          identity = null;
                          remember = peer || claw;
                        }),
                ),
                const SizedBox(height: 16),
                if (vnc) ...[
                  DropdownButtonFormField<DeviceKind>(
                    initialValue: kind,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Remote device',
                    ),
                    items: [
                      for (final k in DeviceKind.values)
                        if (k != DeviceKind.proxmox &&
                            k != DeviceKind.openclaw &&
                            k != DeviceKind.agentZero &&
                            k != DeviceKind.rdp &&
                            k != DeviceKind.ssh &&
                            k != DeviceKind.rtc)
                          DropdownMenuItem(value: k, child: Text(k.label)),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() {
                            kind = v;
                            via = null;
                            transport = "vnc";
                            password.clear();
                            remember = peer;
                            error = null;
                          }),
                  ),
                  const SizedBox(height: 16),
                ],
              ],
              if (initial || editing) ...[
                if (vnc && !kind!.viewOnly) ...[
                  DropdownButtonFormField<String>(
                    key: ValueKey(transport),
                    initialValue: transport,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'VNC transport',
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: 'vnc',
                        child: Text('Classic VNC'),
                      ),
                      DropdownMenuItem(
                        value: 'vencrypt',
                        child: Text('VeNCrypt · X.509'),
                      ),
                      DropdownMenuItem(
                        value: 'wss',
                        child: Text('Secure WebSocket'),
                      ),
                      DropdownMenuItem(
                        value: 'vncs',
                        child: Text('Direct TLS'),
                      ),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() {
                            transport = v!;
                            pin = null;
                            via = null;
                            error = null;
                            password.clear();
                            user.clear();
                            if (host.text.contains('://')) {
                              host.text =
                                  Uri.tryParse(host.text)?.authority ?? '';
                            }
                          }),
                  ),
                  const SizedBox(height: 16),
                ],
                if ((claw ||
                        rdp ||
                        (vnc && transport == 'vnc' && !kind!.viewOnly)) &&
                    (widget.lib.servers.any((s) => s.ssh) || via != null)) ...[
                  DropdownButtonFormField<String>(
                    initialValue: via ?? '',
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'SSH gateway'),
                    items: [
                      const DropdownMenuItem(
                        value: '',
                        child: Text('Direct connection'),
                      ),
                      if (via != null && widget.lib.gateway(via) == null)
                        DropdownMenuItem(
                          value: via,
                          child: const Text('Missing gateway'),
                        ),
                      for (final jump in widget.lib.servers.where((s) => s.ssh))
                        DropdownMenuItem(
                          value: jump.key,
                          child: Text(
                            'Via ${jump.label} · ${jump.account} · ${jump.url.authority}',
                          ),
                        ),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() {
                            via = v!.isEmpty ? null : v;
                            identity = null;
                            if (claw && via != null) {
                              host.text = '127.0.0.1:18789';
                            }
                            pin = null;
                            password.clear();
                            error = null;
                          }),
                  ),
                  if (via != null)
                    const Text(
                      'Enter the desktop address as seen from the SSH host.',
                      style: caption,
                    ),
                  const SizedBox(height: 16),
                ],
                TextField(
                  autofocus: initial,
                  textInputAction: TextInputAction.next,
                  enableSuggestions: false,
                  autocorrect: false,
                  controller: host,
                  onChanged: editing || vnc || claw
                      ? (_) => setState(() {
                          pin = null;
                          identity = null;
                          if (vnc &&
                              !kind!.viewOnly &&
                              host.text.contains('://')) {
                            final scheme = Uri.tryParse(host.text)?.scheme;
                            if ([
                                  'vnc',
                                  'vncs',
                                  'wss',
                                  'vencrypt',
                                ].contains(scheme) &&
                                transport != scheme) {
                              transport = scheme!;
                              via = null;
                              user.clear();
                            }
                          }
                          privateKey = null;
                          password.clear();
                          reveal = false;
                          error = null;
                        })
                      : null,
                  enabled: !busy,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    labelText: kind == null
                        ? 'Hermes IP or host'
                        : claw
                        ? 'OpenClaw Gateway'
                        : proxmox
                        ? 'Proxmox VE host'
                        : agentZero
                        ? 'Docker host SSH address'
                        : vnc && transport == 'wss'
                        ? 'Secure WebSocket address'
                        : 'Device IP or hostname',
                    hintText: kind == null
                        ? 'hermes.example.com:9120'
                        : claw
                        ? 'wss://gateway.example.com'
                        : vnc && transport == 'wss'
                        ? 'wss://host.example/websockify'
                        : 'device.local:${kind!.port}',
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: name,
                  enabled: !busy,
                  decoration: const InputDecoration(
                    labelText: 'Server name (optional)',
                  ),
                  textInputAction: editing ? TextInputAction.next : null,
                  onSubmitted: !editing && (kind == null || rdp)
                      ? (_) => submit()
                      : null,
                ),
              ],
              if (editing) ...[
                const SizedBox(height: 16),
                if (moved) ...[
                  const Text(
                    'Enter credentials for the new address. The previous password won’t be reused.',
                    style: caption,
                  ),
                  const SizedBox(height: 12),
                ],
              ],
              if (kind != null) ...[
                if (initial) const SizedBox(height: 16),
                if (!initial && !editing && widget.server != null)
                  Text(widget.server!.url.authority, style: caption),
                if (pinTransport && pin != null) ...[
                  const Text(
                    'Verify this SHA-256 fingerprint with the host before connecting. It will be checked on every connection.',
                    style: caption,
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    ssh
                        ? pin!
                        : pin!.replaceAllMapped(
                            RegExp('.{4}'),
                            (m) => '${m[0]} ',
                          ),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: mint,
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                if ((rdp || ssh || ve || proxmox) && !needsPin) ...[
                  TextField(
                    controller: user,
                    enabled: !busy,
                    onChanged: (_) => setState(() {}),
                    autofocus: widget.server == null,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: proxmox
                          ? 'User or API token ID'
                          : ve
                          ? 'Username for X509Plain (optional)'
                          : 'Username',
                      hintText: proxmox
                          ? 'user@realm or user@realm!token'
                          : rdp
                          ? r'DOMAIN\user or user@domain'
                          : null,
                      helperText: ve ? 'Leave blank for X509Vnc.' : null,
                    ),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: 16),
                ],
                if (!needsPin) ...[
                  if (ssh) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Use SSH private key'),
                      value: keyAuth,
                      onChanged: busy
                          ? null
                          : (v) => setState(() {
                              keyAuth = v;
                              privateKey = null;
                              password.clear();
                              reveal = false;
                            }),
                    ),
                    if (keyAuth) ...[
                      OutlinedButton.icon(
                        onPressed: busy ? null : pickKey,
                        icon: const Icon(Icons.key),
                        label: Text(
                          privateKey != null
                              ? 'Key selected · Replace'
                              : hasPassword
                              ? 'Replace saved key'
                              : 'Import private key',
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                  TextField(
                    controller: password,
                    autofocus: !initial && !editing && pin == null,
                    enabled: !busy,
                    obscureText: !reveal,
                    inputFormatters: peer ? const [CodeFormatter()] : null,
                    textCapitalization: peer
                        ? TextCapitalization.characters
                        : TextCapitalization.none,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: proxmox
                          ? (user.text.contains('!')
                                ? 'API token secret'
                                : 'Password')
                          : claw
                          ? 'Gateway token'
                          : peer
                          ? "Pairing code"
                          : ssh && keyAuth
                          ? "Key passphrase (optional)"
                          : ssh || (ve && user.text.trim().isNotEmpty) || rdp
                          ? 'Password'
                          : kind!.viewOnly
                          ? 'Temporary password'
                          : 'VNC password',
                      suffixIcon: visibilityButton(),
                      helperMaxLines: 3,
                      helperText: proxmox
                          ? (hasPassword
                                ? 'Leave blank to keep these credentials.'
                                : 'For two-factor accounts, use a scoped API token.')
                          : claw
                          ? (hasPassword
                                ? 'Leave blank to keep this pairing.'
                                : pairedGateway != null
                                ? 'Leave blank to use the pairing from ${pairedGateway!.label}.'
                                : 'Approve ScreenRobin in OpenClaw Devices if prompted, then retry.')
                          : peer
                          ? (hasPassword
                                ? "Leave blank to keep this pairing."
                                : "Enter the one-time code from the host.")
                          : ssh && keyAuth
                          ? null
                          : hasPassword
                          ? 'Leave blank to keep this account’s password.'
                          : ssh || (ve && user.text.trim().isNotEmpty)
                          ? null
                          : rdp
                          ? (user.text.trim().isEmpty
                                ? 'Leave both fields blank to sign in on the remote PC if supported.'
                                : null)
                          : '1–8 characters · separate from your login',
                    ),
                    onSubmitted: (_) => submit(),
                  ),
                  if (!kind!.viewOnly)
                    CheckboxListTile(
                      value: remember && (!rdp || user.text.trim().isNotEmpty),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        ssh && keyAuth
                            ? 'Remember key and passphrase'
                            : proxmox
                            ? 'Remember credentials'
                            : ssh || rdp || ve
                            ? 'Remember password'
                            : kind == DeviceKind.rtc || claw
                            ? 'Remember pairing'
                            : 'Remember VNC password',
                      ),
                      subtitle: Text(
                        Platform.isIOS || Platform.isMacOS
                            ? 'Save securely in Keychain on this device.'
                            : 'Save in secure storage on this device.',
                      ),
                      onChanged: busy || (rdp && user.text.trim().isEmpty)
                          ? null
                          : (v) => setState(() => remember = v!),
                    ),
                  const SizedBox(height: 12),
                ],
                if (initial || claw && !editing) Text(kind!.guide),
                if (vnc && transport == "vnc") ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Use a trusted private network or VPN. Classic VNC does not encrypt screen or keyboard traffic. Never expose it to the internet.',
                    style: TextStyle(color: Color(0xfff6b57d), fontSize: 13),
                  ),
                ],
              ] else if (!needsPin) ...[
                if (pin != null) ...[
                  const Text(
                    'Verify this SHA-256 certificate fingerprint before signing in. The app will remember it.',
                    style: caption,
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    pin!.replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} '),
                    style: const TextStyle(
                      fontSize: 12,
                      color: mint,
                      fontFamily: 'monospace',
                    ),
                  ),
                ] else if (!editing)
                  Text(widget.server!.url.origin, style: caption),
                const SizedBox(height: 20),
                TextField(
                  controller: user,
                  enabled: !busy,
                  onChanged: (_) => setState(() {}),
                  autocorrect: false,
                  decoration: const InputDecoration(labelText: 'Username'),
                ),
                const SizedBox(height: 16),
                TextField(
                  autofocus: !editing,
                  enabled: !busy,
                  controller: password,
                  obscureText: !reveal,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: 'Password',
                    suffixIcon: visibilityButton(),
                    helperMaxLines: 2,
                    helperText:
                        editing && !moved && user.text.trim() == initialUser
                        ? 'Leave blank to keep the current sign-in.'
                        : null,
                  ),
                  onSubmitted: (_) => submit(),
                ),
              ],
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: busy ? null : submit,
          child: Text(
            busy
                ? 'Connecting…'
                : proxmox && !needsPin && (widget.server == null || moved)
                ? 'Find VMs'
                : claw && !editing && !needsPin
                ? 'Find desktops'
                : editing
                ? (needsPin ? 'Continue' : 'Save')
                : pinTransport
                ? (initial
                      ? 'Continue'
                      : widget.server == null
                      ? 'Save & connect'
                      : 'Save')
                : kind != null
                ? (initial
                      ? (kind!.viewOnly ? 'Save & watch' : 'Save & connect')
                      : 'Save')
                : initial
                ? 'Continue'
                : 'Sign in',
          ),
        ),
      ],
    );
  }
}

class RemotePair extends StatefulWidget {
  const RemotePair(
    this.lib, {
    this.existing,
    this.editing = false,
    this.active = false,
    super.key,
  });
  final Library lib;
  final Server? existing;
  final bool editing, active;
  @override
  State<RemotePair> createState() => _RemotePairState();
}

class _RemotePairState extends State<RemotePair> {
  final code = TextEditingController();
  late final label = TextEditingController(text: widget.existing?.label);
  bool busy = false;
  String? error;
  @override
  void dispose() {
    code.dispose();
    label.dispose();
    super.dispose();
  }

  Future<void> paste() async {
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (!mounted || busy) return;
      if (!validCode(text)) {
        setState(
          () => error = 'Copy just the eight characters shown on the host.',
        );
        return;
      }
      final value = displayCode(normalizeCode(text));
      code.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
      setState(() => error = null);
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Paste is unavailable. Type the code instead.');
      }
    }
  }

  Future<void> submit() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      var old = widget.existing;
      final name = label.text.trim();
      if (old != null && widget.editing && code.text.trim().isEmpty) {
        if (name.isNotEmpty) old.rename(name);
        Navigator.pop(context, old);
        return;
      }
      if (widget.active) {
        throw const Problem('Disconnect the viewer before pairing again.');
      }
      if (!validCode(code.text)) {
        throw Problem(
          normalizeCode(code.text).length == 8
              ? 'Check the code. It never uses I, O, 0 or 1.'
              : 'Enter all eight characters shown on the host.',
        );
      }
      final record = await findRemote(code.text);
      if (!mounted) return;
      if (old != null && (old.url != record.address || old.pin != record.pin)) {
        throw const Problem(
          'This is a different device. Add it as a new connection.',
        );
      }
      old ??= widget.lib.servers
          .where((s) => s.url == record.address)
          .firstOrNull;
      if (old != null && old.pin != record.pin) {
        throw const Problem('This device’s identity has changed.');
      }
      final grant = await PeerSignal.enroll(
        record.address,
        record.pin,
        code.text,
      );
      var fallback = 'Remote screen';
      for (var n = 2; widget.lib.servers.any((s) => s.label == fallback); n++) {
        fallback = 'Remote screen $n';
      }
      final server =
          old ??
          Server(
            name.isEmpty ? fallback : name,
            record.address,
            record.pin,
            widget.lib.cache,
            device: DirectDevice(
              DeviceKind.rtc,
              record.address,
              fingerprint: record.pin,
            ),
          );
      await server.unlockDevice(grant.token, remember: grant.permanent);
      if (old == null) {
        widget.lib.install(server);
      } else if (name.isNotEmpty) {
        server.rename(name);
      }
      if (mounted) Navigator.pop(context, server);
    } catch (e) {
      error = e is Problem ? e.message : 'Could not reach the host. Check the internet connection and try again.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    title: DialogHeading(
      Icons.pin_outlined,
      widget.editing ? 'Edit remote screen' : 'Enter a code',
      tint: mint,
    ),
    scrollable: true,
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.active
                ? 'Disconnect the viewer to pair again. You can rename this screen now.'
                : widget.editing
                ? 'Leave the code blank to rename this screen. Enter a new code to replace the saved pairing.'
                : 'Ask the person sharing their screen for the eight characters shown in ScreenRobin.',
          ),

          const SizedBox(height: 16),
          // Keep the entire invitation visible beside Paste on small phones.
          // Leave instructions, errors and actions at the user's text size.
          MediaQuery.withClampedTextScaling(
            maxScaleFactor: ((MediaQuery.sizeOf(context).width - 166) / 140)
                .clamp(1.0, 1.9),
            child: TextField(
              controller: code,
              inputFormatters: const [CodeFormatter()],
              textInputAction: TextInputAction.go,
              onChanged: (_) => setState(() => error = null),
              enabled: !busy && !widget.active,
              autofocus: !widget.editing,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 24,
                letterSpacing: 2,
              ),
              decoration: InputDecoration(
                labelText: widget.editing ? 'New code' : 'Pairing code',
                hintText: 'XXXX-XXXX',
                suffixIcon: widget.active
                    ? null
                    : IconButton(
                        tooltip: code.text.isEmpty
                            ? 'Paste code'
                            : 'Clear code',
                        onPressed: busy
                            ? null
                            : code.text.isEmpty
                            ? paste
                            : () => setState(() {
                                code.clear();
                                error = null;
                              }),
                        icon: Icon(
                          code.text.isEmpty
                              ? Icons.content_paste_rounded
                              : Icons.clear_rounded,
                        ),
                      ),
              ),
              onSubmitted: (_) => submit(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: label,
            textInputAction: TextInputAction.done,
            enabled: !busy,
            decoration: const InputDecoration(labelText: 'Name (optional)'),
            onSubmitted: (_) => submit(),
          ),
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
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: busy ? null : submit,
        child: Text(
          busy
              ? 'Connecting…'
              : widget.editing
              ? 'Save'
              : 'Connect',
        ),
      ),
    ],
  );
}
