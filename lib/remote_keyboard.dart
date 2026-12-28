import 'dart:async';

import 'package:flutter/material.dart';

import 'design.dart' as design;

import 'package:flutter/services.dart';

const _ctrl = 0xffe3, _shift = 0xffe1, _alt = 0xffe9, _super = 0xffeb;
const _baseKeys = {
  'Esc': 0xff1b,
  'Tab': 0xff09,
  '←': 0xff51,
  '↑': 0xff52,
  '↓': 0xff54,
  '→': 0xff53,
  '⌫': 0xff08,
  'Del': 0xffff,
  'Enter': 0xff0d,
};
const _repeatable = {
  0xff51,
  0xff52,
  0xff53,
  0xff54,
  0xff55,
  0xff56,
  0xff08,
  0xffff,
};

enum _Panel {
  edit('Edit'),
  move('Move'),
  functions('F1–12'),
  shell('Shell'),
  symbols('#+=');

  const _Panel(this.label);
  final String label;
}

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
  final bool macHost, androidHost;
  final void Function(Iterable<int>)? typeKeys;
  final VoidCallback? copy, paste;
  // The viewer reads this outside Scaffold, before it consumes viewInsets.
  final double? viewportHeight;
  const RemoteKeyboard(
    this.press,
    this.done, {
    this.macHost = false,
    this.androidHost = false,
    this.typeKeys,
    this.copy,
    this.paste,
    this.viewportHeight,
    super.key,
  });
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
  final locked = <int>{};
  _Panel panel = _Panel.edit;
  bool expanded = false;
  bool resetting = false;
  Timer? repeat;
  @override
  void deactivate() {
    stopRepeat();
    super.deactivate();
  }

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
    stopRepeat();
    controller.dispose();
    input.dispose();
    super.dispose();
  }

  void stopRepeat() {
    repeat?.cancel();
    repeat = null;
  }

  void consume() {
    if (mods.length != locked.length) setState(() => mods.retainAll(locked));
  }

  // Modifiers stay local, even when locked. Each stroke is a complete
  // chord so an interrupted hold cannot leave a modifier down remotely.
  void emit(int code, [List<int>? chord]) {
    final active = chord ?? mods.toList();
    if (active.contains(_shift) && code >= 97 && code <= 122) code -= 32;
    widget.press(code, active);
    consume();
  }

  void startRepeat(int code) {
    stopRepeat();
    final active = mods.toList();
    emit(code, active);
    repeat = Timer.periodic(const Duration(milliseconds: 68), (_) {
      if (!input.hasFocus || ModalRoute.of(context)?.isCurrent == false) {
        stopRepeat();
        return;
      }
      widget.press(code, active);
    });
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
    if (text.length > 1 && mods.isEmpty && widget.typeKeys != null) {
      widget.typeKeys!(text.runes.map(keyForRune));
      return;
    }
    for (final r in text.runes) {
      emit(keyForRune(r));
    }
  }

  Widget get editor => SizedBox(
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
  );

  Widget keycap(
    String label,
    VoidCallback action, {
    VoidCallback? hold,
    bool selected = false,
    bool pinned = false,
    bool accent = false,
    String? hint,
  }) {
    final foreground = selected
        ? design.bg
        : accent
        ? design.iris
        : Colors.white;
    return Semantics(
      button: true,
      selected: selected,
      hint: hint,
      value: pinned ? 'Locked' : null,
      child: InkWell(
        canRequestFocus: false,
        borderRadius: BorderRadius.circular(9),
        onLongPress: hold,
        onTap: action,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 1.5, vertical: 3),
          child: Ink(
            decoration: BoxDecoration(
              color: selected
                  ? design.iris
                  : accent
                  ? const Color(0xff373151)
                  : const Color(0xff2b2e3b),
              border: Border.all(
                color: selected ? Colors.transparent : Colors.white10,
              ),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        maxLines: 1,
                        style: TextStyle(
                          color: foreground,
                          fontSize: label.length == 1 ? 18 : 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
                if (pinned)
                  Positioned(
                    top: 1,
                    right: 2,
                    child: Icon(
                      Icons.lock_rounded,
                      size: 10,
                      color: foreground,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget modifier(String name, int code) => keycap(
    name,
    () => setState(() {
      locked.remove(code);
      if (!mods.remove(code)) mods.add(code);
    }),
    hold: () {
      HapticFeedback.selectionClick();
      setState(() {
        mods.add(code);
        locked.add(code);
      });
    },
    selected: mods.contains(code),
    pinned: locked.contains(code),
    hint: 'Tap for the next key. Hold to lock. Tap again to release.',
  );

  Widget key(String label, int code) {
    final cap = keycap(
      label,
      () => emit(code),
      hint: _repeatable.contains(code) ? 'Hold to repeat' : null,
    );
    if (!_repeatable.contains(code)) return cap;
    return LayoutBuilder(
      builder: (_, bounds) => GestureDetector(
        excludeFromSemantics: true,
        onLongPressStart: (_) => startRepeat(code),
        onLongPressEnd: (_) => stopRepeat(),
        onLongPressCancel: stopRepeat,
        onLongPressMoveUpdate: (e) {
          if (repeat != null &&
              !(Offset.zero & bounds.biggest)
                  .inflate(8)
                  .contains(e.localPosition)) {
            stopRepeat();
          }
        },
        child: cap,
      ),
    );
  }

  // Named actions send exactly the shortcut shown. Clipboard buttons
  // explicitly cross devices, while shell shortcuts stay on the host.
  Widget shortcut(String label, int code, [List<int> chord = const [_ctrl]]) =>
      keycap(label, () => emit(code, chord));

  int get primary => widget.macHost ? _super : _ctrl;
  Widget edit(String label, int code) => shortcut(label, code, [primary]);

  Widget clipboard(String label, VoidCallback? transfer, int fallback) =>
      keycap(label, () {
        consume();
        if (transfer == null) {
          emit(fallback, [primary]);
        } else {
          transfer();
        }
      }, accent: true);

  List<Widget> panelKeys(_Panel panel) => switch (panel) {
    _Panel.edit => [
      edit('Select all', 97),
      clipboard('Copy', widget.copy, 99),
      clipboard('Paste', widget.paste, 118),
      edit('Undo', 122),
      shortcut('Redo', 122, [primary, _shift]),
      edit(widget.macHost ? 'Cmd+X' : 'Ctrl+X', 120),
      edit(widget.macHost ? 'Cmd+V' : 'Ctrl+V', 118),
      edit('Address', 108),
      edit('Find', 102),
      edit('Save', 115),
    ],
    _Panel.move => [
      key('Home', 0xff50),
      key('End', 0xff57),
      key('PgUp', 0xff55),
      key('PgDn', 0xff56),
      key('Ins', 0xff63),
      key('Del', 0xffff),
      if (!widget.macHost) modifier('Super', _super),
      if (widget.macHost)
        shortcut('Cmd Tab', 0xff09, const [_super])
      else
        shortcut('Alt Tab', 0xff09, const [_alt]),
      shortcut('Ctrl Tab', 0xff09),
      shortcut('⇧ Tab', 0xff09, const [_shift]),
      key('⌫', 0xff08),
      key('Enter', 0xff0d),
    ],
    _Panel.functions => [for (var i = 1; i <= 12; i++) key('F$i', 0xffbd + i)],
    _Panel.shell => [
      for (final letter in 'cdzlruaewk'.split(''))
        shortcut('Ctrl+${letter.toUpperCase()}', letter.codeUnitAt(0)),
      shortcut('Ctrl+⇧C', 99, const [_ctrl, _shift]),
      shortcut('Ctrl+⇧V', 118, const [_ctrl, _shift]),
    ],
    _Panel.symbols => [
      for (final symbol in r'|\/~`-_$&<>#'.split(''))
        key(symbol, symbol.codeUnitAt(0)),
    ],
  };

  Widget tabs() => Row(
    children: [
      for (final tab in _Panel.values)
        Expanded(
          child: keycap(tab.label, () {
            stopRepeat();
            setState(() => panel = tab);
          }, selected: panel == tab),
        ),
    ],
  );

  Widget strip(List<Widget> children, double width, {Key? key}) =>
      SingleChildScrollView(
        key: key,
        scrollDirection: Axis.horizontal,
        // The ink belongs inside the viewport so it scrolls with the keys.
        child: Material(
          type: MaterialType.transparency,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final child in children)
                SizedBox(width: width, child: child),
            ],
          ),
        ),
      );

  Widget palette(bool short) {
    final buttons = panelKeys(panel);
    if (short) {
      return SizedBox(
        height: 44,
        child: strip(
          buttons,
          panel == _Panel.edit ? 78 : 57,
          key: ValueKey(panel),
        ),
      );
    }
    final columns = buttons.length ~/ 2;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final offset in [0, columns])
          SizedBox(
            height: 44,
            child: Row(
              children: [
                for (final button in buttons.skip(offset).take(columns))
                  Expanded(child: button),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final available =
        widget.viewportHeight ??
        media.size.height - media.viewInsets.bottom - media.padding.vertical;
    final short = available < 300;
    final single = available < 146;
    return IconButtonTheme(
      data: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(40, 44),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: EdgeInsets.zero,
          iconSize: 21,
        ),
      ),
      child: Material(
        color: design.panel,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (expanded && !single) ...[
              if (!short) SizedBox(height: 44, child: tabs()),
              palette(short),
              if (!short && available >= 390)
                const SizedBox(
                  height: 22,
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        'Hold a modifier to lock  ·  Hold arrows to repeat',
                        maxLines: 1,
                        style: TextStyle(fontSize: 12, color: design.muted),
                      ),
                    ),
                  ),
                ),
            ],
            SizedBox(
              key: const ValueKey('inputBar'),
              height: 44,
              child: Row(
                children: [
                  editor,
                  if (widget.androidHost)
                    Expanded(
                      child: strip([
                        clipboard('Paste', widget.paste, 118),
                        edit('Select all', 97),
                        for (final entry in _baseKeys.entries)
                          key(entry.key, entry.value),
                        key('Home', 0xff50),
                        key('End', 0xff57),
                      ], 62),
                    )
                  else ...[
                    for (final entry in {
                      if (widget.macHost) 'Cmd': _super,
                      'Ctrl': _ctrl,
                      'Alt': _alt,
                      'Shift': _shift,
                    }.entries)
                      SizedBox(
                        width: entry.key == 'Alt' ? 35 : 42,
                        child: modifier(entry.key, entry.value),
                      ),
                    if (!widget.macHost &&
                        mods.contains(_super) &&
                        (!expanded || panel != _Panel.move))
                      SizedBox(width: 46, child: modifier('Super', _super)),
                    const VerticalDivider(width: 4, indent: 9, endIndent: 9),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (_, box) {
                          if (single && expanded) {
                            return strip(
                              [for (final p in _Panel.values) ...panelKeys(p)],
                              64,
                              key: const ValueKey('allKeys'),
                            );
                          }
                          if (short && expanded) {
                            return SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: SizedBox(
                                width: box.maxWidth.clamp(250, double.infinity),
                                child: Material(
                                  type: MaterialType.transparency,
                                  child: tabs(),
                                ),
                              ),
                            );
                          }
                          return strip([
                            for (final entry in _baseKeys.entries)
                              key(entry.key, entry.value),
                          ], (box.maxWidth / 6).clamp(31.0, 48.0));
                        },
                      ),
                    ),
                    IconButton(
                      constraints: const BoxConstraints.tightFor(
                        width: 40,
                        height: 44,
                      ),
                      tooltip: expanded ? 'Fewer keys' : 'More keys',
                      color: design.iris,
                      icon: Icon(
                        expanded
                            ? Icons.expand_more_rounded
                            : Icons.apps_rounded,
                      ),
                      onPressed: () {
                        stopRepeat();
                        setState(() => expanded = !expanded);
                      },
                    ),
                  ],
                  IconButton(
                    constraints: const BoxConstraints.tightFor(
                      width: 40,
                      height: 44,
                    ),
                    tooltip: 'Hide keyboard',
                    onPressed: widget.done,
                    icon: const Icon(Icons.keyboard_hide_outlined),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
