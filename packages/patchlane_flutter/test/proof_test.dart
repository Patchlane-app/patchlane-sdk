import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:patchlane_flutter/src/proof.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.patchlane/patchlane_flutter');
  final challenge = Uint8List.fromList(List.filled(32, 7));

  Future<Map<String, Object?>?> asked(
      TargetPlatform platform, Object? Function() answer) async {
    debugDefaultTargetPlatformOverride = platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'proof');
      expect((call.arguments as Map)['challenge'], challenge);
      return answer();
    });
    try {
      return await installProof(challenge);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  test('says it as the server reads it', () async {
    final bytes = Uint8List.fromList([1, 2, 3]);
    expect(
        await asked(TargetPlatform.android, () => {
              'certificates': [bytes, bytes]
            }),
        {
          'android': ['AQID', 'AQID']
        });
    expect(
        await asked(TargetPlatform.iOS,
            () => {'attestation': bytes, 'team': 'ABCDE12345'}),
        {'ios': 'AQID', 'team': 'ABCDE12345'});
  });

  test('is nothing where the phone cannot', () async {
    expect(await asked(TargetPlatform.android, () => null), isNull);
    expect(await asked(TargetPlatform.iOS, () => throw PlatformException(code: 'x')), isNull);
    expect(await asked(TargetPlatform.macOS, () => fail('asked')), isNull);
  });
}
