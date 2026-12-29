import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/playback/lambent_device_upscale.dart';
import 'package:moonfin/playback/native_apple_player_backend.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/util/lambent_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _control = MethodChannel('moonfin/native_apple_player_control');
const _events = MethodChannel('moonfin/native_apple_player_events');

/// Events the backend answers itself; every other one is a control the viewer
/// pressed, which only acts when it reaches the player host.
const _backendsOwn = {
  'state',
  'presented',
  'dismissed',
  'userExited',
  'tracksChanged',
  'completed',
  'syncDelays',
  'engineLog',
  'credentialsRefused',
  'playerError',
  'error',
  'lambentUpscale',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NativeApplePlayerBackend backend;

  Future<void> send(Map<String, Object?> event) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _events.name,
            const StandardMethodCodec().encodeSuccessEnvelope(event),
            (_) {},
          );

  setUp(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_control, (_) async => null);
    messenger.setMockMethodCallHandler(_events, (_) async => null);
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    backend = NativeApplePlayerBackend(UserPreferences(store));
  });

  tearDown(() => backend.dispose());

  test(
    'every control the native player sends reaches the player host',
    () async {
      final names = <String>{};
      for (final file in Directory(
        'tvos/Runner/Playback',
      ).listSync(recursive: true)) {
        // The Flutter player's own channel has its own backend.
        if (file is! File ||
            !file.path.endsWith('.swift') ||
            file.path.endsWith('AetherVideoChannel.swift')) {
          continue;
        }
        names.addAll(
          RegExp(r'"event"(?:\]\s*=|:)\s*"(\w+)"')
              .allMatches(file.readAsStringSync())
              .map((m) => m.group(1)!),
        );
      }
      expect(names, containsAll(['setLambent', 'selectAudio', 'skipSegment']));

      final heard = <String>{};
      final sub = backend.uiActionStream.listen(
        (e) => heard.add('${e['event']}'),
      );
      final controls = names.difference(_backendsOwn);
      for (final name in controls) {
        await send({'event': name});
      }
      await pumpEventQueue();
      await sub.cancel();
      expect(
        controls.difference(heard),
        isEmpty,
        reason: 'dropped by _handleEvent',
      );
    },
  );

  test(
    'what the device does to the picture is told, and cleared by a stop',
    () async {
      await send({
        'event': 'lambentUpscale',
        'label': 'Auto HDR · AI upscale',
        'network': 'Salutu',
      });
      await pumpEventQueue();
      expect(lambentDeviceUpscale.value, 'Auto HDR · AI upscale');
      expect(lambentDeviceHdrNetwork.value, 'Salutu');
      await backend.stop();
      expect(lambentDeviceUpscale.value, isNull);
      expect(lambentDeviceHdrNetwork.value, isNull);
    },
  );

  test('a refused HDR stream is noted before the error goes on', () async {
    LambentScreen.hdrRefused = false;
    addTearDown(() => LambentScreen.hdrRefused = false);
    final noted = <bool>[];
    final sub = backend.errorStream.listen(
      (_) => noted.add(LambentScreen.hdrRefused),
    );
    await send({
      'event': 'playerError',
      'kind': 'unsupported_container',
      'recoverable': true,
    });
    await send({
      'event': 'playerError',
      'kind': 'hdr_refused',
      'recoverable': true,
    });
    await pumpEventQueue();
    await sub.cancel();
    expect(noted, [false, true]);
  });
}
