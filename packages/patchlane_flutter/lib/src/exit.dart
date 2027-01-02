import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'tombstone.dart';

const MethodChannel _channel = MethodChannel('dev.patchlane/patchlane_flutter');

/// How a process ended: [reason] in one line ("native crash: signal 11
/// (SIGSEGV), ..."), the backtrace of the thread that crashed in the lines
/// Android prints one, or empty, and whether the app broke ([crashed]: it
/// crashed or stopped answering) and was not closed by the user or the
/// system.
typedef ProcessExit = ({String reason, String trace, bool crashed});

/// How a process of the app ended, as the platform recorded it: process
/// [pid], or the newest record without one. Android 11 and later, with the
/// backtrace of a native crash from Android 12. Null elsewhere, and when
/// the platform kept no record.
Future<ProcessExit?> lastExit({int? pid}) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
  try {
    final answer = await _channel.invokeMapMethod<String, Object?>(
        'lastExit', {if (pid != null) 'pid': pid});
    return answer == null ? null : exitFrom(answer);
  } catch (_) {
    // An app that did not register the plugin, or a platform error.
    return null;
  }
}

// ApplicationExitInfo's reasons.
const Map<int, String> _reasons = {
  1: 'the app exited by itself',
  2: 'killed',
  3: 'killed for low memory',
  4: 'crash',
  5: 'native crash',
  6: 'not responding',
  10: 'closed by the user',
  13: 'killed by the system',
};

/// The platform's answer as a [ProcessExit].
@visibleForTesting
ProcessExit exitFrom(Map<String, Object?> answer) {
  final reason = answer['reason'];
  var text = _reasons[reason] ?? 'reason $reason';
  var trace = '';
  final tombstone = answer['tombstone'];
  final read = tombstone is Uint8List ? readTombstone(tombstone) : null;
  if (read != null) {
    if (read.signal.isNotEmpty) text = '$text: ${read.signal}';
    trace = read.trace;
  } else {
    // Without a tombstone: the signal or exit status, and the system's words.
    final status = answer['status'];
    if (status is int && status != 0) {
      text = switch (reason) {
        1 => '$text with status $status',
        2 || 5 => '$text: signal $status',
        _ => '$text, status $status',
      };
    }
    final description = answer['description'];
    if (description is String) {
      // "crash" of a native crash says nothing more.
      final words = description.trim();
      if (words.isNotEmpty && !text.contains(words)) text = '$text ($words)';
    }
  }
  // A crash, a native crash, not responding.
  return (reason: text, trace: trace, crashed: const {4, 5, 6}.contains(reason));
}
