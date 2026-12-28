import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'device_preview_store.dart';
import 'hermes.dart';
import 'library.dart';

typedef _Key = (Server, String);

class _Snapshot extends ChangeNotifier {
  MemoryImage? image;
  DateTime? taken, changed, checked;
  DateTime due = DateTime(0);
  String? tag;
  bool failed = false;
  bool current = false, restored = false;
  DateTime? written;
  int failures = 0;
  int idle = 0;
  static const interval = Duration(seconds: 3);
  bool get stale =>
      !failed &&
      checked != null &&
      clock.now().difference(checked!) >= interval;
  Future<void>? pending;
  void publish() => notifyListeners();
  bool get attached => hasListeners;
  void evict() {
    image?.evict();
    image = null;
  }
}

/// One bounded in-memory cache for the library. Images never go to preferences.
/// Re-check membership and visibility *after* waiting for the host's queue.
class PreviewCache {
  final DevicePreviewStore store;
  PreviewCache({DevicePreviewStore? store})
    : store = store ?? DevicePreviewStore();
  final _devices = <Server, String>{};

  // Track even cards that have never scrolled into view. A forgotten server
  // or a changed account must discard its old file, including pending writes.
  void track(Iterable<Server> servers) {
    _devices.removeWhere((s, id) {
      if (!s.removed && s.previewId == id) return false;
      final old = _images.remove((s, Server.desktop));
      old?.evict();
      old?.publish();
      unawaited(store.forget(id));
      return true;
    });
    for (final s in servers.where((s) => s.direct && !s.ssh)) {
      _devices.putIfAbsent(s, () => s.previewId);
    }
    prune();
  }

  void _save(Server s, _Snapshot entry) {
    if (s.device!.kind.viewOnly ||
        entry.image == null ||
        entry.taken == null ||
        entry.written == entry.taken) {
      return;
    }
    entry.written = entry.taken;
    unawaited(
      store.write(s.previewId, (
        taken: entry.taken!,
        bytes: entry.image!.bytes,
      )),
    );
  }

  void frame(Server s, String id, Uint8List bytes, DateTime taken) {
    if (disposed ||
        s.removed ||
        !s.direct ||
        id != s.previewId ||
        bytes.isEmpty ||
        bytes.length > DevicePreviewStore.maxBytes) {
      return;
    }
    final entry = _at((s, Server.desktop));
    entry.evict();
    entry.image = MemoryImage(bytes);
    entry.taken = taken;
    entry.current = true;
    entry.restored = true;
    if (entry.written == null ||
        taken.difference(entry.written!).inSeconds >= 45) {
      _save(s, entry);
    }
    entry.publish();
  }

  void disconnected(Server s) {
    final entry = _images[(s, Server.desktop)];
    if (entry == null || !entry.current) return;
    entry.current = false;
    if (s.device!.kind.viewOnly) {
      entry.evict();
    } else {
      _save(s, entry);
    }
    entry.publish();
  }

  Future<void> _restore(_Key key, _Snapshot entry) async {
    final s = key.$1;
    if (entry.restored || s.device!.kind.viewOnly) return;
    entry.restored = true;
    final id = s.previewId;
    final saved = await store.read(id);
    if (disposed ||
        saved == null ||
        _images[key] != entry ||
        entry.image != null ||
        s.removed ||
        s.previewId != id) {
      return;
    }
    entry.image = MemoryImage(saved.bytes);
    entry.written = entry.taken = saved.taken;
    entry.publish();
  }

  final _images = <_Key, _Snapshot>{};
  final _queues = <Server, Future<void>>{};
  bool disposed = false;
  _Snapshot _at(_Key k) {
    final item = _images.remove(k) ?? _Snapshot();
    _images[k] = item;
    while (_images.length > 32) {
      // A mounted surface must keep its notifier until it leaves the tree.
      final victim = _images.keys
          .where(
            (id) => id != k && !_images[id]!.current && !_images[id]!.attached,
          )
          .firstOrNull;
      if (victim == null) break;
      _images.remove(victim)!.evict();
    }
    return item;
  }

  void prune() {
    _images.removeWhere((key, entry) {
      final s = key.$1;
      final drop =
          disposed ||
          s.removed ||
          (!s.direct && (s.locked || !s.running.contains(key.$2)));
      if (drop) entry.evict();
      return drop;
    });
  }

  void clear() {
    unawaited(store.clear());
    for (final item in _images.values) {
      item.evict();
    }
    _images.clear();
  }

  void dispose() {
    for (final s in _devices.keys) {
      final item = _images[(s, Server.desktop)];
      if (item != null && item.current) _save(s, item);
    }
    disposed = true;
    prune();
  }

