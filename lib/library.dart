import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hermes.dart';
import 'direct.dart';

enum ScreenSupport { installed, missing, unsupported, unknown }

class Server extends ChangeNotifier {
  String label;
  String hermesUsername;
  final DirectDevice? device;
  bool get ssh => device?.ssh == true;
  bool get direct => device != null;
  String get account => device == null
      ? hermesUsername
      : device!.interactive
      ? ''
      : device!.username;
  static bool supportsAccounts(Uri url) => const {
    'rdp',
    'proxmox',
    'ssh',
    'vencrypt',
    'https',
    'agentzero',
    'openclaw',
    'openclaw+local',
  }.contains(url.scheme);

  // Persist the card identity independently of editable usernames and labels.
  // Legacy cards keep their original keys, including SSH gateway references.
  final String? connectionId;
  static String _newId() {
    final random = Random.secure();
    return base64Url.encode(List.generate(16, (_) => random.nextInt(256)));
  }

  bool remembersPassword = false;
  Future<void>? restoringPassword;
  String get endpoint => direct ? url.toString() : url.origin;
  static const desktop = 'desktop';
  String get previewId => digest(
    jsonEncode([
      endpoint,
      pin,
      device!.kind.name,
      device!.username,
      device!.interactive,
      if (device!.via != null) device!.via,
      if (connectionId != null) connectionId,
    ]),
  );

  Future<void> unlockDevice(
    String password, {
    required bool remember,
    String? account,
    bool? keyAuth,
  }) async {
    final d = device!;
    final username = account ?? d.username;
    final useKey = keyAuth ?? d.keyAuth;
    final save = remember && !device!.kind.viewOnly;
    try {
      if (save) {
        // A stale card must never interpret a private key as a password.
        final stored = d.usesSshLogin
            ? jsonEncode({
                'user': username,
                'keyAuth': useKey,
                'value': password,
              })
            : password;
        await storage.write(key: key, value: stored);
      } else {
        await storage.delete(key: key);
      }
      temporary = false;
    } catch (_) {
      if (remembersPassword) {
        throw const Problem(
          'Could not update the saved password. Please retry.',
        );
      }
      temporary = save;
    }
    if (removed) return;
    remembersPassword = save && !temporary;
    d
      ..password = password
      ..username = username
      ..keyAuth = useKey;
    locked = false;
    fresh = true;
    notifyListeners();
  }

  void rename(String value) {
    label = value;
    if (direct) names[desktop] = label;
    cache();
    notifyListeners();
  }

  Future<void> configureRdp(
    RdpSignIn method,
    String username,
    String password, {
    required bool remember,
  }) async {
    final d = device!;
    if (d.kind != DeviceKind.rdp) throw StateError('Expected RDP');
    if (method != RdpSignIn.windowsScreen) {
      // A blank field preserves an existing password only for the same account.
      final reuse = password.isEmpty && username == d.username;
      final value = reuse ? d.password : password;
      if (value == null || value.isEmpty || value.contains('\x00')) {
        throw const Problem('Enter the account password.');
      }
      if (!reuse || remember != remembersPassword) {
        await unlockDevice(value, remember: remember, account: username);
      }
      d.username = username;
    }
    d.signIn = method;
    locked = false;
    cache();
    notifyListeners();
  }

  final Uri url;
  final String pin;
  final Map<String, String> names;
  final Set<String> running;
  final Set<String> stars;
  final Set<String> _swappedButtons;
  bool swapsButtons(String profile) => _swappedButtons.contains(profile);

  void setSwapButtons(String profile, bool value) {
    if (removed ||
        ssh ||
        device?.kind.viewOnly == true ||
        swapsButtons(profile) == value) {
      return;
    }
    if (value) {
      _swappedButtons.add(profile);
    } else {
      _swappedButtons.remove(profile);
    }
    cache();
    notifyListeners();
  }

  final void Function() cache;
  bool loading = false,
      fresh = false,
      temporary = false,
      removed = false,
      locked = true;
  String? error;
  int lastSync = 0;
  final _support = <String, ScreenSupport>{};
  DateTime? _checkedAt;
  bool _noDisplayApi = false;

  ScreenSupport get screenSupport {
    if (running.isNotEmpty) return ScreenSupport.installed;
    if (_noDisplayApi) return ScreenSupport.unsupported;
    if (_support.containsValue(ScreenSupport.installed)) {
      return ScreenSupport.installed;
    }
    if (_support.isEmpty || _support.containsValue(ScreenSupport.unknown)) {
      return ScreenSupport.unknown;
    }
    return _support.containsValue(ScreenSupport.missing)
        ? ScreenSupport.missing
        : ScreenSupport.unsupported;
  }

