import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hermes.dart';

class Server extends ChangeNotifier {
  final String label;
  final Uri url;
  final String pin;
  final Map<String, String> names;
  final Set<String> running;
  final Set<String> stars;
  final void Function() cache;
  bool loading = false,
      fresh = false,
      temporary = false,
      removed = false,
      locked = true;
  String? error;
  int lastSync = 0;
  late Hermes api;
  Future<Rpc>? _opening;
  Rpc? _gateway;
  static const storage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  String get key => 'session-${digest('$url|$pin')}';
  Future<void> _writing = Future.value();
  Future<void> _save(String value) => _writing = _writing.then((_) async {
    try {
      if (removed || value == '{}') {
        await storage.delete(key: key);
      } else {
        await storage.write(key: key, value: value);
      }
    } catch (_) {
      temporary = true;
    }
  });
  Server(this.label, this.url, this.pin, this.cache, {Json? data})
    : names = Map.from(data?['names'] ?? {}),
      running = Set.from(data?['running'] ?? []),
      stars = Set.from(data?['stars'] ?? []) {
    api = Hermes(url, pin, {}, _save);
  }
  Json toJson() => {
    'label': label,
    'url': url.origin,
    'pin': pin,
    'names': names,
    'running': running.toList(),
    'stars': stars.toList(),
  };
  Future<void> restore() async {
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
      if (!locked) unawaited(refresh());
    }
  }

  Future<void> prepare() async {
    if (!locked || removed) return;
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
    if (removed || locked || running.contains(name)) return;
    running.add(name);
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

  Future<void> _live() async {
    final live = await api.live();
    if (live != null) {
      running
        ..clear()
        ..addAll(live);
    } else {
      if (names.isEmpty) await _profiles();
      final rpc = await gateway();
      final queue = names.keys.toList();
      final found = <String>{};
      Future<void> worker() async {
        while (queue.isNotEmpty && !removed) {
          final name = queue.removeLast();
          final result = await rpc.call('display.status', name);
          if (result['running'] == true) found.add(name);
        }
      }

      await Future.wait(List.generate(3, (_) => worker()));
      running
        ..clear()
        ..addAll(found);
    }
    lastSync = DateTime.now().millisecondsSinceEpoch;
    fresh = true;
    if (!removed) {
      cache();
      notifyListeners();
    }
  }

  Future<void> refresh({bool full = true}) async {
    if (loading || removed || locked) return;
    loading = true;
    // A routine refresh shouldn't animate or rebuild the library while waiting.
    if (!fresh || error != null) {
      error = null;
      notifyListeners();
    }
    try {
      await Future.wait([_live(), if (full) _profiles()]);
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
  final SharedPreferences prefs;
  final List<Server> servers = [];
  Library(this.prefs) {
    final saved = prefs.getString('servers');
    if (saved != null) {
      for (final data in jsonDecode(saved)) {
        add(data['label'], Uri.parse(data['url']), data['pin'], data: data);
      }
    }
    for (final s in servers) {
      unawaited(s.restore());
    }
  }

  Server add(String label, Uri url, String pin, {Json? data}) {
    final server = Server(label, url, pin, cache, data: data);
    servers.add(server);
    server.addListener(notifyListeners);
    if (data == null) {
      cache();
      notifyListeners();
    }
    return server;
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
