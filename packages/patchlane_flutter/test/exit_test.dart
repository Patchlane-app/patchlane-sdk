import 'dart:convert';
import 'dart:typed_data';

import 'package:patchlane_flutter/src/exit.dart';
import 'package:patchlane_flutter/src/tombstone.dart';
import 'package:flutter_test/flutter_test.dart';

// A protobuf writer for the test's own tombstones.
class _Message {
  final BytesBuilder _out = BytesBuilder();

  void _varint(int v) {
    var u = v;
    while (true) {
      final byte = u & 0x7f;
      u = u >>> 7;
      if (u == 0) {
        _out.addByte(byte);
        return;
      }
      _out.addByte(byte | 0x80);
    }
  }

  void number(int field, int v) {
    _varint(field << 3);
    _varint(v);
  }

  void bytes(int field, List<int> v) {
    _varint(field << 3 | 2);
    _varint(v.length);
    _out.add(v);
  }

  void text(int field, String v) => bytes(field, utf8.encode(v));
  void message(int field, _Message v) => bytes(field, v.done());
  Uint8List done() => _out.toBytes();
}

_Message _frame(
  int relPc,
  String file, {
  int offset = 0,
  String function = '',
  int functionOffset = 0,
  String buildId = '',
}) {
  final f = _Message()
    ..number(1, relPc)
    ..number(2, 0x7000000000 + relPc)
    ..number(3, 0x7ffffff000);
  if (function.isNotEmpty) {
    f
      ..text(4, function)
      ..number(5, functionOffset);
  }
  f.text(6, file);
  if (offset != 0) f.number(7, offset);
  if (buildId.isNotEmpty) f.text(8, buildId);
  return f;
}

Uint8List _tombstone({int arch = 1, String abort = ''}) {
  final crashed = _Message()
    ..number(1, 4321)
    ..text(2, '1.ui')
    ..message(
      4,
      _frame(
        0x1a2b3c,
        '/data/app/~~x==/dev.app-y==/base.apk!libapp.so',
        offset: 0x1d4000,
        buildId: '31a4f8f55108e4522038dac10130cd3c',
      ),
    )
    ..message(
      4,
      _frame(
        0x712345,
        '/data/app/~~x==/dev.app-y==/lib/arm64/libflutter.so',
        buildId: 'aabbcc',
      ),
    )
    ..message(
      4,
      _frame(
        0x52a54,
        '/apex/com.android.runtime/lib64/bionic/libc.so',
        function: 'abort',
        functionOffset: 164,
        buildId: '7b0f',
      ),
    );
  final other = _Message()
    ..number(1, 4300)
    ..text(2, 'main')
    ..message(4, _frame(0x99, '/system/lib64/libandroid.so'));
  final t = _Message()
    ..number(1, arch)
    ..text(2, 'fingerprint')
    ..number(5, 4300)
    ..number(6, 4321)
    ..message(
      10,
      _Message()
        ..number(1, 11)
        ..text(2, 'SIGSEGV')
        ..number(3, 1)
        ..text(4, 'SEGV_MAPERR')
        ..number(8, 1)
        ..number(9, 8),
    );
  if (abort.isNotEmpty) t.text(14, abort);
  t
    ..message(
      16,
      _Message()
        ..number(1, 4300)
        ..message(2, other),
    )
    ..message(
      16,
      _Message()
        ..number(1, 4321)
        ..message(2, crashed),
    )
    ..message(17, _Message()..number(1, 0x7000000000));
  return t.done();
}

void main() {
  test('the crashed thread of a tombstone, in the lines Android prints', () {
    final read = readTombstone(_tombstone())!;
    expect(
      read.signal,
      'signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x8',
    );
    expect(read.trace.split('\n'), [
      '#00 pc 00000000001a2b3c  base.apk!libapp.so (offset 0x1d4000) '
          '(BuildId: 31a4f8f55108e4522038dac10130cd3c)',
      '#01 pc 0000000000712345  libflutter.so (BuildId: aabbcc)',
      '#02 pc 0000000000052a54  libc.so (abort+164) (BuildId: 7b0f)',
    ]);
  });

  test('a 32 bit process prints 8 digits, an abort its message', () {
    final read = readTombstone(
      _tombstone(arch: 0, abort: 'hit null error\nmore'),
    )!;
    expect(read.signal, endsWith("abort message 'hit null error'"));
    expect(
      read.trace.split('\n').first,
      startsWith('#00 pc 001a2b3c  base.apk!libapp.so'),
    );
  });

  test('bytes that are no tombstone', () {
    expect(readTombstone(Uint8List.fromList([0xff, 0xff, 0xff])), isNull);
    expect(readTombstone(Uint8List(0)), isNull);
    expect(
      readTombstone(Uint8List.fromList(utf8.encode('not a protobuf at all'))),
      isNull,
    );
  });

  test('a native crash with its tombstone', () {
    final exit = exitFrom({
      'reason': 5,
      'status': 11,
      'description': 'crash',
      'tombstone': _tombstone(),
    });
    expect(
      exit.reason,
      'native crash: signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x8',
    );
    expect(exit.trace, contains('#00 pc 00000000001a2b3c'));
  });

  test('an exit without a tombstone says what the system recorded', () {
    expect(
      exitFrom({'reason': 5, 'status': 6, 'description': ''}).reason,
      'native crash: signal 6',
    );
    expect(
      exitFrom({'reason': 5, 'status': 11, 'description': 'crash'}).reason,
      'native crash: signal 11',
    );
    expect(
      exitFrom({'reason': 5, 'status': 0, 'description': 'crash'}).reason,
      'native crash',
    );
    expect(
      exitFrom({'reason': 2, 'status': 9, 'description': null}).reason,
      'killed: signal 9',
    );
    expect(
      exitFrom({'reason': 4, 'status': 0, 'description': 'crash'}).reason,
      'crash',
    );
    expect(
      exitFrom({'reason': 1, 'status': 1}).reason,
      'the app exited by itself with status 1',
    );
    expect(
      exitFrom({
        'reason': 6,
        'status': 0,
        'description': 'Input dispatching timed out',
      }).reason,
      'not responding (Input dispatching timed out)',
    );
    expect(exitFrom({'reason': 99, 'status': 0}).reason, 'reason 99');
    expect(exitFrom({'reason': 10, 'status': 0}).trace, '');
  });
}
