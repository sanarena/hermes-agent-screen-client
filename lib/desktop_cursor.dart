import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Send only region transitions to AppKit. A button or pinch can change zoom
/// under a stationary mouse without causing another mouse-enter event.
class DesktopCursor extends StatefulWidget {
  final bool zoomed;
  final Widget child;
  const DesktopCursor({super.key, required this.zoomed, required this.child});
  @override
  State<DesktopCursor> createState() => _DesktopCursorState();
}

class _DesktopCursorState extends State<DesktopCursor> {
  static const channel = MethodChannel('dev.hermesscreens/keys');
  bool inside = false, requested = false;

  void update(bool over) {
    inside = over;
    final value = inside && widget.zoomed;
    if (requested == value) return;
    requested = value;
    channel.invokeMethod<void>('zoomCursor', value);
  }

  @override
  void didUpdateWidget(DesktopCursor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.zoomed != widget.zoomed) update(inside);
  }

  @override
  void dispose() {
    update(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => update(true),
    onExit: (_) => update(false),
    child: widget.child,
  );
}
