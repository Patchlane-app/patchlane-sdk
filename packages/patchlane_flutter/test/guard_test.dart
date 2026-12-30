import 'dart:ui' show FrameTiming, PlatformDispatcher;

import 'package:patchlane_flutter/src/guard.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeClient implements PatchHealth {
  FakeClient(this.runningPatch);

  @override
  int? runningPatch;

  int healthy = 0;
  final List<String> failed = [];
  final List<String> errors = [];

  @override
  Future<void> markHealthy() async => healthy++;

  @override
  Future<void> fail(String reason) async {
    failed.add(reason);
    runningPatch = null;
  }

  @override
  Future<void> reportError(Object error, StackTrace? stack,
      {String? where}) async {
    errors.add('patch $runningPatch: $error ($where)');
  }
}

class Broken extends StatelessWidget {
  const Broken({super.key});

  @override
  Widget build(BuildContext context) => throw StateError('boom');
}

/// What the engine sends once a frame was rasterized.
void frameDrawn(WidgetTester tester) {
  tester.binding.platformDispatcher.onReportTimings!(<FrameTiming>[
    FrameTiming(
      vsyncStart: 0,
      buildStart: 0,
      buildFinish: 1,
      rasterStart: 1,
      rasterFinish: 2,
      rasterFinishWallTime: 2,
    ),
  ]);
}

/// Runs [body] with a guard for [client], and puts back the handlers the
/// guard replaced.
Future<void> guarded(
  FakeClient client,
  Future<void> Function(CodepushGuard guard) body, {
  bool Function(FlutterErrorDetails details)? breaks,
}) async {
  final onError = FlutterError.onError;
  final onPlatformError = PlatformDispatcher.instance.onError;
  try {
    await body(CodepushGuard.install(client, breaks: breaks));
  } finally {
    FlutterError.onError = onError;
    PlatformDispatcher.instance.onError = onPlatformError;
  }
}

void main() {
  testWidgets('healthy after a drawn frame and the wait', (tester) async {
    final client = FakeClient(3);
    await guarded(client, (guard) async {
      await tester.pumpWidget(const SizedBox());
      // Built, not drawn: nothing yet, however long it takes.
      await tester.pump(const Duration(seconds: 10));
      expect(client.healthy, 0);
      frameDrawn(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(client.healthy, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(client.healthy, 1);
      expect(await guard.healthy, isTrue);
      expect(client.failed, isEmpty);
    });
  });

  testWidgets('a build that throws drops the patch', (tester) async {
    final client = FakeClient(3);
    await guarded(client, (guard) async {
      await tester.pumpWidget(const Broken());
      // The handler set before the guard still gets the error.
      expect(tester.takeException(), isStateError);
      expect(client.failed, [
        'the app failed before it was healthy: Bad state: boom',
      ]);
      expect(client.errors, ['patch 3: Bad state: boom (widgets library)']);
      expect(await guard.healthy, isFalse);
      // A frame drawn afterwards does not make it healthy.
      frameDrawn(tester);
      await tester.pump(const Duration(seconds: 3));
      expect(client.healthy, 0);
    });
  });

  testWidgets('without a patch errors are only reported', (tester) async {
    final client = FakeClient(null);
    await guarded(client, (guard) async {
      await tester.pumpWidget(const Broken());
      expect(tester.takeException(), isStateError);
      expect(client.failed, isEmpty);
      expect(client.errors, ['patch null: Bad state: boom (widgets library)']);
      frameDrawn(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(client.healthy, 1);
    });
  });

  testWidgets('an error after health, or one that breaks nothing, keeps the patch',
      (tester) async {
    final client = FakeClient(3);
    await guarded(client, (guard) async {
      FlutterError.onError!(FlutterErrorDetails(
        exception: StateError('image'),
        library: 'image resource service',
      ));
      expect(tester.takeException(), isStateError);
      expect(client.failed, isEmpty);
      frameDrawn(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(client.healthy, 1);
      await tester.pumpWidget(const Broken());
      expect(tester.takeException(), isStateError);
      expect(client.failed, isEmpty);
      expect(client.errors.length, 2);
    });
  });

  testWidgets('breaks decides what drops the patch', (tester) async {
    final client = FakeClient(3);
    await guarded(client, (guard) async {
      await tester.pumpWidget(const Broken());
      expect(tester.takeException(), isStateError);
      expect(client.failed, isEmpty);
    }, breaks: (details) => false);
  });

  testWidgets('errors of the platform dispatcher are reported', (tester) async {
    final client = FakeClient(3);
    await guarded(client, (guard) async {
      final handled = PlatformDispatcher.instance.onError!(
        StateError('async'),
        StackTrace.current,
      );
      expect(handled, isFalse);
      expect(client.errors, ['patch 3: Bad state: async (null)']);
      expect(client.failed, isEmpty);
    });
  });
}
