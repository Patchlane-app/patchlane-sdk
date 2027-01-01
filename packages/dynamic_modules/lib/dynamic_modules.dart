// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:typed_data' show Uint8List;

// What an app gets from an unmodified Flutter: flutter run, flutter test, an
// IDE. That Flutter has none of the engine's functions, so naming them here
// would keep the app from compiling. `patchlane release` and `patchlane patch`
// compile the app with the library that calls the engine in place of this one
// (kept in the CLI); both have the same functions.

/// Whether the app is built with the Patchlane engine. Where it is not, no
/// function here does anything.
const bool codepushCompiled = false;

Never _none() => throw UnsupportedError(
  'this app was not built by patchlane: it has no engine that loads code',
);

/// Load a dynamic module from [uri] and execute its entry point method.
Future<Object?> loadModuleFromUri(Uri uri) async => _none();

/// Load a dynamic module from [bytes] and execute its entry point method.
Future<Object?> loadModuleFromBytes(Uint8List bytes) async => _none();

/// From the next call on, [target] runs the code of [replacement].
void replaceFunction(Function target, Function replacement) => _none();

/// Like [replaceFunction], for the function with index [id] in the build.
/// False: this build has no such function.
bool replaceFunctionById(int id, Function replacement) => false;

/// Build ID of the running snapshot. Null: there is none to patch.
String? codepushBuildId() => null;

/// Undoes [replaceFunctionById]. False: nothing was replaced.
bool restoreFunctionById(int id) => false;

/// Whether both signatures of [message] are valid. False: nothing here can
/// check them.
bool codepushVerifySignature(
  Uint8List message, {
  required Uint8List ed25519Signature,
  required Uint8List ed25519PublicKey,
  required Uint8List mldsa65Signature,
  required Uint8List mldsa65PublicKey,
}) => false;

/// The SHA-256 of [bytes] as lowercase hex.
String codepushSha256(Uint8List bytes) => _none();

/// The public keys in the app's own signed package. Null: none were read.
({
  Map<String, (Uint8List, Uint8List)> signing,
  Map<String, (Uint8List, Uint8List)> root,
})?
codepushEngineKeys() => null;

/// What the engine applied before main() ran. Null: nothing.
({int patch, List<int> ids, String? error})? codepushBootResult() => null;
