import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The sandboxed Mac app joins a Lambent Server through a tunnel that binds a
/// UDP socket and listens on loopback. Without network.server the sandbox
/// refuses both, and only a store build shows it.
void main() {
  test('the Mac release may open the sockets the tunnel needs', () {
    final plist = File('macos/Runner/Release.entitlements').readAsStringSync();
    for (final key in const ['app-sandbox', 'network.client', 'network.server']) {
      expect(
        plist,
        matches(RegExp('<key>com\\.apple\\.security\\.${RegExp.escape(key)}</key>\\s*<true/>')),
        reason: key,
      );
    }
  });
}