  ScreenSupport? unavailable(String name) {
    if (locked || !fresh || running.contains(name)) return null;
    if (_noDisplayApi) return ScreenSupport.unsupported;
    final value = _support[name];
    return value == ScreenSupport.missing || value == ScreenSupport.unsupported
        ? value
        : null;
  }

  late Hermes api;
  Future<Rpc>? _opening;
  Rpc? _gateway;
  static const storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  String get key {
    final route = device?.via;
    final base = route == null ? '$url|$pin' : '$url|$pin|$route';
    return 'session-${digest(connectionId == null ? base : '$base|card:$connectionId')}';
  }

  Future<void> _writing = Future.value();
  Future<void> _save(String value) => _writing = _writing.then((_) async {
    try {
      if (removed || !direct && value == '{}') {
        await storage.delete(key: key);
      } else {
        await storage.write(key: key, value: value);
      }
    } catch (_) {
      temporary = true;
    }
  });
  Server(this.label, this.url, this.pin, this.cache, {Json? data, this.device})
    : connectionId = data == null && supportsAccounts(url)
          ? _newId()
          : data?['connectionId'],
      hermesUsername = data?['hermesUsername'] ?? '',
      names = Map.from(data?['names'] ?? {}),
      running = Set.from(data?['running'] ?? []),
      _swappedButtons = Set.from(data?['swappedButtons'] ?? []),
      stars = Set.from(data?['stars'] ?? []) {
    api = Hermes(url, pin, {}, _save);
    if (direct) {
      names[desktop] = label;
      locked = !device!.interactive && device!.password == null;
      fresh = true;
    }
  }
  Json toJson() => {
    'label': label,
    'url': endpoint,
    if (connectionId != null) 'connectionId': connectionId,
    if (direct) 'device': device!.kind.name,
    if (!direct && hermesUsername.isNotEmpty) 'hermesUsername': hermesUsername,
    if (device?.via != null) 'via': device!.via,
    if (device?.usesSshLogin == true) 'keyAuth': device!.keyAuth,
    if (device?.kind == DeviceKind.rdp ||
        ssh ||
        device?.agentDesktop == true ||
        device?.kind == DeviceKind.proxmox ||
        url.scheme == 'vencrypt')
      'username': device!.username,
    if (device?.kind == DeviceKind.rdp) ...{'rdpSignIn': device!.signIn.name},
    'pin': pin,
    'names': names,
    'running': running.toList(),
    'stars': stars.toList(),
    if (_swappedButtons.isNotEmpty) 'swappedButtons': _swappedButtons.toList(),
  };
  Future<void> restore({bool refreshScreens = true}) async {
    if (direct) {
      if (!device!.kind.viewOnly) {
        try {
          final saved = await storage.read(key: key);
          if (!removed &&
              (locked || device!.interactive) &&
              saved != null &&
              saved.isNotEmpty) {
            if (device!.usesSshLogin) {
              final entry = jsonDecode(saved);
              if (entry['user'] != device!.username ||
                  entry['keyAuth'] != device!.keyAuth) {
                return;
              }
              device!.password = entry['value'] as String;
            } else {
              device!.password = saved;
            }
            remembersPassword = true;
            locked = false;
          }
        } catch (_) {
          temporary = true;
        }
      }
      if (!removed) notifyListeners();
      return;
    }
    try {
      final saved = await storage.read(key: key);
      if (removed) return;
      if (saved != null) {
        api.cookies.addAll(Map<String, String>.from(jsonDecode(saved)));
      }
    } catch (_) {
      temporary = true;
    }
    locked = !api.signedIn;
    if (!removed) {
      notifyListeners();
      if (!locked && refreshScreens) unawaited(refresh());
    }
  }

  Future<void> prepare() async {
    if (direct || !locked || removed) return;
    try {
      await api.passwordProvider();
      if (locked && !removed) {
        error = null;
        notifyListeners();
      }
    } catch (e) {
      if (locked && !removed) {
        error = explain(e);
        notifyListeners();
      }
    }
  }

  Future<void> login(String user, String password) async {
    await api.login(user, password);
    hermesUsername = user;
    cache();
    locked = false;
    error = null;
    notifyListeners();
    unawaited(refresh());
  }

  Future<Rpc> gateway() async {
    if (_gateway?.closed == false) return _gateway!;
    final opening = _opening ??= api.gateway();
    try {
      final rpc = await opening;
      if (removed || locked) {
        rpc.close();
        throw const Problem('Sign in again.');
      }
      return _gateway = rpc;
    } finally {
      if (_opening == opening) _opening = null;
    }
  }

