import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const MethodChannel _channel = MethodChannel('dev.patchlane/patchlane_flutter');

/// What the hardware of the phone says about [challenge], as the server reads
/// it: on Android the certificates of a key made for this and deleted right
/// after (key attestation), on iOS an App Attest attestation and the app's
/// team. Null elsewhere, and on a phone that cannot.
Future<Map<String, Object?>?> installProof(Uint8List challenge) async {
  if (kIsWeb) return null;
  final platform = defaultTargetPlatform;
  if (platform != TargetPlatform.android && platform != TargetPlatform.iOS) {
    return null;
  }
  try {
    final answer = await _channel
        .invokeMapMethod<String, Object?>('proof', {'challenge': challenge});
    return switch (answer) {
      {'certificates': final List<Object?> chain} => {
          'android': [for (final c in chain) base64Encode(c! as Uint8List)],
        },
      {'attestation': final Uint8List object, 'team': final String team} => {
          'ios': base64Encode(object),
          'team': team,
        },
      _ => null,
    };
  } catch (_) {
    // An app that did not register the plugin, or a platform error.
    return null;
  }
}
