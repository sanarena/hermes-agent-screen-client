import 'package:flutter/material.dart';

int keyForRune(int r) => switch (r) {
  10 || 13 => 0xff0d,
  9 => 0xff09,
  8 => 0xff08,
  _ => r <= 255 ? r : 0x1000000 | r,
};

/// Keep marked text local until the user's input method commits it. A sentinel
/// lets the native keyboard report Backspace even at the start of a field.
class RemoteKeyboard extends StatefulWidget {
  final void Function(int, List<int>) press;
  final VoidCallback done;
  const RemoteKeyboard(this.press, this.done, {super.key});
  @override
  State<RemoteKeyboard> createState() => _RemoteKeyboardState();
}

class _RemoteKeyboardState extends State<RemoteKeyboard> {
  static const empty = TextEditingValue(
    text: '\u200b',
    selection: TextSelection.collapsed(offset: 1),
  );
  final controller = TextEditingController.fromValue(empty);
  final input = FocusNode();
  final mods = <int>{};
  bool resetting = false;
  @override
  void initState() {
    super.initState();
    controller.addListener(commit);
    // The viewer already owns keyboard focus when this control is inserted.
    // Autofocus alone only works when the focus scope is empty.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) input.requestFocus();
    });
  }

  @override
  void dispose() {
    controller.dispose();
    input.dispose();
    super.dispose();
  }

  void emit(int code) {
    if (mods.contains(0xffe1) && code >= 97 && code <= 122) code -= 32;
    widget.press(code, mods.toList());
    if (mods.isNotEmpty) setState(mods.clear);
  }

  void commit() {
    final v = controller.value;
    if (resetting || !v.composing.isCollapsed || v.text == empty.text) return;
    resetting = true;
    controller.value = empty;
    resetting = false;
    if (v.text.isEmpty) {
      emit(0xff08);
      return;
    }
    final text = v.text.startsWith(empty.text) ? v.text.substring(1) : v.text;
    for (final r in text.runes) {
      emit(keyForRune(r));
    }
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: const Color(0xff141e2b),
    child: Row(
      children: [
        SizedBox(
          width: 1,
          height: 1,
          child: Opacity(
            opacity: 0,
            child: TextField(
              focusNode: input,
              onTapOutside: (_) {},
              controller: controller,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              enableInteractiveSelection: false,
              smartQuotesType: SmartQuotesType.disabled,
              smartDashesType: SmartDashesType.disabled,
              decoration: null,
              showCursor: false,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              maxLines: null,
            ),
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final e in const {
                  'Ctrl': 0xffe3,
                  'Alt': 0xffe9,
                  'Shift': 0xffe1,
                  'Esc': 0xff1b,
                  'Tab': 0xff09,
                  '←': 0xff51,
                  '↑': 0xff52,
                  '↓': 0xff54,
                  '→': 0xff53,
                  'Enter': 0xff0d,
                  '⌫': 0xff08,
                }.entries)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(42, 44),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      foregroundColor: mods.contains(e.value)
                          ? Colors.black
                          : null,
                      backgroundColor: mods.contains(e.value)
                          ? const Color(0xff70ead1)
                          : null,
                    ),
                    onPressed: () {
                      if (e.value >= 0xffe1) {
                        setState(() {
                          if (!mods.remove(e.value)) mods.add(e.value);
                        });
                      } else {
                        emit(e.value);
                      }
                      input.requestFocus();
                    },
                    child: Text(e.key),
                  ),
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: 'Hide keyboard',
          onPressed: widget.done,
          icon: const Icon(Icons.keyboard_hide_outlined),
        ),
      ],
    ),
  );
}
