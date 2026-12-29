part of 'sftp_browser.dart';

class _Marquee {
  final int pointer;
  final Offset start;
  final Map<String, SftpName> initial;
  final bool toggle;
  final bounds = <SftpName, Rect>{};
  Offset current;
  Rect? rect;
  Timer? scrollTimer;

  _Marquee(this.pointer, this.start, this.current, this.initial, this.toggle);
}

extension _DesktopSelection on _SftpBrowserState {
  bool get additive =>
      HardwareKeyboard.instance.isMetaPressed ||
      HardwareKeyboard.instance.isControlPressed;

  void selectOnly(SftpName item) {
    selected
      ..clear()
      ..[item.filename] = item;
    anchor = item.filename;
  }

  void toggle(SftpName e, {bool explicit = false}) => viewChanged(() {
    focus.requestFocus();
    lastClick = null;
    if (explicit || stagedFiles) selecting = true;
    final start = HardwareKeyboard.instance.isShiftPressed
        ? visible.indexWhere((v) => v.filename == anchor)
        : -1;
    if (start >= 0) {
      final end = visible.indexOf(e);
      if (!additive) selected.clear();
      final range = start < end
          ? visible.getRange(start, end + 1)
          : visible.getRange(end, start + 1);
      for (final item in range.where(selectable)) {
        selected[item.filename] = item;
      }
    } else if (selecting || additive) {
      anchor = e.filename;
      if (selected.remove(e.filename) == null) selected[e.filename] = e;
    } else {
      selectOnly(e);
    }
  });

  void clickItem(SftpName item) {
    if (selecting || additive || HardwareKeyboard.instance.isShiftPressed) {
      toggle(item);
      return;
    }
    final point = itemDown?.position;
    if (stagedFiles ||
        (lastClick == item.filename &&
            point != null &&
            clickPoint != null &&
            (point - clickPoint!).distance <= 6 &&
            selected.length == 1 &&
            selected.containsKey(item.filename))) {
      openItem(item);
      return;
    }
    focus.requestFocus();
    // Waiting for a double-tap recognizer would delay every single click.
    viewChanged(() => selectOnly(item));
    lastClick = item.filename;
    clickPoint = point;
    clickTimeout?.cancel();
    clickTimeout = Timer(kDoubleTapTimeout, () => lastClick = null);
  }

  Offset get scrollOffset => Offset(0, fileScroll.offset);

  void beginBox(PointerDownEvent event) {
    // The row listener runs first in the hit path. Only blank space starts
    // a selection, so dragging a selected row keeps the entire group.
    if (event.pointer == itemDown?.pointer ||
        event.buttons != kPrimaryButton ||
        !canDrop ||
        !fileScroll.hasClients ||
        marquee != null ||
        draggingItems) {
      return;
    }
    final keep = additive || HardwareKeyboard.instance.isShiftPressed;
    focus.requestFocus();
    lastClick = null;
    poll?.cancel();
    revision++;
    marquee = _Marquee(
      event.pointer,
      event.localPosition + scrollOffset,
      event.localPosition,
      keep ? Map.of(selected) : {},
      additive,
    );
    if (!keep) {
      viewChanged(() {
        anchor = null;
        selected.clear();
      });
    }
  }

  void updateBox(RenderBox viewport) {
    final box = marquee!;
    final scroll = scrollOffset;
    final end = box.current + scroll;
    if (box.rect == null && (end - box.start).distance < 3) return;
    final region = Rect.fromPoints(box.start, end).inflate(.5);
    // Measure real laid-out tiles, including wrapped names, scaled text and
    // grid spacing. Retain visited bounds in content coordinates on scroll.
    void measure(RenderObject node) {
      if (node is RenderMetaData && node.metaData is SftpName) {
        final item = node.metaData as SftpName;
        if (selectable(item)) {
          box.bounds[item] =
              (node.localToGlobal(Offset.zero, ancestor: viewport) + scroll) &
              node.size;
        }
      } else {
        node.visitChildren(measure);
      }
    }

    viewport.visitChildren(measure);
    viewChanged(() {
      box.rect = region.shift(-scroll);
      selected
        ..clear()
        ..addAll(box.initial);
      for (final entry in box.bounds.entries) {
        if (!entry.value.overlaps(region)) continue;
        final name = entry.key.filename;
        if (box.toggle && box.initial.containsKey(name)) {
          selected.remove(name);
        } else {
          selected[name] = entry.key;
        }
      }
    });
    final y = box.current.dy;
    final height = viewport.size.height;
    if (y >= 22 && y <= height - 22) {
      box.scrollTimer?.cancel();
      box.scrollTimer = null;
    } else {
      box.scrollTimer ??= Timer.periodic(const Duration(milliseconds: 24), (_) {
        if (!viewport.attached || !fileScroll.hasClients) {
          endBox();
          return;
        }
        final pos = fileScroll.position;
        final next = (pos.pixels + (box.current.dy < 22 ? -12 : 12)).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        );
        if (next != pos.pixels) fileScroll.jumpTo(next);
      });
    }
  }

  void endBox([PointerEvent? event]) {
    final box = marquee;
    if (box == null || (event != null && event.pointer != box.pointer)) return;
    box.scrollTimer?.cancel();
    marquee = null;
    if (box.rect != null) {
      viewChanged(() {
        anchor = selected.keys.lastOrNull;
      });
    }
    schedule();
  }

  Widget selectionArea(Widget child) {
    if (stagedFiles || visible.isEmpty) return child;
    return Builder(
      builder: (ctx) {
        void update() => updateBox(ctx.findRenderObject()! as RenderBox);
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: beginBox,
          onPointerMove: (event) {
            if (event.pointer != marquee?.pointer) return;
            marquee!.current = event.localPosition;
            update();
          },
          onPointerCancel: endBox,
          onPointerUp: endBox,
          child: Stack(
            fit: StackFit.expand,
            children: [
              NotificationListener<ScrollUpdateNotification>(
                onNotification: (event) {
                  if (marquee != null) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (ctx.mounted && marquee != null) update();
                    });
                  }
                  return false;
                },
                child: child,
              ),
              if (marquee?.rect case final rect?)
                Positioned.fromRect(
                  rect: rect,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      key: const ValueKey('sftp-marquee'),
                      decoration: BoxDecoration(
                        color: const Color(0x33549eff),
                        border: Border.all(color: _accent),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
