import 'dart:convert';
import 'dart:typed_data';

/// What a native crash's tombstone says of the thread that crashed: the
/// signal, and its backtrace in the lines Android prints one
/// (`#00 pc 0000000000123456  libapp.so (BuildId: ...)`).
///
/// Reads the protobuf ApplicationExitInfo gives
/// (system/core/debuggerd/proto/tombstone.proto), only the fields named
/// here. Null when [bytes] is not one.
({String signal, String trace})? readTombstone(Uint8List bytes) {
  try {
    int? tid;
    String signal = '';
    String abort = '';
    final threads = <int, Uint8List>{};
    for (final f in _fields(bytes)) {
      switch (f.number) {
        case 6: // tid
          tid = f.value;
        case 10: // signal_info
          signal = _signal(f.bytes!);
        case 14: // abort_message
          abort = utf8.decode(f.bytes!, allowMalformed: true);
        case 16: // threads: map<uint32, Thread>
          int? key;
          Uint8List? thread;
          for (final e in _fields(f.bytes!)) {
            if (e.number == 1) key = e.value;
            if (e.number == 2) thread = e.bytes;
          }
          if (key != null && thread != null) threads[key] = thread;
      }
    }
    if (tid == null && signal.isEmpty && threads.isEmpty) return null;
    if (abort.isNotEmpty) {
      final first = abort.split('\n').first;
      signal = signal.isEmpty
          ? "abort message '$first'"
          : "$signal, abort message '$first'";
    }
    final thread =
        threads[tid] ?? (threads.isEmpty ? null : threads.values.first);
    return (
      signal: signal,
      trace: thread == null ? '' : _backtrace(thread, bytes),
    );
  } catch (_) {
    return null;
  }
}

String _signal(Uint8List bytes) {
  int number = 0, code = 0, fault = 0;
  String name = '', codeName = '';
  bool hasFault = false;
  for (final f in _fields(bytes)) {
    switch (f.number) {
      case 1:
        number = f.value;
      case 2:
        name = utf8.decode(f.bytes!, allowMalformed: true);
      case 3:
        code = f.value;
      case 4:
        codeName = utf8.decode(f.bytes!, allowMalformed: true);
      case 8:
        hasFault = f.value != 0;
      case 9:
        fault = f.value;
    }
  }
  final sb = StringBuffer('signal $number');
  if (name.isNotEmpty) sb.write(' ($name)');
  sb.write(', code $code');
  if (codeName.isNotEmpty) sb.write(' ($codeName)');
  if (hasFault) sb.write(', fault addr 0x${fault.toRadixString(16)}');
  return sb.toString();
}

String _backtrace(Uint8List thread, Uint8List tombstone) {
  // 32 bit processes print 8 digits, as debuggerd does.
  var arch = 1;
  for (final f in _fields(tombstone)) {
    if (f.number == 1) arch = f.value; // ARM32 0, ARM64 1, X86 2, X86_64 3
  }
  final digits = arch == 0 || arch == 2 ? 8 : 16;
  final lines = <String>[];
  for (final f in _fields(thread)) {
    if (f.number != 4) continue; // current_backtrace
    int relPc = 0, offset = 0, functionOffset = 0;
    String function = '', file = '', buildId = '';
    for (final g in _fields(f.bytes!)) {
      switch (g.number) {
        case 1:
          relPc = g.value;
        case 4:
          function = utf8.decode(g.bytes!, allowMalformed: true);
        case 5:
          functionOffset = g.value;
        case 6:
          file = utf8.decode(g.bytes!, allowMalformed: true);
        case 7:
          offset = g.value;
        case 8:
          buildId = utf8.decode(g.bytes!, allowMalformed: true);
      }
    }
    // The install path names nothing the BuildId does not, and is long.
    final name = file.isEmpty
        ? '<unknown>'
        : file.substring(file.lastIndexOf('/') + 1);
    final sb = StringBuffer(
      '#${lines.length.toString().padLeft(2, '0')} pc '
      '${relPc.toRadixString(16).padLeft(digits, '0')}  $name',
    );
    if (offset != 0) sb.write(' (offset 0x${offset.toRadixString(16)})');
    if (function.isNotEmpty) sb.write(' ($function+$functionOffset)');
    if (buildId.isNotEmpty) sb.write(' (BuildId: $buildId)');
    lines.add(sb.toString());
  }
  return lines.join('\n');
}

/// A field of a protobuf message: a varint or fixed number in [value], or
/// the bytes of a length delimited one.
class _Field {
  _Field(this.number, this.value, this.bytes);
  final int number;
  final int value;
  final Uint8List? bytes;
}

Iterable<_Field> _fields(Uint8List b) sync* {
  var i = 0;
  int varint() {
    var result = 0, shift = 0;
    while (true) {
      if (i >= b.length) throw const FormatException('truncated');
      final byte = b[i++];
      if (shift < 64) result |= (byte & 0x7f) << shift;
      if (byte & 0x80 == 0) return result;
      shift += 7;
      if (shift > 70) throw const FormatException('varint');
    }
  }

  while (i < b.length) {
    final key = varint();
    final number = key >>> 3;
    switch (key & 7) {
      case 0:
        yield _Field(number, varint(), null);
      case 1:
        if (i + 8 > b.length) throw const FormatException('truncated');
        final v = ByteData.sublistView(b, i, i + 8).getUint64(0, Endian.little);
        i += 8;
        yield _Field(number, v, null);
      case 2:
        final n = varint();
        if (n < 0 || i + n > b.length) throw const FormatException('truncated');
        final bytes = Uint8List.sublistView(b, i, i + n);
        i += n;
        yield _Field(number, 0, bytes);
      case 5:
        if (i + 4 > b.length) throw const FormatException('truncated');
        final v = ByteData.sublistView(b, i, i + 4).getUint32(0, Endian.little);
        i += 4;
        yield _Field(number, v, null);
      default:
        throw const FormatException('wire type');
    }
  }
}
