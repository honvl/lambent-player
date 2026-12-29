import 'package:moonfin/playback/lambent_device_upscale.dart';
import 'package:playback_core/playback_core.dart';

import 'enhancement_chip.dart';

/// What the native Apple player's chip and panel
/// (tvos/Runner/Playback/Lambent/LambentEnhancementPanel.swift) show, and what
/// the panel's changes mean. The panel itself is Swift, since that player
/// covers Flutter's view; the rules are here, shared with the Android panel's
/// (enhancement_panel.dart) through [LambentEnhancement].

/// The chip: who works on the picture, then what they make of it.
/// "PC · 4K HDR", "PC · 1080p HDR · AI upscale" when this device upscales what
/// the PC sends, "Apple TV · Auto HDR · AI upscale" for the original file, and
/// "Original" when nobody touches it.
String applePlayerEnhancementLabel(
  String? url, {
  required String? deviceWork,
  required String deviceName,
}) {
  final label = lambentEnhancementLabel(url);
  if (label != null) return 'PC · ${withDeviceUpscale(label, url, deviceWork)}';
  return lambentDeviceWorks(deviceWork)
      ? '$deviceName · $deviceWork'
      : 'Original';
}

/// The panel's "On this device" row, with the Auto HDR network by name:
/// "Auto HDR (Salutu) · AI upscale". Null when the plan gives this device
/// nothing to do and it does nothing.
String? applePlayerDeviceRow(
  String? url, {
  required String? deviceWork,
  required String? network,
}) {
  if (deviceWork == null) {
    return LambentEnhancement.clientSteps(url) ? 'Starting' : null;
  }
  return network == null
      ? deviceWork
      : deviceWork.replaceFirst('Auto HDR', 'Auto HDR ($network)');
}

/// [current] with the settings the panel's [change] names.
LambentEnhancement enhancementFromPanel(
  LambentEnhancement current,
  Map<String, dynamic> change,
) {
  int? number(String key) => (change[key] as num?)?.toInt();
  final hdr = change['hdr'] as bool?;
  return current.copyWith(
    quality: number('quality'),
    hdr: hdr,
    // Dolby Vision rides on HDR, and comes on with it.
    dolbyVision: hdr == false
        ? false
        : change['dolbyVision'] as bool? ??
              (hdr == true &&
                      current.hdr != true &&
                      LambentEnhancement.dolbyVisionWithHdr()
                  ? true
                  : null),
    deepenBlacks: change['deepenBlacks'] as bool?,
    compare: change['compare'] as bool?,
    hdrStrength: number('hdrStrength'),
    saturation: number('saturation'),
    contrast: number('contrast'),
    peakNits: number('peakNits'),
  );
}
