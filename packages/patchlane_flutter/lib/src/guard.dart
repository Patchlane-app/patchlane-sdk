import 'dart:async';
import 'dart:ui' show ErrorCallback, FrameTiming, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// What the guard needs of a code push client (package:patchlane_client's
/// CodepushClient has it).
abstract interface class PatchHealth {
  /// The patch this process runs, if any.
  int? get runningPatch;

  /// The app works with the running patch.
  Future<void> markHealthy();

  /// Drops the running patch: the app does not work with it.
  Future<void> fail(String reason);

  /// Tells the server of an error of the running app.
  Future<void> reportError(Object error, StackTrace? stack, {String? where});
}

/// Watches the app from its start until it has shown that it works.
///
/// The running patch is healthy once a frame was drawn (rasterized, not
/// just built) and [healthyAfter] passed without the framework failing to
/// build, lay out or paint. An app that only waits for its first build marks
/// a patch healthy whose widgets threw and left the screen empty.
///
/// When the framework does fail before that, the patch is dropped at once:
/// the release's code is back for whatever is built next, and for good from
/// the next launch. Every error the framework or the platform dispatcher
/// reports goes to the server with the patch it ran, for `patchlane errors`.
///
/// Handlers set before the guard keep being called.
class CodepushGuard {
  CodepushGuard._(this._client, this.healthyAfter, this._breaks);

  /// Starts watching. Call after the client's `start()` and before
  /// `runApp`.
  ///
  /// [breaks] tells whether an error the framework caught means the app does
  /// not work with the patch. Without it: any error from building, laying
  /// out or painting widgets.
  static CodepushGuard install(
    PatchHealth client, {
    Duration healthyAfter = const Duration(seconds: 2),
    bool Function(FlutterErrorDetails details)? breaks,
  }) {
    WidgetsFlutterBinding.ensureInitialized();
    final guard = CodepushGuard._(client, healthyAfter, breaks ?? brokeTheApp);
    guard._install();
    return guard;
  }

  /// Whether [details] is an error from building, laying out or painting.
  static bool brokeTheApp(FlutterErrorDetails details) =>
      details.library == 'widgets library' ||
      details.library == 'rendering library';

  final PatchHealth _client;

  /// How long the app runs without breaking, after its first drawn frame,
  /// before the patch is healthy.
  final Duration healthyAfter;

  final bool Function(FlutterErrorDetails details) _breaks;
  final Completer<bool> _settled = Completer<bool>();
  Timer? _timer;

  /// Completes with true when the patch was marked healthy, with false when
  /// it was dropped.
  Future<bool> get healthy => _settled.future;

  void _install() {
    final FlutterExceptionHandler? before = FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails details) {
      _frameworkError(details);
      before?.call(details);
    };
    final ErrorCallback? beforePlatform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
      unawaited(_client.reportError(error, stack));
      return beforePlatform?.call(error, stack) ?? false;
    };
    SchedulerBinding.instance.addTimingsCallback(_drawn);
  }

  void _frameworkError(FlutterErrorDetails details) {
    unawaited(_client.reportError(
      details.exception,
      details.stack,
      where: details.library,
    ));
    if (_settled.isCompleted || _client.runningPatch == null) return;
    if (!_breaks(details)) return;
    _timer?.cancel();
    _settled.complete(false);
    final String first = details.exception.toString().split('\n').first;
    unawaited(_client.fail('the app failed before it was healthy: $first'));
  }

  /// The engine reports a frame's timings after it was rasterized.
  void _drawn(List<FrameTiming> timings) {
    SchedulerBinding.instance.removeTimingsCallback(_drawn);
    if (_settled.isCompleted) return;
    _timer = Timer(healthyAfter, () {
      if (_settled.isCompleted) return;
      _settled.complete(true);
      unawaited(_client.markHealthy());
    });
  }
}