  void screenConnected(String name) {
    if (direct || removed || locked || running.contains(name)) return;
    running.add(name);
    _support.remove(name);
    _noDisplayApi = false;
    _checkedAt = null;
    cache();
    notifyListeners();
  }

  void star(String name) {
    if (!stars.remove(name)) stars.add(name);
    cache();
    notifyListeners();
  }

  Future<void> remove() async {
    removed = true;
    _gateway?.close();
    if (api.signedIn) {
      try {
        await api
            .request('/auth/logout', post: true)
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    api.close();
    await _save('{}');
  }

  Future<void> _profiles() async {
    final results = await api.request('/api/profiles');
    final profiles = <String, String>{};
    for (final item in results['profiles']) {
      final name = item['name'] as String;
      final title = [
        item['display_name'],
        item['bot_title'],
        name,
      ].whereType<String>().firstWhere((s) => s.trim().isNotEmpty);
      profiles[name] = title;
    }
    names
      ..clear()
      ..addAll(profiles);
    if (!removed) {
      cache();
      notifyListeners();
    }
  }

  // The optional plugin lists live displays only. An empty list says
  // nothing about whether Hermes can start a screen.
  Future<void> _live(Future<void>? profiles) async {
    final live = await api.live();
    if (removed) return;
    if (live != null && live.isNotEmpty) {
      _support.clear();
      _checkedAt = null;
      _noDisplayApi = false;
      running
        ..clear()
        ..addAll(live);
    } else {
      if (profiles != null) {
        await profiles;
      } else if (names.isEmpty) {
        await _profiles();
      }
      if (removed) return;
      final reuse =
          live != null &&
          profiles == null &&
          running.isEmpty &&
          _checkedAt != null &&
          DateTime.now().difference(_checkedAt!) < const Duration(minutes: 2);
      if (!reuse) await _checkDisplays(discover: live == null);
    }
    lastSync = DateTime.now().millisecondsSinceEpoch;
    fresh = true;
    if (!removed) {
      cache();
      notifyListeners();
    }
  }

  Future<void> _checkDisplays({required bool discover}) async {
    final found = <String>{};
    final checks = <String, ScreenSupport>{};
    final queue = names.keys.toList();
    // Prefer the host's default profile. A sandbox profile may have
    // different packages, so never infer global absence from one failure.
    if (queue.remove('default')) queue.add('default');
    bool noApi = false;
    if (queue.isNotEmpty) {
      final rpc = await gateway();
      bool enough = false;
      Future<void> worker({bool firstOnly = false}) async {
        while (queue.isNotEmpty && !removed && !noApi && !enough) {
          final name = queue.removeLast();
          final Json status;
          try {
            status = await rpc.call('display.status', name);
          } on Problem catch (e) {
            if (e.code != -32601 &&
                !RegExp(
                  r'method[ -]not[ -]found',
                  caseSensitive: false,
                ).hasMatch(e.message)) {
              rethrow;
            }
            noApi = true;
            return;
          }
          if (status['running'] == true) found.add(name);
          checks[name] = switch (status) {
            {'running': true} => ScreenSupport.installed,
            {'supported': false} => ScreenSupport.unsupported,
            {'installed': false} => ScreenSupport.missing,
            {'installed': true} => ScreenSupport.installed,
            _ => ScreenSupport.unknown,
          };
          if (!discover && checks[name] == ScreenSupport.installed) {
            enough = true;
          }
          if (firstOnly) return;
        }
      }

      if (!discover) await worker(firstOnly: true);
      if (!enough && !noApi && queue.isNotEmpty) {
        await Future.wait(List.generate(3, (_) => worker()));
      }
    }
    if (removed) return;
    running
      ..clear()
      ..addAll(found);
    _support
      ..clear()
      ..addAll(checks);
    _noDisplayApi = noApi;
    _checkedAt = screenSupport == ScreenSupport.unknown ? null : DateTime.now();
  }

  Future<void> refresh({bool full = true}) async {
    if (direct || loading || removed || locked) return;
    loading = true;
    // A routine refresh shouldn't animate or rebuild the library while waiting.
    if (!fresh || error != null) {
      error = null;
      notifyListeners();
    }
    try {
      final profiles = full ? _profiles() : null;
      await Future.wait([_live(profiles), ?profiles]);
      if (_gateway == null || _gateway!.closed) {
        try {
          await gateway();
        } catch (_) {
          /* Retry on demand. */
        }
      }
    } catch (e) {
      fresh = false;
      if (e is Problem && [401, 403, 302].contains(e.code)) {
        locked = true;
        _gateway?.close();
      }
      error = explain(e);
    } finally {
      loading = false;
      if (!removed) notifyListeners();
    }
  }
}

class Library extends ChangeNotifier {
  bool alreadySaved(Uri url, String? via, String account, {Server? except}) =>
      servers.any(
        (s) =>
            s != except &&
            s.url == url &&
            s.device?.via == via &&
            (!Server.supportsAccounts(url) || s.account == account),
      );

  Server? gateway(String? key) =>
      servers.where((s) => s.ssh && s.key == key && !s.removed).firstOrNull;
  bool inUse(Server server) =>
      server.ssh && servers.any((s) => s.device?.via == server.key);
  final SharedPreferences prefs;
  final List<Server> servers = [];
  // A standalone Activity window must not start hosting, restore remote
  // desktops or write a partial library over the user's full list.
  static Future<Map<Server, String>> activityServers(
    SharedPreferences prefs,
  ) async {
    final servers = <Server, String>{};
    for (final data in (jsonDecode(
      prefs.getString('servers') ?? '[]',
    ) as List).whereType<Json>()) {
      final uri = Uri.tryParse(data['url'] ?? '');
      if (data['device'] != null || uri == null || uri.scheme != 'https') {
        continue;
      }
      final server = Server(data['label'], uri, data['pin'], () {}, data: data);
      servers[server] = server.label;
    }
    await Future.wait(
      servers.keys.map((s) => s.restore(refreshScreens: false)),
    );
    return servers;
  }

  Library(this.prefs) {
    final saved = prefs.getString('servers');
    if (saved != null) {
      for (final data in jsonDecode(saved)) {
        final uri = Uri.parse(data['url']);
        final kind = DeviceKind.values
            .where((k) => k.name == data['device'])
            .firstOrNull;
        if (kind == null && uri.scheme != 'https') continue;
        add(
          data['label'],
          uri,
          data['pin'],
          data: data,
          device: kind == null
              ? null
              : DirectDevice(
                  kind,
                  deviceAddress(uri.toString(), kind),
                  username: data['username'] ?? '',
                  keyAuth: data['keyAuth'] == true,
                  via: data['via'],
                  signIn: RdpSignIn.saved(data['rdpSignIn']),
                  fingerprint: data['pin'],
                ),
        );
      }
    }
    for (final s in servers) {
      final restoring = s.restore();
      if (s.direct) s.restoringPassword = restoring;
      unawaited(restoring);
    }
  }

  Server add(
    String label,
    Uri url,
    String pin, {
    Json? data,
    DirectDevice? device,
  }) {
    final server = Server(label, url, pin, cache, data: data, device: device);
    servers.add(server);
    server.addListener(notifyListeners);
    if (data == null) {
      cache();
      notifyListeners();
    }
    return server;
  }

  // The replacement is prepared before the old card is retired. Never copy
  // cookies, passwords or cached profile names to a different endpoint.
  void install(Server next, {Server? replacing}) {
    if (replacing == null) {
      servers.add(next);
    } else {
      final index = servers.indexOf(replacing);
      next.stars.addAll(replacing.stars);
      next._swappedButtons.addAll(replacing._swappedButtons);
      servers[index] = next;
      replacing.removeListener(notifyListeners);
      if (replacing.key == next.key) {
        // A new Hermes login at the original address shares its storage key.
        // Closing the previous client must not erase the new session.
        replacing.removed = true;
        replacing._gateway?.close();
        replacing.api.close();
      } else {
        unawaited(replacing.remove());
      }
    }
    next.addListener(notifyListeners);
    cache();
    notifyListeners();
  }

  Future<Server> signInHermes(
    String label,
    Uri url,
    String pin,
    String username,
    String password, {
    Server? replacing,
  }) async {
    // Failed edits must leave the working session and Keychain untouched.
    final trial = Hermes(url, pin, {}, (_) async {});
    try {
      await trial.login(username, password);
      final next =
          Server(
              label,
              url,
              pin,
              cache,
              data:
                  replacing != null &&
                      replacing.url == url &&
                      replacing.pin == pin
                  ? {'connectionId': replacing.connectionId}
                  : null,
            )
            ..hermesUsername = username
            ..locked = false;
      next.api.cookies.addAll(trial.cookies);
      install(next, replacing: replacing);
      await replacing?._writing;
      await next._save(jsonEncode(next.api.cookies));
      unawaited(next.refresh());
      return next;
    } finally {
      trial.close();
    }
  }

  void remove(Server s) {
    servers.remove(s);
    s.removeListener(notifyListeners);
    unawaited(s.remove());
    cache();
    notifyListeners();
  }

  void cache() => prefs.setString('servers', jsonEncode(servers));
}