  Future<void> _fetch(
    _Key key,
    _Snapshot entry,
    bool miniature,
    bool Function() visible,
  ) {
    final s = key.$1;
    if (disposed) return Future.value();
    if (entry.pending != null) return entry.pending!;
    bool valid() =>
        !disposed &&
        _images[key] == entry &&
        !s.locked &&
        !s.removed &&
        s.running.contains(key.$2);
    final request = (_queues[s] ?? Future<void>.value()).then((_) async {
      try {
        if (!valid() || !visible()) return;
        final result = await s.api.preview(
          key.$2,
          known: entry.tag,
          // Shared server cache enforces a three-second minimum, including
          // when several clients are looking at the same desktop.
          refresh: true,
        );
        if (!valid()) return;
        final now = clock.now();
        // A host can confirm an unchanged preview without recapturing it.
        // Toggling filters should not recheck that same image immediately.
        entry.checked = now;
        if (result['bytes'].isNotEmpty) {
          if (entry.tag != null && entry.tag != result['id']) {
            entry.changed = now;
          }
          entry.idle = 0;
          entry.evict();
          entry.image = MemoryImage(result['bytes']);
          entry.tag = result['id'];
        } else if (entry.image == null) {
          throw const Problem('Missing image');
        } else if (entry.idle < 2) {
          entry.idle++;
        }
        entry.taken = now.subtract(Duration(seconds: result['age']));
        // Visible cards track changing screens quickly. Tiny switcher
        // images and unchanged screens can afford to wait longer.
        final periods = 1 + entry.idle + (miniature ? 1 : 0);
        final interval = _Snapshot.interval * periods;
        entry.due = entry.taken!.add(interval);
        if (!entry.due.isAfter(now)) entry.due = now.add(interval);
        entry.failed = false;
        entry.failures = 0;
      } catch (e) {
        if (!valid()) return;
        if (e is Problem && [401, 403, 302, 404].contains(e.code)) {
          entry.evict();
          entry.tag = null;
          entry.taken = null;
        }
        entry.failed = true;
        entry.failures++;
        entry.due = clock.now().add(
          Duration(seconds: (10 * entry.failures).clamp(10, 90)),
        );
      } finally {
        entry.pending = null;
        if (valid()) entry.publish();
      }
    });
    entry.pending = request;
    _queues[s] = request;
    return request.whenComplete(() {
      if (_queues[s] == request) _queues.remove(s);
    });
  }
}

class PreviewSurface extends StatefulWidget {
  final Server server;
  final String profile;
  final PreviewCache cache;
  final int refresh;
  final Widget fallback;
  final bool miniature;
  const PreviewSurface(
    this.server,
    this.profile,
    this.cache,
    this.refresh, {
    required this.fallback,
    this.miniature = false,
    super.key,
  });
  @override
  State<PreviewSurface> createState() => _PreviewSurfaceState();
}

