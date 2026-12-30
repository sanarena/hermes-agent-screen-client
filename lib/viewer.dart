import 'dart:async';
import 'dart:io';

import 'clipboard_mirror.dart';
import 'clipboard_switch.dart';

import 'transfers.dart';

import 'package:flutter/scheduler.dart';

import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

import 'design.dart' as design;

import 'package:flutter/services.dart';

import 'desktop_cursor.dart';
import 'direct.dart';
import 'remote_cursor.dart';
import 'peer_stream.dart';
import 'peer_file_ui.dart';
import 'peer_files.dart';
import 'peer_desktop.dart';
import 'rfb.dart' show CursorShape;
import 'hermes.dart';
import 'library.dart';
import 'session.dart';
import 'trackpad.dart';
import 'remote_keyboard.dart';
import 'streaming.dart';
import 'processor.dart';
import 'frame.dart';

import 'package:shared_preferences/shared_preferences.dart';

part 'viewer_options.dart';

int symbol(LogicalKeyboardKey key, String? character) {
  const k = LogicalKeyboardKey.new;
  final special = {
    LogicalKeyboardKey.backspace: 0xff08,
    LogicalKeyboardKey.tab: 0xff09,
    LogicalKeyboardKey.enter: 0xff0d,
    LogicalKeyboardKey.numpadEnter: 0xff8d,
    LogicalKeyboardKey.escape: 0xff1b,
    LogicalKeyboardKey.delete: 0xffff,
    LogicalKeyboardKey.home: 0xff50,
    LogicalKeyboardKey.arrowLeft: 0xff51,
    LogicalKeyboardKey.arrowUp: 0xff52,
    LogicalKeyboardKey.arrowRight: 0xff53,
    LogicalKeyboardKey.arrowDown: 0xff54,
    LogicalKeyboardKey.pageUp: 0xff55,
    LogicalKeyboardKey.pageDown: 0xff56,
    LogicalKeyboardKey.end: 0xff57,
    LogicalKeyboardKey.insert: 0xff63,
    LogicalKeyboardKey.shiftLeft: 0xffe1,
    LogicalKeyboardKey.shiftRight: 0xffe2,
    LogicalKeyboardKey.metaLeft: 0xffeb,
    LogicalKeyboardKey.metaRight: 0xffec,
    LogicalKeyboardKey.controlLeft: 0xffe3,
    LogicalKeyboardKey.controlRight: 0xffe4,
    LogicalKeyboardKey.altLeft: 0xffe9,
    LogicalKeyboardKey.altRight: 0xffea,
    LogicalKeyboardKey.capsLock: 0xffe5,
    LogicalKeyboardKey.space: 32,
    for (int i = 0; i < 12; i++) k(LogicalKeyboardKey.f1.keyId + i): 0xffbe + i,
  };
  if (special.containsKey(key)) return special[key]!;
  final rune = character?.runes.firstOrNull;
  if (rune != null && rune >= 32 && rune != 127) {
    return rune <= 255 ? rune : 0x1000000 | rune;
  }
  return key.keyId >= 32 && key.keyId <= 255 ? key.keyId : 0;
}

