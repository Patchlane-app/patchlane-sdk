import 'package:patchlane_client/src/install_challenge.dart';
import 'package:test/test.dart';

void main() {
  // The server's test has the same (TestInstallChallenge).
  test('is what the server makes', () {
    final hex = [
      for (final b in installChallenge('shop', '0' * 32, 'abcdef0123456789', 7))
        b.toRadixString(16).padLeft(2, '0'),
    ].join();
    expect(hex, 'b4f63dd05053edf58d66055042ed6d60f0708e670d80b7627a18f508cdcc7785');
  });
}
