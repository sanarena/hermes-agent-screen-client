import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'cpu_load.dart';

/// One sampler per Flutter engine, shared by viewers and phone capture.
/// Read on demand so no timer survives a paused viewer or closed broadcast.
class Processor {
  static final local = Processor();
  final load = CpuLoad();
  final _clock = Stopwatch()..start();
  bool _pending = false;
  int? _last;

  int get limit {
    final now = _clock.elapsedMilliseconds;
    final age = now - (_last ?? -10000);
    if (!_pending && age >= 900) {
      if (age > 6000) load.reset();
      _last = now;
      _pending = true;
      unawaited(_read());
    }
    return load.limit;
  }

  Future<void> _read() async {
    try {
      if (Platform.isLinux) {
        final line = await File('/proc/stat')
            .openRead(0, 512)
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        final (busy, total) = CpuLoad.linux(line);
        load.counters(busy, total);
      } else {
        const channel = MethodChannel('dev.hermesscreens/windows');
        final data = await channel
            .invokeListMethod<int>('cpu')
            .timeout(const Duration(seconds: 2));
        if (data == null || data.length != 3) {
          load.reset();
        } else {
          load.counters(data[0], data[1], heat: data[2]);
        }
      }
    } catch (_) {
      // Unsupported platforms and older runners retain the requested rate.
      load.reset();
    } finally {
      _pending = false;
    }
  }
}
