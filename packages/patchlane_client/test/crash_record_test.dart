import 'package:patchlane_client/src/crash_record.dart';
import 'package:test/test.dart';

void main() {
  // An abort from compiled Dart code, through the engine.
  const record = '''
arch arm64
code 104e9c000 _kDartVmSnapshotInstructions
code 104ea4000 _kDartIsolateSnapshotInstructions
patch 0
patch 7
signal 6 0 0
pc 1c3a5e1a8 71a8 0f2a11e7b1c93a6e8a2d5c4b3f1e0d9c libsystem_kernel.dylib
pc 1c3b0f2b4 62b4 aa2a11e7b1c93a6e8a2d5c4b3f1e0d9c libsystem_pthread.dylib
pc 105a1b2c0 5a12c0 bb2a11e7b1c93a6e8a2d5c4b3f1e0d9c Flutter
pc 104f2b3c8 933c8 ef456623197c281fccf9b9f4f833e418 App
pc 104ea0010 8010 ef456623197c281fccf9b9f4f833e418 App
pc 104e9b000 3000 ef456623197c281fccf9b9f4f833e418 App
pc 16fdff000
''';

  test('a record as the lines patchlane symbolize reads', () {
    final crash = readCrashRecord(record)!;
    expect(crash.reason, 'native crash: signal 6 (SIGABRT), code 0');
    expect(crash.patch, 7);
    expect(crash.trace.split('\n'), [
      'os: ios arch: arm64',
      "build_id: 'ef456623197c281fccf9b9f4f833e418'",
      // Where the signal came: the address itself.
      '#00 pc 00000000000071a8  libsystem_kernel.dylib '
          '(BuildId: 0f2a11e7b1c93a6e8a2d5c4b3f1e0d9c)',
      // Callers: the call, one before where they go on.
      '#01 pc 00000000000062b3  libsystem_pthread.dylib '
          '(BuildId: aa2a11e7b1c93a6e8a2d5c4b3f1e0d9c)',
      '#02 pc 00000000005a12bf  Flutter '
          '(BuildId: bb2a11e7b1c93a6e8a2d5c4b3f1e0d9c)',
      '#03 abs 0000000104f2b3c7 _kDartIsolateSnapshotInstructions+0x873c7',
      '#04 abs 0000000104ea000f _kDartVmSnapshotInstructions+0x400f',
      // In the app's image, below its code: no Dart function.
      '#05 pc 0000000000002fff  App '
          '(BuildId: ef456623197c281fccf9b9f4f833e418)',
      '#06 pc 000000016fdfefff  <unknown>',
    ]);
  });

  test('a fault names what it touched', () {
    final crash = readCrashRecord(
      'arch arm64\ncode 2000 _kDartSnapshotText\nsignal 11 2 10\npc 2004 4 ab App\n',
    )!;
    expect(
      crash.reason,
      'native crash: signal 11 (SIGSEGV), code 2, fault addr 0x10',
    );
    expect(crash.patch, isNull);
    expect(
      crash.trace,
      contains('#00 abs 0000000000002004 _kDartSnapshotText+0x4'),
    );
  });

  test('a patch named after the signal is of no account', () {
    // The client of a later process cannot write here, and a line cut short
    // by the end of the process is no number.
    final crash = readCrashRecord(
      'code 1 s\npatch 3\nsignal 6 0 0\npatch 9\npc 5\n',
    )!;
    expect(crash.patch, 3);
  });

  test('a frame in an image whose name has a space', () {
    final crash = readCrashRecord(
      'code 1000 s\nsignal 5 1 0\npc 9004 4 ab My App\n',
    )!;
    expect(
      crash.trace,
      endsWith('#00 pc 0000000000000004  My App (BuildId: ab)'),
    );
  });

  test('no signal, no record', () {
    expect(readCrashRecord('arch arm64\ncode 1000 s\npatch 3\n'), isNull);
    expect(readCrashRecord(''), isNull);
    expect(readCrashRecord('signal x 0 0\n'), isNull);
  });
}
