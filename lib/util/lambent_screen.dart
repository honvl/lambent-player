import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

import 'platform_detection.dart';

/// What the screen shows, where Lambent has to ask the PC for less than the
/// player can decode. The device profile answers for the decoder (on Android)
/// or for any HDR at all (on an Apple TV), neither of which is the television.
abstract final class LambentScreen {
  /// Whether the television takes Dolby Vision; null when it hasn't said, or
  /// where nobody asks it (a phone, a tablet, a computer).
  static bool? get takesDolbyVision {
    if (kIsWeb) return false;
    if (PlatformDetection.isAppleTV) return appleTakesDolbyVision;
    if (!_asksAndroidTv) return null;
    return PlatformDetection.supportsDolbyVision;
  }

  /// What the Apple TV said before the last play ([refresh]). Android TV keeps
  /// its own up to date (DisplayHdrProbe).
  @visibleForTesting
  static bool? appleTakesDolbyVision;

  /// Asks the Apple TV again, before a play: the television may be another
  /// one, or have been asleep. No answer keeps the last.
  static Future<void> refresh() async {
    if (!PlatformDetection.isAppleTV) return;
    try {
      appleTakesDolbyVision =
          await const MethodChannel(
            'moonfin/native_apple_player_control',
          ).invokeMethod<bool>('displayTakesDolbyVision') ??
          appleTakesDolbyVision;
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
  }

  /// Whether the picture has to be SDR: the television has no HDR10, or
  /// Apple's player has just refused an HDR stream for it ([hdrRefused]).
  /// False when nobody knows.
  static bool get sdrOnly =>
      hdrRefused || (_asksAndroidTv && !PlatformDetection.supportsHdr10);

  /// Apple's player refused an enhanced HDR stream because the output is SDR:
  /// the Apple TV is set to an SDR format with Match Dynamic Range off. tvOS
  /// has no way to ask for that setting, so the refusal is the only answer.
  /// Cleared when the app comes back ([cameBack]), since changing the setting
  /// means leaving the app.
  static bool hdrRefused = false;

  static void cameBack() => hdrRefused = false;

  /// The panel's word for Auto HDR on a screen that can't show it.
  static const sdrReason = 'TV is in SDR';

  static bool get _asksAndroidTv =>
      PlatformDetection.isAndroid &&
      PlatformDetection.isTV &&
      PlatformDetection.hasDisplayHdrCapabilities;
}
