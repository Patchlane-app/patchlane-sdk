/// What the engine recorded of a signal that ended a process: iOS, where
/// the platform keeps no record of an app's exits the app can read (the
/// engine's runtime/codepush_crash.h, patch 0008).
library;

import 'dart:convert';

/// A process a signal ended.
class CrashRecord {
  const CrashRecord(this.reason, this.trace, this.patch);

  /// "native crash: signal 11 (SIGSEGV), code 2, fault addr 0x10".
  final String reason;

  /// The frames of the thread the signal came to, innermost first, in the
  /// lines `patchlane symbolize` reads: one of the app's compiled Dart code as the
  /// VM prints one of a stack trace without names ("#04 abs 0000000104f2b3c7
  /// _kDartSnapshotText+0x873c7", under "build_id:"), one of other code as Android prints one of a native backtrace ("#01 pc
  /// 00000000005a1b2b  Flutter (BuildId: ...)").
  final String trace;

  /// The patch the process ran, null when it ran none or ended before
  /// package:patchlane_client said which.
  final int? patch;
}

const _signals = {
  4: 'SIGILL',
  5: 'SIGTRAP',
  6: 'SIGABRT',
  8: 'SIGFPE',
  10: 'SIGBUS',
  11: 'SIGSEGV',
};

/// Reads a record; null when [text] is not one of a signal.
CrashRecord? readCrashRecord(String text) {
  var arch = '';
  int? patch;
  String? reason;
  // The instructions of the app's snapshot: where they start, and the
  // symbol the VM's stack traces name them by.
  final code = <({int start, String symbol})>[];
  // Of a frame: its address, and where in which image that is.
  final frames = <({int pc, int? offset, String uuid, String file})>[];
  for (final line in const LineSplitter().convert(text)) {
    final parts = line.split(' ');
    switch (parts[0]) {
      case 'arch' when parts.length == 2:
        arch = parts[1];
      case 'code' when parts.length == 3:
        final start = int.tryParse(parts[1], radix: 16);
        if (start != null) code.add((start: start, symbol: parts[2]));
      case 'patch' when parts.length == 2 && reason == null:
        final number = int.tryParse(parts[1]);
        patch = number != null && number > 0 ? number : null;
      case 'signal' when parts.length == 4 && reason == null:
        final number = int.tryParse(parts[1]);
        if (number == null) continue;
        final name = _signals[number];
        reason =
            'native crash: signal $number'
            '${name == null ? '' : ' ($name)'}, code ${parts[2]}';
        // What a fault says it touched; of an abort the field means nothing.
        if (number == 10 || number == 11) {
          reason = '$reason, fault addr 0x${parts[3]}';
        }
      case 'pc' when reason != null && parts.length >= 2:
        final pc = int.tryParse(parts[1], radix: 16);
        if (pc == null) continue;
        final offset = parts.length >= 5
            ? int.tryParse(parts[2], radix: 16)
            : null;
        frames.add((
          pc: pc,
          offset: offset,
          uuid: offset == null ? '' : parts[3],
          file: offset == null ? '' : parts.sublist(4).join(' '),
        ));
    }
  }
  if (reason == null) return null;

  String wide(int value) => value.toRadixString(16).padLeft(16, '0');
  final lines = <String>[];
  String? buildId;
  for (var i = 0; i < frames.length; i++) {
    final frame = frames[i];
    // A caller's address is where it goes on after the call: the call is
    // just before, and that is what a trace names (as the VM's own do).
    final pc = i == 0 ? frame.pc : frame.pc - 1;
    final number = '#${i.toString().padLeft(2, '0')}';
    final offset = frame.offset;
    if (offset == null) {
      lines.add('$number pc ${wide(pc)}  <unknown>');
      continue;
    }
    // The snapshot's instructions the address is in: those that start
    // closest below it, when they are of the frame's image.
    final base = frame.pc - offset;
    String? symbol;
    var start = 0;
    for (final c in code) {
      if (c.start <= frame.pc && c.start >= base && c.start >= start) {
        symbol = c.symbol;
        start = c.start;
      }
    }
    if (symbol != null) {
      buildId ??= frame.uuid;
      lines.add(
        '$number abs ${wide(pc)} '
        '$symbol+0x${(pc - start).toRadixString(16)}',
      );
    } else {
      lines.add(
        '$number pc ${wide(pc - base)}  ${frame.file} '
        '(BuildId: ${frame.uuid})',
      );
    }
  }
  final trace = [
    if (lines.isNotEmpty) 'os: ios arch: ${arch.isEmpty ? 'arm64' : arch}',
    if (buildId != null) "build_id: '$buildId'",
    ...lines,
  ].join('\n');
  return CrashRecord(reason, trace, patch);
}
