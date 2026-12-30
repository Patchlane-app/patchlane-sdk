import 'dart:convert';
import 'dart:typed_data';

import 'package:patchlane_diff/patchlane_diff.dart' show sha256;

/// What a phone vouches for when it reports an installed patch: 32 bytes
/// that belong to one device, release and patch. A proof of it is worth
/// nothing for any other install. The server makes the same
/// (domain.InstallChallenge).
Uint8List installChallenge(
        String app, String device, String release, int patch) =>
    sha256(utf8
        .encode('patchlane install 1\n$app\n$device\n$release\n$patch'));
