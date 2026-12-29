import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/util/lambent_enhancement_defaults.dart';
import 'package:moonfin/util/lambent_screen.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _pc =
    'http://pc/v1/enhanced/plex-1/master.m3u8?tv=1&q=4&hdr=1&dv=1&blacks=1&maxh=2160';

void main() {
  late UserPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    LambentScreen.hdrRefused = false;
    LambentEnhancement.overrides = LambentEnhancement.none;
    LambentEnhancement.compareOnly = false;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    PlatformDetection.setTvMode(false);
    PlatformDetection.setDisplayHdrTypes(null);
    PlatformDetection.setMediaCodecCapabilities(null);
    LambentScreen.hdrRefused = false;
    LambentEnhancement.overrides = LambentEnhancement.none;
    LambentEnhancement.sdrOnly = () => false;
    LambentEnhancement.dolbyVisionWithHdr = () => true;
  });

  void androidTv(List<String>? types) {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PlatformDetection.setTvMode(true);
    PlatformDetection.setDisplayHdrTypes(types);
  }

  Map<String, String> opened() =>
      Uri.parse(LambentEnhancement.applyOverrides(_pc)).queryParameters;

  test('a Dolby Vision television gets what the server chose', () {
    androidTv(['DOLBY_VISION', 'HDR10']);
    expect(LambentScreen.takesDolbyVision, isTrue);
    expect(LambentScreen.sdrOnly, isFalse);
    final asked = lambentScreenDefaults(prefs);
    expect(asked, isNot(contains('RtxHdr')));
    expect(asked, isNot(contains('DolbyVision')));
  }, skip: PlatformDetection.isAppleTV);

  test('an HDR10 television gets HDR10, even with Dolby Vision set on', () async {
    androidTv(['HDR10', 'HLG']);
    await prefs.set(UserPreferences.lambentDolbyVision, LambentServerChoice.on);
    final asked = lambentScreenDefaults(prefs);
    expect(asked['DolbyVision'], isFalse);
    expect(asked, isNot(contains('RtxHdr')));
  }, skip: PlatformDetection.isAppleTV);

  test('an SDR television gets SDR, whatever the viewer turned on', () async {
    androidTv(const []);
    await prefs.set(UserPreferences.lambentRtxHdr, LambentServerChoice.on);
    final asked = lambentScreenDefaults(prefs);
    expect(asked['RtxHdr'], isFalse);
    expect(asked['DolbyVision'], isFalse);

    bindLambentEnhancementDefaults(prefs);
    LambentEnhancement.overrides = const LambentEnhancement(hdr: true, dolbyVision: true);
    expect(opened()['hdr'], '0');
    expect(opened()['dv'], '0');
  }, skip: PlatformDetection.isAppleTV);

  test('a television that has not answered, and a phone, change nothing', () {
    androidTv(null);
    expect(LambentScreen.takesDolbyVision, isNull);
    expect(LambentScreen.sdrOnly, isFalse);
    PlatformDetection.setTvMode(false);
    PlatformDetection.setDisplayHdrTypes(const []);
    expect(LambentScreen.takesDolbyVision, isNull);
    expect(LambentScreen.sdrOnly, isFalse);
  }, skip: PlatformDetection.isAppleTV);

  // flutter test --dart-define=MOONFIN_TVOS=true
  test('an Apple TV is asked before each play, and silence keeps its last answer', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Object? answer;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('moonfin/native_apple_player_control');
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'displayTakesDolbyVision');
      return answer;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      LambentScreen.appleTakesDolbyVision = null;
    });
    await LambentScreen.refresh();
    expect(LambentScreen.takesDolbyVision, isNull);
    for (final (said, kept) in [(true, true), (null, true), (false, false)]) {
      answer = said;
      await LambentScreen.refresh();
      expect(LambentScreen.takesDolbyVision, kept);
    }
    expect(lambentScreenDefaults(prefs)['DolbyVision'], isFalse);
  }, skip: !PlatformDetection.isAppleTV);

  test('after a refusal the stream is asked for in SDR, until the app comes back', () {
    bindLambentEnhancementDefaults(prefs);
    expect(LambentEnhancement.applyOverrides(_pc), _pc);
    LambentScreen.hdrRefused = true;
    expect(opened()['hdr'], '0');
    expect(opened()['dv'], '0');
    expect(lambentScreenDefaults(prefs)['RtxHdr'], isFalse);
    LambentScreen.cameBack();
    expect(LambentEnhancement.applyOverrides(_pc), _pc);
  });
}
