/// Code push for a Flutter app: the client, and the guard that watches over a
/// patch (see [CodepushGuard]). An app needs this package only.
///
/// ```dart
/// final codepush = CodepushClient(server: Uri.parse('https://...'), app: 'id');
/// await codepush.start();
/// guardCodepush(codepush);
/// runApp(...);
/// ```
library;

import 'package:patchlane_client/patchlane_client.dart';
import 'package:flutter/foundation.dart' show FlutterErrorDetails;

import 'src/exit.dart';
import 'src/guard.dart';
import 'src/proof.dart';

export 'package:patchlane_client/patchlane_client.dart';

export 'src/exit.dart' show ProcessExit, lastExit;
export 'src/guard.dart';

/// Starts a [CodepushGuard] for [client]. Call after `client.start()` and
/// before `runApp`.
///
/// Also lets [client] say how the previous launch ended (see [lastExit]),
/// on Android: a crash of it is reported whenever it came, and a patch
/// dropped because its launch never became healthy is reported with how
/// that launch ended. A crash that kills the process leaves no Dart error,
/// and this is what `patchlane errors` shows of it. On iOS the engine records a
/// crash itself and [client] needs nothing from here.
///
/// And lets [client] send a proof with the report of an installed patch that
/// it comes from a real phone with the real app (see [CodepushClient.proof]).
CodepushGuard guardCodepush(
  CodepushClient client, {
  Duration healthyAfter = const Duration(seconds: 2),
  bool Function(FlutterErrorDetails details)? breaks,
}) {
  client.exitInfo ??= (pid) async {
    final exit = await lastExit(pid: pid);
    return exit == null
        ? null
        : CodepushExit(exit.reason, trace: exit.trace, crashed: exit.crashed);
  };
  client.proof ??= installProof;
  return CodepushGuard.install(
    _Client(client),
    healthyAfter: healthyAfter,
    breaks: breaks,
  );
}

class _Client implements PatchHealth {
  _Client(this._client);

  final CodepushClient _client;

  @override
  int? get runningPatch => _client.runningPatch;

  @override
  Future<void> markHealthy() => _client.markHealthy();

  @override
  Future<void> fail(String reason) => _client.fail(reason);

  @override
  Future<void> reportError(Object error, StackTrace? stack, {String? where}) =>
      _client.reportError(error, stack, where: where);
}
