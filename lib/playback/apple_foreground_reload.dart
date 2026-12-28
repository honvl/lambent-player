import 'package:flutter/services.dart';

/// Answers the Apple player, which asks for the tunnel to the PC back before it
/// reloads a stream the system closed while the app was away
/// (AetherVideoChannel.reviveTunnel).
void bindAppleForegroundReload(Future<void> Function() reviveTunnel) {
  const MethodChannel('moonfin/ios_aether_control').setMethodCallHandler((
    call,
  ) async {
    if (call.method != 'reviveTunnel') throw MissingPluginException();
    await reviveTunnel();
  });
}
