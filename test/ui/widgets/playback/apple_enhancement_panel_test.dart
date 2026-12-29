import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/playback/apple_enhancement_panel.dart';
import 'package:playback_core/playback_core.dart';

const _pc =
    'http://pc/v1/enhanced/plex-1/master.m3u8?q=4&hdr=1&dv=1&blacks=1&maxh=2160&cup=2160';
const _file = 'http://pc/Videos/1/stream?static=true&cup=2160&chdr=1';

void main() {
  test('the chip says which machine works on the picture', () {
    String chip(String url, String? work) => applePlayerEnhancementLabel(
      url,
      deviceWork: work,
      deviceName: 'Apple TV',
    );
    expect(chip(_pc, 'Not needed'), 'PC · 4K HDR');
    expect(
      chip(_pc.replaceFirst('maxh=2160', 'maxh=1080'), 'AI upscale'),
      'PC · 1080p HDR · AI upscale',
    );
    expect(
      chip(_file, 'Auto HDR · AI upscale'),
      'Apple TV · Auto HDR · AI upscale',
    );
    expect(chip(_file, null), 'Original');
    expect(chip(_file, 'Not needed'), 'Original');
    expect(chip(_file, 'Not available for this video'), 'Original');
  });

  test("the device's row names its Auto HDR network", () {
    expect(
      applePlayerDeviceRow(
        _file,
        deviceWork: 'Auto HDR · AI upscale',
        network: 'Salutu',
      ),
      'Auto HDR (Salutu) · AI upscale',
    );
    expect(
      applePlayerDeviceRow(_file, deviceWork: null, network: null),
      'Starting',
    );
    expect(
      applePlayerDeviceRow(_pc, deviceWork: 'Not needed', network: null),
      'Not needed',
    );
    expect(
      applePlayerDeviceRow(
        'http://pc/Videos/1/stream',
        deviceWork: null,
        network: null,
      ),
      isNull,
    );
  });

  test("the panel's changes pin only what they name", () {
    final now = LambentEnhancement.fromUrl(_pc);
    LambentEnhancement pinned(Map<String, dynamic> change) =>
        enhancementFromPanel(now, change).changesFrom(now);
    expect(pinned({'quality': 2}), const LambentEnhancement(quality: 2));
    expect(
      pinned({'dolbyVision': false}),
      const LambentEnhancement(dolbyVision: false),
    );
    // Dolby Vision goes with HDR, and comes back with it.
    expect(
      pinned({'hdr': false}),
      const LambentEnhancement(hdr: false, dolbyVision: false),
    );
    final off = enhancementFromPanel(now, {'hdr': false});
    expect(enhancementFromPanel(off, {'hdr': true}).dolbyVision, isTrue);
    expect(
      pinned({'saturation': 120, 'live': true}),
      const LambentEnhancement(saturation: 120),
    );
  });
}
