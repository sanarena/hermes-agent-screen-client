import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'hermes.dart';

/// The helper owns one advisory lock per Desktop. Closing this channel releases
/// the lock without interrupting video, cursor updates or clipboard observation.
class AgentZeroControl {
  AgentZeroControl(this._client);
  final SSHClient _client;
  SSHSession? _channel;
  Timer? _timer;
  String? _epoch;
  Completer<String>? _response;
  bool _closed = false;
  bool _legacy = false;
  bool? coordinated;
  void Function()? onLost;

  static const _timeout = Duration(seconds: 9);
  static final _grant = RegExp(r'^(held|local) ([a-f0-9]{32})$');

  Future<bool> take({required bool resume}) async {
    if (_legacy) return true;
    if (resume && _epoch == null) return false;
    final channel = await _client
        .execute(r'$HOME/.local/bin/screenrobin-agent-zero --control')
        .timeout(_timeout);
    if (_closed) {
      channel.close();
      return false;
    }
    _channel = channel;
    final errors = channel.stderr
        .cast<List<int>>()
        .transform(utf8.decoder)
        .join()
        .catchError((_) => '');
    channel.stdout
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (_channel != channel) return;
            final response = _response;
            if (response == null || response.isCompleted) {
              _lost(channel);
            } else {
              response.complete(line);
            }
          },
          onDone: () => _lost(channel),
          onError: (_) => _lost(channel),
        );
    try {
      final reply = await _command(resume ? 'resume $_epoch' : 'take');
      if (reply == 'busy' || reply == 'changed') {
        _epoch = null;
        _stop();
        return false;
      }
      final match = _grant.firstMatch(reply);
      if (match == null || _channel != channel) {
        throw const Problem('Agent Zero control unavailable.');
      }
      coordinated = match[1] == 'held';
      _epoch = match[2];
      _timer = Timer.periodic(const Duration(seconds: 4), (_) async {
        if (_response != null) return;
        try {
          if (await _command('ping') != 'pong') _lost(channel);
        } catch (_) {
          _lost(channel);
        }
      });
      return true;
    } catch (_) {
      _stop();
      // Only a known pre-handoff helper may use the old local toggle.
      if (!resume &&
          (await errors.timeout(_timeout)).trim() ==
              'Run this helper from ScreenRobin over SSH.') {
        coordinated = false;
        return _legacy = true;
      }
      rethrow;
    }
  }

  Future<String> _command(String command) async {
    final response = _response = Completer<String>();
    try {
      _channel!.write(Uint8List.fromList(utf8.encode('$command\n')));
      return await response.future.timeout(_timeout);
    } finally {
      _response = null;
    }
  }

  Future<void> release() async {
    if (_channel == null) return;
    _timer?.cancel();
    try {
      // A heartbeat may already be awaiting its response.
      await _response?.future.timeout(_timeout);
      if (await _command('release') != 'released') {
        throw const Problem('Agent Zero did not confirm hand-back.');
      }
    } finally {
      _stop();
    }
  }

  void _lost(SSHSession channel) {
    if (_channel != channel) return;
    final held = _timer?.isActive == true;
    _stop();
    if (held) onLost?.call();
  }

  void _stop() {
    _timer?.cancel();
    final pending = _response;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const Problem('Agent Zero control disconnected.'));
    }
    final channel = _channel;
    _channel = null;
    channel?.close();
  }

  void close() {
    _closed = true;
    _stop();
  }
}
