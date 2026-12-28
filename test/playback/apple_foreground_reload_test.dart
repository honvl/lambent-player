import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/apple_foreground_reload.dart';

const _codec = StandardMethodCodec();

/// Calls into Dart the way the native player does.
Future<ByteData?> _fromNative(String method) {
  final answer = Completer<ByteData?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        'moonfin/ios_aether_control',
        _codec.encodeMethodCall(MethodCall(method)),
        answer.complete,
      );
  return answer.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the player hears back only once the tunnel is up again', () async {
    final tunnel = Completer<void>();
    bindAppleForegroundReload(() => tunnel.future);

    var answered = false;
    final answer = _fromNative('reviveTunnel').then((reply) {
      answered = true;
      return reply;
    });
    await pumpEventQueue();
    expect(answered, isFalse);

    tunnel.complete();
    expect(_codec.decodeEnvelope((await answer)!), isNull);
  });

  test('any other call goes unanswered', () async {
    var revived = false;
    bindAppleForegroundReload(() async => revived = true);
    expect(await _fromNative('somethingElse'), isNull);
    expect(revived, isFalse);
  });
}
