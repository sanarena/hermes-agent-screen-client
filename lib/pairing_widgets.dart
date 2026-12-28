import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'relay.dart';

/// Group as the user types, preserving the selection for edits and backspace.
class CodeFormatter extends TextInputFormatter {
  const CodeFormatter();
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue next,
  ) {
    if (!next.composing.isCollapsed) return next;
    final raw = normalizeCode(next.text);
    if (!RegExp(r'^[A-Z0-9]{0,8}$').hasMatch(raw)) return oldValue;
    int position(int offset) {
      if (offset < 0) return displayCode(raw).length;
      final n = normalizeCode(next.text.substring(0, offset)).length;
      return n + (n > 4 ? 1 : 0);
    }

    return TextEditingValue(
      text: displayCode(raw),
      selection: TextSelection(
        baseOffset: position(next.selection.baseOffset),
        extentOffset: position(next.selection.extentOffset),
      ),
    );
  }
}

class CopyValue extends StatefulWidget {
  const CopyValue(this.value, this.label, {super.key});
  final String value, label;
  @override
  State<CopyValue> createState() => _CopyValueState();
}

class _CopyValueState extends State<CopyValue> {
  Timer? reset;
  bool copied = false;
  @override
  void dispose() {
    reset?.cancel();
    super.dispose();
  }

  Future<void> copy() async {
    final value = widget.value;
    try {
      await Clipboard.setData(ClipboardData(text: value));
      if (!mounted || widget.value != value) return;
      setState(() => copied = true);
      reset?.cancel();
      reset = Timer(
        const Duration(seconds: 2),
        () => setState(() => copied = false),
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Copy failed. Select the text to copy it manually.'),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: copy,
    icon: Icon(copied ? Icons.check_rounded : Icons.copy_rounded, size: 17),
    label: Semantics(
      liveRegion: true,
      child: Text(copied ? 'Copied' : widget.label),
    ),
  );
}

/// Only this small part of the dialog ticks. Keep the deadline when reopened.
class Invitation extends StatefulWidget {
  const Invitation(this.code, this.expires, {super.key});
  final String code;
  final DateTime expires;
  @override
  State<Invitation> createState() => _InvitationState();
}

class _InvitationState extends State<Invitation> {
  Timer? timer;
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!widget.expires.isAfter(DateTime.now())) t.cancel();
      setState(() {});
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final remaining =
        (widget.expires.difference(DateTime.now()).inMilliseconds / 1000)
            .ceil()
            .clamp(0, 600);
    final color = Theme.of(context).colorScheme.primary;
    final formatted = displayCode(widget.code);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 4),
      margin: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xff332d54), Color(0xff202337), Color(0xff1a2e36)],
        ),
        border: Border.all(color: color.withValues(alpha: .25)),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: SelectableText(
              formatted,
              semanticsLabel: widget.code.split('').join(' '),
              style: TextStyle(
                fontFamily: 'monospace',
                letterSpacing: 2,
                fontSize: 38,
                fontWeight: FontWeight.w700,
                color: ink,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            children: [
              Text(
                remaining == 0
                    ? 'Expired'
                    : 'Expires in ${remaining ~/ 60}:${(remaining % 60).toString().padLeft(2, '0')}',
                style: TextStyle(
                  fontSize: 13,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: remaining < 60 ? Colors.amber : Colors.white70,
                ),
              ),
              if (remaining > 0)
                CopyValue(formatted, 'Copy code', key: ValueKey(formatted)),
            ],
          ),
        ],
      ),
    );
  }
}
