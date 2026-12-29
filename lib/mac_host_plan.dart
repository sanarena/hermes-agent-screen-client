import 'dart:convert';

/// Network addresses, invitations and calls are transient. The host identity
/// and trusted devices stay in secure storage.
class MacHostPlan {
  const MacHostPlan(
    this.control,
    this.remote,
    this.permanent, {
    this.keepReady = false,
    this.source,
    this.label,
  });
  final String? source, label;
  static const displayKey = 'desktopHostPlan.v1';
  bool matches(Map<String, String> displays) =>
      source != null && label != null && displays[source] == label;
  final bool control, remote, permanent, keepReady;
  static const key = 'macHostPlan.v1';

  String encode() => jsonEncode([
    control,
    remote,
    permanent,
    if (source != null) ...[source, label] else if (keepReady) true,
  ]);

  static MacHostPlan? read(String? value, {bool display = false}) {
    if (value == null) return null;
    try {
      final data = jsonDecode(value);
      if (display) {
        if (data
            case [
              final bool control,
              final bool remote,
              final bool permanent,
              final String id,
              final String label,
            ]
            when id.isNotEmpty && label.isNotEmpty) {
          return MacHostPlan(
            control,
            remote,
            permanent,
            source: id,
            label: label,
          );
        }
        return null;
      }
      if (data case [
        final bool control,
        final bool remote,
        final bool permanent,
        final bool ready,
      ]) {
        return MacHostPlan(control, remote, permanent, keepReady: ready);
      }
      if (data case [
        final bool control,
        final bool remote,
        final bool permanent,
      ]) {
        return MacHostPlan(control, remote, permanent);
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}