class _PreviewSurfaceState extends State<PreviewSurface>
    with WidgetsBindingObserver {
  ScrollPosition? position;
  Timer? timer;
  bool enabled = false,
      foreground = true,
      force = false,
      scheduled = false,
      onscreen = false;
  late _Snapshot entry;
  _Key get id => (widget.server, widget.profile);
  bool get allowed =>
      mounted &&
      enabled &&
      foreground &&
      (widget.server.direct ||
          (widget.server.fresh &&
              widget.server.running.contains(widget.profile) &&
              !widget.server.locked)) &&
      !widget.server.removed;

  bool windowVisible(AppLifecycleState state) =>
      state == AppLifecycleState.resumed ||
      (Platform.isMacOS && state == AppLifecycleState.inactive);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final stage = WidgetsBinding.instance.lifecycleState;
    foreground = stage == null || windowVisible(stage);
    entry = widget.cache._at(id);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    enabled = TickerMode.valuesOf(context).enabled;
    if (!enabled) onscreen = false;
    final next = Scrollable.maybeOf(context)?.position;
    if (position != next) {
      position?.removeListener(scrolled);
      position?.isScrollingNotifier.removeListener(scrolled);
      position = next;
      position?.addListener(scrolled);
      position?.isScrollingNotifier.addListener(scrolled);
    }
    schedule();
  }

  @override
  void didUpdateWidget(PreviewSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.profile != oldWidget.profile ||
        widget.server != oldWidget.server) {
      entry = widget.cache._at(id);
    }
    if (widget.refresh != oldWidget.refresh) force = true;
    schedule();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = windowVisible(state);
    if (!foreground) onscreen = false;
    schedule();
  }

  void scrolled() {
    timer?.cancel();
    if (allowed) timer = Timer(const Duration(milliseconds: 145), check);
  }

  void schedule() {
    timer?.cancel();
    if (!allowed || scheduled) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      check();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool inView() {
    if (!allowed || (position?.isScrollingNotifier.value ?? false)) {
      return false;
    }
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final window = RenderAbstractViewport.maybeOf(box);
    if (window == null) return true;
    final area = MatrixUtils.transformRect(
      box.getTransformTo(window),
      box.paintBounds,
    );
    return area.overlaps(window.paintBounds);
  }

  Future<void> check() async {
    if (!mounted) return;
    timer?.cancel();
    final on = inView();
    if (!on) {
      onscreen = false;
      return;
    }
    final current = widget.cache._at(id);
    if (!identical(current, entry)) {
      setState(() => entry = current);
    }
    if (widget.server.direct) {
      await widget.cache._restore(id, entry);
      return;
    }
    if (!onscreen && entry.stale) force = true;
    onscreen = true;
    if (force || !clock.now().isBefore(entry.due)) {
      force = false;
      await widget.cache._fetch(id, current, widget.miniature, inView);
      if (!mounted || entry != current || !inView()) return;
    }
    final ms = entry.due
        .difference(clock.now())
        .inMilliseconds
        .clamp(500, 90000);
    timer?.cancel();
    timer = Timer(Duration(milliseconds: ms + 50), check);
  }

  @override
  void dispose() {
    timer?.cancel();
    position?.removeListener(scrolled);
    position?.isScrollingNotifier.removeListener(scrolled);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: entry, builder: (_, _) => render());
  }

  Future<void> inspect(MemoryImage image, String stamp) async {
    final s = widget.server;
    final profile = widget.profile;
    final name = s.names[profile] ?? profile;
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog.fullscreen(
        backgroundColor: const Color(0xff080d15),
        child: SafeArea(
          child: Column(
            children: [
              Row(
                children: [
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      s.direct ? name : '$name · ${s.label}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ListenableBuilder(
                    listenable: entry,
                    builder: (_, _) => Text(
                      s.direct
                          ? '${entry.current ? "Snapshot" : "Cached"} · $stamp'
                          : stamp,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close preview',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              Expanded(
                child: ListenableBuilder(
                  listenable: Listenable.merge([s, entry]),
                  builder: (_, _) =>
                      s.removed ||
                          (s.direct
                              ? entry.image == null
                              : s.locked || !s.running.contains(profile))
                      ? const Center(child: Text('Preview unavailable'))
                      : InteractiveViewer(
                          maxScale: 6,
                          child: SizedBox.expand(
                            child: Image(
                              image: image,
                              fit: BoxFit.contain,
                              filterQuality: FilterQuality.medium,
                            ),
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget render() {
    final taken = entry.taken;
    final image =
        widget.server.removed ||
            (!widget.server.direct &&
                (widget.server.locked ||
                    !widget.server.running.contains(widget.profile)))
        ? null
        : entry.image;
    if (image == null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.fallback,
          if (entry.failed && !widget.miniature)
            const Center(
              child: Text(
                'Preview unavailable',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ),
        ],
      );
    }
    final direct = widget.server.direct;
    final cached = direct && !entry.current;
    final stamp = widget.miniature || taken == null
        ? ''
        : [
            if (direct && !DateUtils.isSameDay(taken, clock.now()))
              MaterialLocalizations.of(context).formatShortDate(taken),
            TimeOfDay.fromDateTime(taken).format(context),
          ].join(' ');
    final badge = direct
        ? '${cached ? "Cached" : "Connected"} · $stamp'
        : '${entry.failed || !widget.server.fresh ? "Last seen " : ""}$stamp';
    final picture = ColoredBox(
      color: const Color(0xff080d15),
      child: Image(
        image: image,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: widget.miniature,
        semanticLabel: widget.miniature
            ? null
            : '${widget.server.names[widget.profile] ?? widget.profile} preview · $badge',
        errorBuilder: (_, _, _) => widget.fallback,
      ),
    );
    if (widget.miniature) return picture;
    return Stack(
      fit: StackFit.expand,
      children: [
        GestureDetector(
          onLongPress: () => inspect(image, stamp),
          child: picture,
        ),
        if (!entry.failed &&
            entry.changed != null &&
            clock.now().difference(entry.changed!).inSeconds < 12)
          const Positioned(
            left: 10,
            bottom: 9,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Color(0xe00a101a),
                borderRadius: BorderRadius.all(Radius.circular(7)),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Text(
                  'Activity',
                  style: TextStyle(fontSize: 11, color: Color(0xff70ead1)),
                ),
              ),
            ),
          ),
        Positioned(
          right: 10,
          bottom: 9,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: const Color(0xc00a101a),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    cached || entry.failed || !widget.server.fresh
                        ? Icons.history
                        : direct
                        ? Icons.circle
                        : Icons.schedule_rounded,
                    size: direct && !cached ? 8 : 13,
                    color: cached
                        ? const Color(0xffffcc83)
                        : direct
                        ? const Color(0xff70ead1)
                        : Colors.white70,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    badge,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Colors.white,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
