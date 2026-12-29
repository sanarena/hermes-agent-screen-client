import 'dart:convert';

/// Network addresses, invitations and calls are transient. The host identity
/// and trusted devices stay in Keychain.
class MacHostPlan {
  const MacHostPlan(this.control, this.remote, this.permanent);
  final bool control, remote, permanent;
  static const key = 'macHostPlan.v1';

  String encode() => jsonEncode([control, remote, permanent]);

  static MacHostPlan? read(String? value) {
    if (value == null) return null;
    try {
      if (jsonDecode(value) case [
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