class Viewer extends StatefulWidget {
  final Server server;
  final String name;
  final bool start, watch, selected, showSwitcher;
  final VoidCallback? toggleSwitcher, library, handBackAll;
  final ValueChanged<Uint8List>? thumbnail;
  final Future<void> Function(Uint8List, DateTime)? libraryPreview;
  final bool libraryVisible;
  final ValueChanged<Session>? onStatus;
  final ValueChanged<bool>? onSwapButtons;
  final int releaseRevision, connectRevision;
  final void Function(String?)? onClose;
  const Viewer(
    this.server,
    this.name, {
    super.key,
    this.onClose,
    this.selected = true,
    this.toggleSwitcher,
    this.handBackAll,
    this.showSwitcher = true,
    this.library,
    this.thumbnail,
    this.libraryPreview,
    this.libraryVisible = false,
    this.onStatus,
    this.onSwapButtons,
    this.releaseRevision = 0,
    this.connectRevision = 0,
    required this.start,
    required this.watch,
  });
  @override
  State<Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<Viewer> with SingleTickerProviderStateMixin {
  late final Session session;
  late final AppLifecycleListener life;
  final focus = FocusNode();
  late final Ticker ticker;
  late final Trackpad pad;
  double _zoomBase = 1;
  Duration? _lastFrame;
  final pressed = <PhysicalKeyboardKey, int>{};
  final image = ValueNotifier<DesktopFrame?>(null);
  final cursor = ValueNotifier<CursorShape?>(null);
  static const native = MethodChannel('dev.hermesscreens/keys');
  bool leaving = false,
      decoding = false,
      pending = false,
      clipping = false,
      hidden = false;
  Timer? snapshotTimer;
  final lastSnapshot = Stopwatch();
  bool capturing = false;
  bool dirty = false;

  // The card is independent of the tiny switcher image. Encode only on
  // a changed framebuffer, reusing the GPU textures and their dirty tiles.
  Timer? cardTimer;
  Future<void>? encodingCard;
  DateTime? latestFrame;
  final lastCard = Stopwatch();
  bool cardDirty = false;

  void scheduleCard({bool immediate = false}) {
    if (widget.libraryPreview == null || leaving || image.value == null) return;
    cardDirty = true;
    if (immediate) {
      cardTimer?.cancel();
      cardTimer = null;
    }
    if (cardTimer != null || encodingCard != null) return;
    final interval = Processor.local.load.limit <= 30
        ? 18000
        : widget.libraryVisible
        ? 3500
        : 15000;
    final delay = immediate || !lastCard.isRunning
        ? 0
        : interval - lastCard.elapsedMilliseconds;
    cardTimer = Timer(Duration(milliseconds: delay.clamp(0, interval)), () {
      cardTimer = null;
      encodingCard = captureCard().whenComplete(() {
        encodingCard = null;
        if (mounted && cardDirty) scheduleCard();
      });
    });
  }

  Future<void> captureCard() async {
    cardDirty = false;
    final frame = image.value;
    final taken = latestFrame;
    if (widget.libraryPreview == null ||
        taken == null ||
        frame == null ||
        !session.active ||
        frame.owner != session.rfb) {
      return;
    }
    lastCard
      ..reset()
      ..start();
    try {
      final bytes = await libraryStill(frame);
      if (mounted &&
          session.active &&
          frame.owner == session.rfb &&
          bytes != null) {
        await widget.libraryPreview?.call(bytes, taken);
      }
    } catch (_) {
      // A preview should never interrupt the session.
    }
  }

  Future<void> finishCard() async {
    cardTimer?.cancel();
    cardTimer = null;
    await encodingCard;
    if (mounted && cardDirty) await captureCard();
  }

  void scheduleSnapshot() {
    if (widget.thumbnail == null || image.value == null || leaving) return;
    dirty = true;
    if (snapshotTimer != null || capturing) return;
    final delay = lastSnapshot.isRunning
        ? 3000 - lastSnapshot.elapsedMilliseconds
        : 0;
    snapshotTimer = Timer(
      Duration(milliseconds: delay.clamp(0, 3000)),
      () async {
        snapshotTimer = null;
        if (!mounted ||
            widget.thumbnail == null ||
            leaving ||
            image.value == null) {
          return;
        }
        dirty = false;
        capturing = true;
        lastSnapshot
          ..reset()
          ..start();
        try {
          final bytes = await smallStill(image.value!.base, image.value);
          if (mounted && !leaving && bytes != null) {
            widget.thumbnail?.call(bytes);
          }
        } finally {
          capturing = false;
          if (mounted && dirty) scheduleSnapshot();
        }
      },
    );
  }

  void redraw(VoidCallback change) => setState(change);
  int generation = 0;
  bool mirror = false, transferring = false;
  List<String> fileShelf = const [];
  Timer? shelfTimer;
  final shelfKey = GlobalKey();
  (Rect, List<String>)? lastShelf;
  void syncShelf() {
    if (!Platform.isIOS ||
        NativeDrops.owner != this ||
        (fileShelf.isEmpty && lastShelf == null)) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || NativeDrops.owner != this) return;
      final box = shelfKey.currentContext?.findRenderObject();
      final rect = box is RenderBox && box.hasSize
          ? box.localToGlobal(Offset.zero) & box.size
          : Rect.zero;
      final next = (rect, fileShelf);
      if (lastShelf == next) return;
      lastShelf = next;
      NativeDrops.channel
          .invokeMethod<void>('shelf', {
            'paths': rect.isEmpty ? <String>[] : fileShelf,
            'rect': [rect.left, rect.top, rect.width, rect.height],
          })
          .catchError((_) {});
    });
  }

  void showFileShelf(List<String> paths) {
    if (!mounted || paths.isEmpty) return;
    shelfTimer?.cancel();
    setState(() => fileShelf = paths);
    shelfTimer = Timer(const Duration(minutes: 30), () {
      if (mounted) setState(() => fileShelf = const []);
    });
  }

  void registerFileDrop(bool enabled) {
    if (Platform.isMacOS || widget.server.device?.peer != true) return;
    lastShelf = null;
    NativeDrops.bind(this, enabled, (call) async {
      if (call.method == 'dropFailed' && mounted) {
        toast('Unable to read this drop. Try Send files.');
        return false;
      }
      if (call.method != 'drop') return false;
      final paths = List<String>.from(call.arguments as List);
      try {
        if (!mounted || !widget.selected || NativeDrops.owner != this) {
          return false;
        }
        await dropped(paths);
        return true;
      } finally {
        if (stagedFiles) await discardImports(paths);
      }
    });
  }

  late final sharedClipboard = ClipboardSwitch(
    notifyWindows: nativeWindow
        ? (revision) => native.invokeMethod<void>('clipboardRevision', revision)
        : null,
  );
  void updateClipboardMembership() {
    final stream = session.rfb;
    sharedClipboard.connected =
        mirror &&
        session.active &&
        !session.ended &&
        !leaving &&
        !session.viewOnly &&
        stream != null &&
        (stream is! PeerStream || stream.supportsSync);
  }

  late final clipboard = ClipboardMirror(
    session,
    () =>
        mounted &&
        mirror &&
        foreground &&
        visible &&
        !leaving &&
        !clipping &&
        !transferring &&
        ModalRoute.of(context)?.isCurrent == true,
    () {
      mirror = false;
      updateClipboardMembership();
      toast('Update Agent Screens to sync the clipboard.');
    },
    screens: sharedClipboard,
  );
  late final Timer clipboardPulse;
  void resetSync({bool keepLocal = false}) {
    generation++;
    clipboard.stop(keepLocal: keepLocal);
  }

  bool typing = false,
      stats = false,
      appActive = true,
      keyWindow = true,
      visible = true;
  late final Timer pulse;
  String get pref => 'screen.${widget.server.key}.${widget.name}.';
  SharedPreferences? prefs;
  Future<void> settings() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    prefs = p;
    session.focus.configure(p.getInt('${pref}delay') ?? 20);
    session.meter.mode = StreamMode.saved(p.getInt('${pref}mode'));
    pad.sensitivity = p.getDouble('${pref}pointer') ?? 1;
    pad.scrollSpeed = p.getDouble('${pref}scroll') ?? 1;
    mirror = p.getBool('${pref}mirror') ?? true;
    updateClipboardMembership();
    unawaited(clipboard.tick());
    stats = p.getBool('${pref}stats') ?? false;
    setState(() {});
  }

  int? backgroundId;
  Timer? backgroundLimit;
  void finishBackground() {
    backgroundLimit?.cancel();
    final id = backgroundId;
    backgroundId = null;
    if (id != null) unawaited(fileBridge.invokeMethod<void>('endGrace', id));
  }

  Future<void> backgroundGrace() async {
    if (!Platform.isIOS ||
        !session.agentHandoff ||
        !session.control ||
        session.focus.seconds == 0) {
      return;
    }
    finishBackground();
    final data = await fileBridge.invokeMapMethod<String, int>('grace');
    if (!mounted || appActive || !session.control) {
      if (data != null) {
        await fileBridge.invokeMethod<void>('endGrace', data['id']);
      }
      return;
    }
    if (data == null) {
      await session.focus.giveBack();
      return;
    }
    backgroundId = data['id'];
    backgroundLimit = Timer(Duration(seconds: data['limit']!), () async {
      if (!appActive && mounted) await session.focus.giveBack();
      finishBackground();
    });
  }

  bool get nativeWindow => Platform.isMacOS && widget.onClose == null;
  // AppKit already combines app activation and this specific window's key
  // state. An engine lifecycle event can lag behind a key-window change.
  bool get foreground =>
      widget.selected && (nativeWindow ? keyWindow : appActive);
  void synchronize() {
    if (!foreground) {
      resetSync(keepLocal: widget.selected);
      releaseKeys();
      if (typing) {
        typing = false;
        FocusManager.instance.primaryFocus?.unfocus();
      }
    }
    session.visible = widget.selected && visible && (!mobile || appActive);
    session.foreground(foreground);
    if (foreground) unawaited(clipboard.tick());
    if (mounted) setState(() {});
  }

  void status() {
    if (!mounted || leaving) return;
    widget.onStatus?.call(session);
    final msg = session.notice;
    session.notice = null;
    if (msg != null && foreground) toast(msg);
  }

  bool get mobile =>
      Platform.isAndroid || defaultTargetPlatform == TargetPlatform.iOS;
  @override
  void initState() {
    super.initState();
    ticker = createTicker((elapsed) {
      final dt = _lastFrame == null
          ? 1 / 60
          : (elapsed - _lastFrame!).inMicroseconds / 1e6;
      _lastFrame = elapsed;
      if (!pad.tick(dt.clamp(.001, .05))) {
        ticker.stop();
        _lastFrame = null;
      }
    });
    pad =
        Trackpad(
            (x, y, mask) {
              if (!session.canSend) return;
              final stream = session.rfb!;
              if (stream is PeerStream && pad.dragging) {
                stream.pointer(x, y, mask, dragging: true);
              } else {
                stream.pointer(x, y, mask);
              }
            },
            () {
              if (!ticker.isActive) ticker.start();
            },
            swapButtons: () => widget.server.swapsButtons(widget.name),
          )
          ..showPointer = mobile
          ..eagerMotion =
              widget.server.device?.peer == true ||
              widget.server.device?.kind == DeviceKind.rdp
          ..positionOnTouch =
              widget.server.device?.kind == DeviceKind.mac ||
              widget.server.device?.peer == true;
    session = Session(
      widget.server.api,
      widget.server.gateway,
      widget.name,
      frame,
      () {
        if (mounted) {
          if (session.active && widget.onClose != null) {
            widget.server.screenConnected(widget.name);
          }
          if (!session.canSend) {
            pad.cancel();
            if (!session.active) pressed.clear();
          }
          pad.enabled = session.canSend;
          updateClipboardMembership();
          if (!session.control) {
            typing = false;
            resetSync();
            if (!session.busy) finishBackground();
          } else if (session.canSend) {
            unawaited(clipboard.tick());
          }
          WidgetsBinding.instance.addPostFrameCallback((_) => status());
          setState(() {});
        }
      },
      device: widget.server.device,
    );
    session.onCursor = (shape) => cursor.value = shape;
    registerFileDrop(widget.selected);
    session.visible = widget.selected;
    session.foreground(widget.selected);
    unawaited(settings());
    pulse = Timer.periodic(const Duration(seconds: 1), (_) {
      session.meter.sample();
      if (session.active && session.rfb is PeerStream) {
        unawaited(peerPreview(session.rfb as PeerStream));
      }
      if (session.active &&
          widget.selected &&
          visible &&
          (!mobile || appActive)) {
        session.sampleLoad(Processor.local.limit);
        session.meter.criticalHeat = Processor.local.load.criticalHeat;
      }
      if (stats && widget.selected && visible && mounted) setState(() {});
    });
    clipboardPulse = Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => clipboard.tick(),
    );
    life = AppLifecycleListener(
      onResume: () {
        appActive = true;
        finishBackground();
        synchronize();
      },
      onInactive: () {
        appActive = false;
        synchronize();
      },
      onPause: () {
        appActive = false;
        synchronize();
        unawaited(backgroundGrace());
      },
      onExitRequested: () async {
        // Preserve the open-window list when quitting the entire application.
        if (Platform.isMacOS && widget.onClose == null) {
          releaseKeys();
          if (widget.libraryPreview != null) await finishCard();
          await session.close().catchError((_) {});
        } else {
          await close();
        }
        return ui.AppExitResponse.exit;
      },
    );
    HardwareKeyboard.instance.addHandler(keyboard);
    if (Platform.isMacOS && widget.onClose == null) {
      native.setMethodCallHandler((call) async {
        if (call.method == 'shortcut') {
          final data = call.arguments;
          shortcut(
            data['key'],
            shift: data['shift'],
            alt: data['alt'],
            ctrl: data['ctrl'],
          );
        }
        if (call.method == 'clipboardRevision') {
          sharedClipboard.receive(call.arguments as int?);
          if (foreground) unawaited(clipboard.tick());
        }
        if (call.method == 'close') await close();
        if (call.method == 'connect') session.requestControl();
        if (call.method == 'handBackAll') {
          releaseKeys();
          session.releaseAll();
        }
        if (call.method == 'focusState') {
          keyWindow = call.arguments['key'];
          visible = call.arguments['visible'];
          synchronize();
        }
        if ((!widget.server.direct || session.rfb is PeerStream) &&
            call.method == 'drop' &&
            widget.selected) {
          await dropped(call.arguments);
        }
      });
      keyWindow = false;
      session.foreground(false);
      native.invokeMethod('active', true);
    }
    unawaited(session.connect(start: widget.start, automatic: !widget.watch));
  }

  @override
  void didUpdateWidget(Viewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.thumbnail == null && widget.thumbnail != null) {
      scheduleSnapshot();
    }
    if (oldWidget.libraryPreview == null && widget.libraryPreview != null ||
        (!oldWidget.libraryVisible && widget.libraryVisible && cardDirty)) {
      scheduleCard(immediate: true);
    }
    if (widget.libraryPreview == null) {
      cardTimer?.cancel();
      cardTimer = null;
      cardDirty = false;
    }
    if (widget.releaseRevision != oldWidget.releaseRevision) {
      releaseKeys();
      session.releaseAll();
    }
    if (widget.connectRevision != oldWidget.connectRevision) {
      session.requestControl();
    }
    if (widget.selected != oldWidget.selected) {
      registerFileDrop(widget.selected);
      synchronize();
      if (widget.selected) {
        focus.requestFocus();
      } else {
        releaseKeys();
        typing = false;
        focus.unfocus();
        ticker.stop();
        _lastFrame = null;
      }
    }
  }

  final _previewAge = Stopwatch();
  bool _grabbing = false;
  Future<void> peerPreview(PeerStream source) async {
    if (_grabbing ||
        session.meter.interacting &&
            _previewAge.isRunning &&
            _previewAge.elapsed.inSeconds < 20 ||
        leaving ||
        !appActive && mobile ||
        widget.thumbnail == null && widget.libraryPreview == null) {
      return;
    }
    final seconds = Processor.local.load.limit <= 30
        ? 18
        : widget.libraryVisible || widget.thumbnail != null
        ? 5
        : 15;
    if (_previewAge.isRunning && _previewAge.elapsed.inSeconds < seconds) {
      return;
    }
    _grabbing = true;
    _previewAge
      ..reset()
      ..start();
    try {
      final bytes = await source.preview();
      if (bytes == null || !mounted || leaving) return;
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: source.width.clamp(1, 1200),
      );
      try {
        final still = (await codec.getNextFrame()).image;
        if (!mounted || leaving || session.rfb != source) {
          still.dispose();
          return;
        }
        final old = image.value;
        image.value = DesktopFrame(source, still, {});
        latestFrame = DateTime.now();
        scheduleCard(immediate: old?.owner != source);
        scheduleSnapshot();
        old?.dispose();
      } finally {
        codec.dispose();
      }
    } catch (_) {
      /* Keep the last preview if no new video frame arrived. */
    } finally {
      _grabbing = false;
    }
  }

  void frame(Uint8List bytes, int w, int h) {
    if (mounted && !leaving && session.rfb is PeerStream) {
      setState(() {});
      return;
    }
    if (!mounted || leaving) return;
    if (decoding) {
      pending = true;
      return;
    }
    final source = session.rfb;
    if (source == null) return;
    decoding = true;
    DesktopFrame.next(source, image.value)
        .then((newImage) {
          decoding = false;
          if (!mounted || leaving) {
            newImage.dispose();
            return;
          }
          if (source == session.rfb) {
            final old = image.value;
            final firstFrame = old?.owner != source;
            image.value = newImage;
            if (widget.server.direct) {
              latestFrame = DateTime.now();
              scheduleCard(immediate: firstFrame);
            }
            scheduleSnapshot();
            old?.dispose();
          } else {
            newImage.dispose();
          }
          final stream = session.rfb;
          if (pending && stream != null) {
            pending = false;
            frame(
              Uint8List.view(stream.pixels.buffer),
              stream.width,
              stream.height,
            );
          }
        })
        .catchError((Object error) {
          decoding = false;
          pending = false;
          if (mounted && !leaving && source == session.rfb) {
            toast('Unable to decode the screen image.');
            source.close();
          }
        });
  }

  @override
  void dispose() {
    if (Platform.isMacOS && widget.onClose == null) {
      native.invokeMethod('active', false);
      native.setMethodCallHandler(null);
    }
    registerFileDrop(false);
    shelfTimer?.cancel();
    HardwareKeyboard.instance.removeHandler(keyboard);
    releaseKeys();
    life.dispose();
    focus.dispose();
    ticker.dispose();
    pad.dispose();
    finishBackground();
    pulse.cancel();
    clipboardPulse.cancel();
    sharedClipboard.connected = false;
    clipboard.stop();
    snapshotTimer?.cancel();
    cardTimer?.cancel();
    image.value?.dispose();
    image.dispose();
    session.onCursor = null;
    cursor.dispose();
    unawaited(session.close().catchError((_) {}));
    super.dispose();
  }

  void toast(String msg) {
    if (!mounted) return;
    // Leave Paste reachable immediately after Copy. Landscape keyboards
    // can leave less space than a full toolbar plus a multiline message.
    EdgeInsets? margin;
    if (mobile) {
      final room =
          MediaQuery.sizeOf(context).height -
          MediaQuery.viewInsetsOf(context).bottom -
          MediaQuery.paddingOf(context).vertical;
      final controls = hidden || !session.canSend
          ? 0.0
          : typing
          ? 92.0
          : 48.0;
      margin = EdgeInsets.fromLTRB(
        12,
        0,
        12,
        12.0 + (room - 112).clamp(0.0, controls),
      );
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: const Duration(seconds: 2),
          behavior: mobile ? SnackBarBehavior.floating : null,
          margin: margin,
        ),
      );
  }

  Future<void> close() async {
    if (leaving) return;
    releaseKeys();
    setState(() => leaving = true);
    updateClipboardMembership();
    if (widget.libraryPreview != null) await finishCard();
    String? issue;
    try {
      await session.close();
    } catch (_) {
      issue = 'Could not confirm hand-back. Check control in Hermes.';
    }
    if (!mounted) return;
    if (widget.onClose != null) {
      widget.onClose!(issue);
    } else if (Platform.isMacOS) {
      await const MethodChannel('dev.hermesscreens/windows')
          .invokeMethod('finish');
    } else {
      Navigator.pop(context, issue);
    }
  }

  Future<void> handBack() async {
    releaseKeys();
    try {
      await session.setControl(!session.control);
    } catch (e) {
      toast(explain(e));
    }
  }

  void releaseKeys() {
    if (session.canSend) {
      for (final code in pressed.values.toList().reversed) {
        session.rfb?.key(code, false);
      }
    }
    pad.cancel();
    pressed.clear();
  }

  void stroke(int code, {bool ctrl = false}) {
    if (!session.canSend) return;
    session.rfb!.chord(code, ctrl ? const [0xffe3] : const []);
  }

  PeerStream? get phoneStream => switch (session.rfb) {
    final PeerStream p when p.androidHost || p.iosHost => p,
    _ => null,
  };
  bool get androidScreen => phoneStream?.androidHost == true;
  Future<void> transfer(bool copy, {String? text}) async {
    if (!foreground || !session.canSend || clipping) return;
    resetSync();
    final gen = generation;
    clipping = true;
    try {
      const native = MethodChannel('dev.hermesscreens/media');
      final stream = session.rfb;
      final filePeer =
          stream is PeerStream && stream.fileBatches && phoneStream == null
          ? stream
          : null;
      if (copy) {
        final revision = filePeer?.quickFiles == true
            ? await clipboard.board.count()
            : null;
        if (!mounted || !foreground || generation != gen) return;
        final result = await session.transfer(null, rich: true);
        if (!mounted || !foreground || generation != gen) return;
        if (result is FileOffer && filePeer != null) {
          await batchAction(
            filePeer,
            'copy',
            offer: result,
            revision: revision,
          );
          return;
        }
        if (result is Media && pcDesktop) {
          await writeDesktopImage(
            result.bytes,
            allowed: () => mounted && foreground && generation == gen,
          );
        } else if (result is Media) {
          await native.invokeMethod<void>('writeMedia', {
            'kind': result.kind,
            'bytes': result.bytes,
          });
        } else if (result is String && result.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: result));
        } else {
          throw const Problem(
            'Select text or media on the remote screen first.',
          );
        }
        if (sharedClipboard.connected) {
          final revision = await clipboard.board.count();
          if (!mounted || !foreground || generation != gen) return;
          if (revision != null) sharedClipboard.publish(revision);
        }
        toast('Copied to this device');
      } else {
        if (filePeer != null && text == null) {
          final paths = await FileClipboard.read();
          if (paths != null) {
            try {
              if (mounted &&
                  widget.selected &&
                  identical(filePeer, session.rfb) &&
                  filePeer.canTransfer) {
                await dropped(paths);
              }
            } finally {
              await FileClipboard.discard(paths);
            }
            return;
          }
        }
        Uint8List? media;
        if (!androidScreen &&
            pcDesktop &&
            (!widget.server.direct || widget.server.device?.peer == true) &&
            text == null) {
          media = await readDesktopImage();
        } else if ((!widget.server.direct ||
                widget.server.device?.peer == true) &&
            text == null &&
            !androidScreen &&
            !pcDesktop) {
          try {
            media = await native.invokeMethod<Uint8List>('readMedia');
          } on MissingPluginException {
            /* Text-only test host. */
          }
        }
        final value = media != null
            ? null
            : text ?? (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (media == null && (value == null || value.isEmpty)) {
          throw const Problem('Copy text, an image, video or audio first.');
        }
        if (!mounted || !foreground || generation != gen) return;
        await session.transfer(value, media: media);
      }
    } on PlatformException catch (e) {
      toast(e.message ?? 'Clipboard unavailable.');
    } catch (e) {
      toast(explain(e));
    } finally {
      clipping = false;
    }
  }

  // AppKit handles key equivalents before Flutter sees the letter.
  void shortcut(
    String key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
  }) {
    if (!foreground || !session.canSend || !focus.hasFocus || key.length != 1) {
      return;
    }
    if (session.keys.clipboard(
      key,
      meta: true,
      ctrl: ctrl,
      shift: shift,
      alt: alt,
    )) {
      releaseKeys();
      unawaited(transfer(key == 'c'));
      return;
    }
    final modifiers = [
      session.keys.primary,
      if (ctrl) session.keys.secondary,
      if (shift) 0xffe1,
      if (alt) 0xffe9,
    ];
    // Key-down events for the modifiers can already have reached the host.
    session.rfb!.chord(key.codeUnitAt(0), [
      for (final code in modifiers)
        if (!pressed.containsValue(code) && !pressed.containsValue(code + 1))
          code,
    ]);
  }

  bool keyboard(KeyEvent event) {
    if (!mounted ||
        typing ||
        !foreground ||
        !focus.hasFocus ||
        !session.canSend) {
      return false;
    }
    final k = event.logicalKey;
    if (event is KeyUpEvent) {
      final code = pressed.remove(event.physicalKey);
      if (code != null) session.rfb?.key(code, false);
      return true;
    }
    final kb = HardwareKeyboard.instance;
    final keys = session.keys;
    final label = k.keyLabel.toLowerCase();
    if (keys.clipboard(
      label,
      meta: kb.isMetaPressed,
      ctrl: kb.isControlPressed,
      shift: kb.isShiftPressed,
      alt: kb.isAltPressed,
    )) {
      if (event is KeyDownEvent) {
        releaseKeys();
        unawaited(transfer(label == 'c'));
      }
      return true;
    }
    final modified = kb.isMetaPressed || kb.isControlPressed;
    final code = keys.map(
      symbol(k, modified && label.length == 1 ? label : event.character),
    );
    // Clipboard transfer releases remote modifiers. If the physical key is
    // still held, include it in subsequent chords until the user lets go.
    if (code != 0 && (code < 0xffe1 || code > 0xffec) && modified) {
      final missing = <int>[
        for (final m in [
          if (kb.isMetaPressed) keys.map(0xffeb),
          if (kb.isControlPressed) keys.map(0xffe3),
        ])
          if (!pressed.containsValue(m) && !pressed.containsValue(m + 1)) m,
      ];
      if (missing.isNotEmpty) {
        session.rfb!.chord(code, missing);
        return true;
      }
    }
    if (code != 0) {
      pressed[event.physicalKey] = code;
      session.rfb?.key(code, true);
    }
    return true;
  }

  Future<void> typeText() async {
    var value = '';
    releaseKeys();
    resetSync();
    final desktop = Platform.isMacOS && widget.onClose == null;
    if (desktop) await native.invokeMethod('editingLocalText', true);
    if (!mounted) return;
    focus.unfocus();
    final result = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Send text'),
        content: TextField(
          autofocus: true,
          minLines: 1,
          maxLines: 5,
          onChanged: (v) => value = v,
          decoration: const InputDecoration(hintText: 'Type or paste text'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, value),
            child: const Text('Send'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (desktop) await native.invokeMethod('editingLocalText', false);
    if (!mounted) return;
    resetSync();
    focus.requestFocus();
    if (result != null) await transfer(false, text: result);
  }

  int mask(int b) => (b & 1) | ((b & 2) << 1) | ((b & 4) >> 1);

  Widget surface(DesktopFrame? img, {PeerStream? peer}) => LayoutBuilder(
    builder: (_, box) {
      pad.layout(
        Size(
          (peer?.width ?? img!.width).toDouble(),
          (peer?.height ?? img!.height).toDouble(),
        ),
        box.biggest,
      );
      final zoomed = session.canSend && pad.zoom > 1;
      final embeddedCursor =
          peer != null && !peer.androidHost && !peer.separateCursor;
      final nativeCursor = Platform.isMacOS && widget.onClose == null;
      pad.paintMouse =
          !nativeCursor &&
          (peer?.separateCursor == true ||
              (peer == null && pcDesktop && session.canSend && foreground));
      final hideMouse =
          zoomed ||
          session.canSend && (embeddedCursor || pad.paintMouse && foreground);
      final canvas = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (!typing) focus.requestFocus();
          if (e.kind == PointerDeviceKind.touch) {
            pad.down(e.pointer, e.localPosition, e.timeStamp);
          } else {
            pad.mouse(e.localPosition, mask(e.buttons));
          }
        },
        onPointerHover: (e) {
          if (e.kind == PointerDeviceKind.mouse) {
            pad.mouse(e.localPosition, 0);
          }
        },
        onPointerMove: (e) {
          if (e.kind == PointerDeviceKind.touch) {
            pad.move(e.pointer, e.localPosition, e.timeStamp);
          } else {
            pad.mouse(e.localPosition, mask(e.buttons));
          }
        },
        onPointerUp: (e) {
          if (e.kind == PointerDeviceKind.touch) {
            pad.up(e.pointer, e.timeStamp);
          } else {
            pad.mouse(e.localPosition, 0);
          }
        },
        onPointerCancel: (_) => releaseKeys(),
        onPointerPanZoomStart: (e) {
          _zoomBase = pad.zoom;
          pad.mouse(e.localPosition, 0);
        },
        onPointerPanZoomUpdate: (e) {
          if (e.scale != 1) {
            final before = pad.zoom > 1;
            pad.setZoom(_zoomBase * e.scale);
            if (before != (pad.zoom > 1)) setState(() {});
          } else {
            pad.wheel(-e.panDelta);
          }
        },
        onPointerSignal: (e) {
          if (e is PointerScrollEvent) {
            pad.mouse(e.localPosition, pad.buttons);
            pad.wheel(e.scrollDelta);
          }
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              child: peer == null
                  ? CustomPaint(painter: ScreenPainter(img!, pad))
                  : ListenableBuilder(
                      listenable: pad.camera,
                      builder: (_, _) => Stack(
                        clipBehavior: Clip.hardEdge,
                        children: [
                          if (peer.renderer.textureId case final id?)
                            Positioned.fromRect(
                              rect: pad.destination,
                              child: Texture(
                                textureId: id,
                                filterQuality: FilterQuality.low,
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
            // Only negotiated cursorless video and Android touch control
            // need a local pointer on top of a WebRTC texture.
            if (!embeddedCursor &&
                session.canSend &&
                (mobile || zoomed || foreground))
              RemoteCursorLayer(cursor: cursor, pad: pad, native: nativeCursor),
          ],
        ),
      );
      if (Platform.isMacOS && widget.onClose == null) {
        return DesktopCursor(zoomed: hideMouse, child: canvas);
      }
      return MouseRegion(
        cursor: hideMouse ? SystemMouseCursors.none : SystemMouseCursors.basic,
        child: canvas,
      );
    },
  );
  Widget button(String text, IconData icon, VoidCallback? action) => IconButton(
    tooltip: text,
    style: IconButton.styleFrom(
      minimumSize: const Size(40, 44),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: Icon(
      icon,
      size: 20,
      color: action == null
          ? null
          : icon == Icons.close_rounded
          ? const Color(0xffffa4ae)
          : icon == Icons.keyboard_rounded
          ? design.iris
          : null,
    ),
    onPressed: action,
  );
  @override
  Widget build(BuildContext context) {
    final s = session;
    syncShelf();
    final ready = s.canSend;
    final android = ready && androidScreen;
    final canType = !android || phoneStream?.androidTyping == true;
    final navigationInHeader =
        !mobile && MediaQuery.sizeOf(context).width >= 790;
    final navigation = [
      for (final (target, icon, name) in [
        (AndroidNavigation.back, Icons.arrow_back_rounded, 'Android Back'),
        (AndroidNavigation.home, Icons.radio_button_unchecked, 'Android Home'),
        (AndroidNavigation.recent, Icons.crop_square_rounded, 'Recent apps'),
      ])
        button(name, icon, () {
          releaseKeys();
          phoneStream?.navigate(target);
        }),
    ];
    final compact =
        MediaQuery.sizeOf(context).width < (widget.showSwitcher ? 423 : 490);
    final leaseIcon = s.control
        ? Icons.mouse_outlined
        : Icons.visibility_outlined;
    final leaseLabel = !s.agentHandoff
        ? (s.control ? 'Watch only' : 'Control')
        : s.control
        ? 'Hand back'
        : 'Take over';
    final format = s.rfb is PeerStream
        ? "WebRTC"
        : s.viewOnly
        ? 'JPEG'
        : s.meter.reduced
        ? '16 bit'
        : '24 bit';
    return PopScope(
      // Offstage tabs share a route. Only the visible one handles Back.
      canPop: !widget.selected,
      onPopInvokedWithResult: (popped, result) {
        if (popped || !widget.selected || leaving) return;
        if (typing) {
          releaseKeys();
          setState(() => typing = false);
          focus.requestFocus();
        } else if (hidden) {
          setState(() => hidden = false);
        } else if (widget.library != null) {
          widget.library!();
        } else {
          close();
        }
      },
      child: Scaffold(
        backgroundColor: s.active ? Colors.black : design.bg,
        body: SafeArea(
          child: Focus(
            focusNode: focus,
            autofocus: widget.selected,
            child: Stack(
              children: [
                Column(
                  children: [
                    if (!hidden || !s.active)
                      ColoredBox(
                        color: design.panel,
                        child: Row(
                          children: [
                            button('Disconnect', Icons.close_rounded, close),
                            if (MediaQuery.sizeOf(context).width >= 630) ...[
                              design.IconWell(
                                s.viewOnly
                                    ? Icons.visibility_outlined
                                    : Icons.desktop_windows_outlined,
                                size: 33,
                                color: s.active && s.control
                                    ? design.mint
                                    : design.iris,
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.server.names[widget.name] ??
                                        widget.name,
                                    overflow: TextOverflow.ellipsis,
                                    maxLines: 1,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(
                                    phoneStream?.iosHost == true
                                        ? 'iOS · View only'
                                        : androidScreen
                                        ? (s.viewOnly
                                              ? 'Android · View only'
                                              : s.control
                                              ? 'Android · Control'
                                              : 'Android · Watch')
                                        : widget.server.direct
                                        ? s.display
                                        : '${widget.server.label}  ${s.display}',
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: design.muted,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (s.active && s.viewOnly)
                              const Tooltip(
                                message: 'View only',
                                child: Icon(
                                  Icons.visibility_outlined,
                                  size: 18,
                                ),
                              )
                            else if (s.active && compact)
                              button(
                                leaseLabel,
                                leaseIcon,
                                s.busy ? null : handBack,
                              )
                            else if (s.active)
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: s.control
                                      ? design.mint
                                      : design.iris,
                                  backgroundColor:
                                      (s.control ? design.mint : design.iris)
                                          .withValues(alpha: .11),
                                  minimumSize: const Size(0, 34),
                                ),
                                onPressed: s.busy ? null : handBack,
                                icon: Icon(leaseIcon, size: 16),
                                label: Text(leaseLabel),
                              ),
                            if (!widget.showSwitcher && widget.library != null)
                              button(
                                'Screen library',
                                Icons.grid_view_rounded,
                                widget.library,
                              ),
                            if (widget.toggleSwitcher != null)
                              IconButton(
                                tooltip: widget.showSwitcher
                                    ? 'Hide screen switcher'
                                    : 'Show screen switcher',
                                isSelected: widget.showSwitcher,
                                selectedIcon: const Icon(
                                  Icons.view_carousel_rounded,
                                  color: design.iris,
                                  size: 21,
                                ),
                                icon: const Icon(
                                  Icons.view_carousel_outlined,
                                  size: 21,
                                ),
                                onPressed: widget.toggleSwitcher,
                              ),
                            if (android && navigationInHeader) ...navigation,
                            if (!mobile && ready && canType)
                              button(
                                'Send text',
                                Icons.keyboard_alt_outlined,
                                typeText,
                              ),
                            GestureDetector(
                              onLongPress: zoomMenu,
                              onSecondaryTap: zoomMenu,
                              child: button(
                                'Zoom or fit',
                                Icons.zoom_in_map_rounded,
                                () => setState(
                                  () => pad.setZoom(pad.zoom > 1 ? 1 : 2.25),
                                ),
                              ),
                            ),
                            button(
                              'Screen settings',
                              Icons.tune_rounded,
                              options,
                            ),
                            button(
                              'Hide controls',
                              Icons.fullscreen,
                              () => setState(() {
                                typing = false;
                                hidden = true;
                              }),
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      child: (!s.active && !s.switchingObserver) || leaving
                          ? Center(
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (s.failure == null)
                                      const SizedBox.square(
                                        dimension: 54,
                                        child: Stack(
                                          alignment: Alignment.center,
                                          children: [
                                            SizedBox.square(
                                              dimension: 35,
                                              child: CustomPaint(
                                                painter: design.ScreenMark(),
                                              ),
                                            ),
                                            Positioned.fill(
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                backgroundColor: design.line,
                                              ),
                                            ),
                                          ],
                                        ),
                                      )
                                    else
                                      const design.IconWell(
                                        Icons.portable_wifi_off,
                                        size: 56,
                                        color: design.amber,
                                      ),
                                    const SizedBox(height: 18),
                                    Text(
                                      leaving
                                          ? widget.server.direct
                                                ? 'Disconnecting…'
                                                : 'Handing back…'
                                          : s.failure ?? s.state,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w500,
                                        height: 1.45,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                    if (!leaving) ...[
                                      const SizedBox(height: 12),
                                      Wrap(
                                        alignment: WrapAlignment.center,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        spacing: 10,
                                        children: [
                                          if (s.failure != null)
                                            FilledButton.icon(
                                              icon: const Icon(
                                                Icons.refresh_rounded,
                                                size: 18,
                                              ),
                                              onPressed: () => s.connect(
                                                start: true,
                                                automatic: !widget.watch,
                                              ),
                                              label: const Text(
                                                'Retry connection',
                                              ),
                                            ),
                                          if (s.failure == null)
                                            TextButton(
                                              onPressed: close,
                                              child: const Text('Cancel'),
                                            )
                                          else if (widget.library != null)
                                            TextButton(
                                              onPressed: widget.library,
                                              child: const Text(
                                                'Back to library',
                                              ),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            )
                          : s.rfb is PeerStream
                          ? surface(null, peer: s.rfb as PeerStream)
                          : RepaintBoundary(
                              child: ValueListenableBuilder(
                                valueListenable: image,
                                builder: (_, img, child) =>
                                    img == null ||
                                        (img.owner != s.rfb &&
                                            s.device?.openclaw != true)
                                    ? const SizedBox()
                                    : surface(img),
                              ),
                            ),
                    ),
                    if (mobile && !hidden && ready && typing)
                      RemoteKeyboard(
                        (code, mods) {
                          if (!foreground || !session.canSend) return;
                          session.rfb!.chord(code, mods);
                        },
                        () {
                          setState(() => typing = false);
                          focus.requestFocus();
                        },
                        macHost: session.keys.macHost,
                        androidHost: android,
                        typeKeys: (codes) {
                          if (foreground && session.canSend) {
                            session.rfb!.typeKeys(codes);
                          }
                        },
                        viewportHeight:
                            MediaQuery.sizeOf(context).height -
                            MediaQuery.viewInsetsOf(context).bottom -
                            MediaQuery.paddingOf(context).vertical,
                        copy: () => transfer(true),
                        paste: () => transfer(false),
                      ),
                    if (!hidden &&
                        !typing &&
                        android &&
                        !navigationInHeader &&
                        !mobile)
                      ColoredBox(
                        color: design.panel,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: navigation,
                        ),
                      ),
                    if (mobile && !hidden && ready && !typing)
                      Container(
                        color: design.panel,
                        width: double.infinity,
                        alignment: Alignment.center,
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              if (android) ...navigation,
                              if (canType)
                                button('Keyboard', Icons.keyboard_rounded, () {
                                  releaseKeys();
                                  setState(() => typing = true);
                                }),
                              const SizedBox(
                                height: 20,
                                child: VerticalDivider(width: 6),
                              ),
                              if (!android)
                                button(
                                  'Copy selection',
                                  Icons.copy_rounded,
                                  () => transfer(true),
                                ),
                              if (canType)
                                button(
                                  'Paste',
                                  Icons.content_paste_rounded,
                                  () => transfer(false),
                                ),
                              if (canType)
                                button('Select all', Icons.select_all, () {
                                  if (session.canSend) {
                                    session.rfb!.chord(97, [
                                      session.keys.primary,
                                    ]);
                                  }
                                }),
                              if (canType)
                                button(
                                  'Send text',
                                  Icons.keyboard_alt_outlined,
                                  typeText,
                                ),
                              IconButton(
                                tooltip: 'Drag to select',
                                isSelected: pad.dragLock,
                                selectedIcon: const Icon(
                                  Icons.pan_tool,
                                  color: design.iris,
                                ),
                                icon: const Icon(Icons.pan_tool_outlined),
                                onPressed: () {
                                  releaseKeys();
                                  setState(() => pad.dragLock = !pad.dragLock);
                                  toast(
                                    pad.dragLock
                                        ? androidScreen
                                              ? 'Drag to swipe. Tap the hand to release.'
                                              : 'Drag to select. Tap the hand to release.'
                                        : 'One finger moves. Two fingers scroll or tap to right-click.',
                                  );
                                },
                              ),
                              if (canType)
                                for (final entry in {
                                  'Esc': 0xff1b,
                                  'Tab': 0xff09,
                                  'Enter': 0xff0d,
                                  '⌫': 0xff08,
                                  if (!android) 'Ctrl+C': 99,
                                }.entries)
                                  TextButton(
                                    onPressed: () => stroke(
                                      entry.value,
                                      ctrl: entry.key == 'Ctrl+C',
                                    ),
                                    child: Text(entry.key),
                                  ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
                if (fileShelf.isNotEmpty && !hidden && s.active)
                  Positioned(
                    right: 12,
                    top: 66,
                    child: Material(
                      elevation: 6,
                      color: design.panel,
                      borderRadius: BorderRadius.circular(16),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          GestureDetector(
                            key: shelfKey,
                            onPanStart: Platform.isIOS
                                ? null
                                : (_) async {
                                    final ok = await NativeDrops.channel
                                        .invokeMethod<bool>(
                                          'export',
                                          fileShelf,
                                        );
                                    if (mounted && ok != true) {
                                      toast(
                                        'Drag again or paste in your file manager.',
                                      );
                                    }
                                  },
                            onTap: () async {
                              try {
                                if (stagedFiles) {
                                  await finishDownload(
                                    fileShelf.length == 1
                                        ? fileShelf.single
                                        : File(fileShelf.first).parent.path,
                                  );
                                } else {
                                  await FileClipboard.setPaths(fileShelf);
                                  if (mounted) toast('Files copied');
                                }
                              } catch (e) {
                                if (mounted) toast(explain(e));
                              }
                            },
                            child: MouseRegion(
                              cursor: SystemMouseCursors.grab,
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  10,
                                  2,
                                  10,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      stagedFiles
                                          ? Icons.save_alt_rounded
                                          : Icons.drag_indicator,
                                      color: design.mint,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      stagedFiles
                                          ? 'Save ${fileShelf.length}'
                                          : 'Drag or copy ${fileShelf.length}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Dismiss files',
                            onPressed: () =>
                                setState(() => fileShelf = const []),
                            icon: const Icon(Icons.close, size: 18),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (stats && s.active && !hidden)
                  Positioned(
                    top: 48,
                    left: 6,
                    right: 6,
                    child: IgnorePointer(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: ColoredBox(
                          color: Colors.black87,
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Text(
                              '${s.meter.paintedFps} fps · ${s.meter.fps} in · ${s.meter.kbps} kb/s'
                              '${s.meter.latency > 0 ? " · ${s.meter.latency} ms${s.rfb is PeerStream ? " RTT" : ""}" : ""} · $format'
                              '${s.meter.cpuLimit < s.meter.requested ? " · CPU cap ${s.meter.limit} fps" : ""}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (hidden && s.active)
                  Positioned(
                    top: 8,
                    right: 8,
                    child: IconButton.filledTonal(
                      tooltip: 'Show controls',
                      onPressed: () => setState(() => hidden = false),
                      icon: const Icon(Icons.fullscreen_exit),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ScreenPainter extends CustomPainter {
  final DesktopFrame image;
  final Trackpad pad;
  ScreenPainter(this.image, this.pad) : super(repaint: pad.camera);
  static final _paint = Paint()..filterQuality = FilterQuality.low;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    image.paint(canvas, pad.destination, _paint);
    image.recordPaint();
    canvas.restore();
  }

  @override
  bool shouldRepaint(ScreenPainter old) => image != old.image || pad != old.pad;
}

Future<Uint8List?> smallStill(ui.Image image, [DesktopFrame? desktop]) =>
    _still(image, desktop, const Size(162, 108));

Future<Uint8List?> libraryStill(DesktopFrame frame) =>
    _still(frame.base, frame, const Size(1280, 900));

Future<Uint8List?> _still(
  ui.Image image,
  DesktopFrame? desktop,
  Size limit,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final source = Size(image.width.toDouble(), image.height.toDouble());
  final dest = applyBoxFit(BoxFit.scaleDown, source, limit).destination;
  if (desktop != null) {
    desktop.paint(
      canvas,
      Offset.zero & dest,
      Paint()..filterQuality = FilterQuality.medium,
    );
  } else {
    canvas.drawImageRect(
      image,
      Offset.zero & source,
      Offset.zero & dest,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }
  final picture = recorder.endRecording();
  try {
    final scaled = await picture.toImage(dest.width.ceil(), dest.height.ceil());
    try {
      return (await scaled.toByteData(format: ui.ImageByteFormat.png))?.buffer
          .asUint8List();
    } finally {
      scaled.dispose();
    }
  } finally {
    picture.dispose();
  }
}
