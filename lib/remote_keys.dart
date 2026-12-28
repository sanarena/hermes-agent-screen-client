/// The wire uses X11 keysyms. Apple's Screen Sharing maps Super to Command.
class RemoteKeys {
  static const control = 0xffe3, command = 0xffeb;
  final bool appleClient, macHost;
  const RemoteKeys({required this.appleClient, required this.macHost});

  int get primary => macHost ? command : control;
  int get secondary => macHost ? control : command;

  int map(int code) {
    if (appleClient == macHost) return code;
    return switch (code) {
      control || 0xffe4 => command + (code - control),
      command || 0xffec => control + (code - command),
      _ => code,
    };
  }

  bool clipboard(
    String label, {
    required bool meta,
    required bool ctrl,
    required bool shift,
    required bool alt,
  }) =>
      (label == 'c' || label == 'v') &&
      !shift &&
      !alt &&
      (appleClient ? meta && !ctrl : ctrl && !meta);
}
