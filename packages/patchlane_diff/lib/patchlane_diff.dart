/// Binary diffs for native patches: the patched AOT library is sent as the
/// difference to the release's library, which every device already has.
///
/// The method is bsdiff (Colin Percival, 2003): find long approximate matches
/// between the old and the new file with a suffix array, and store for each
/// match the bytewise difference (mostly zeros and small address deltas,
/// which compress well), the bytes with no match, and where to read next.
///
/// A second format has the device work out the numbers that only moved
/// (calls, pool indexes, object numbers) instead of storing them, a third
/// packs what is left with LZMA in place of deflate, and a fourth works out
/// the numbers in ARM code as in arm64's: see src/second_format.dart and
/// src/lzma.dart. [applyDiff] applies all four.
///
/// The first format (all integers little endian):
///
/// ```
/// magic        "PTLDIF1\0"
/// old length   u32, old crc32 u32
/// new length   u32, new crc32 u32
/// control      u32 length + gzip of (add i64, copy i64, seek i64) triples
/// diff         u32 length + gzip of the added differences
/// extra        u32 length + gzip of the copied bytes
/// ```
library;

import 'dart:io' show gzip;
import 'dart:typed_data';

import 'src/second_format.dart';

export 'src/sha256.dart' show sha256, sha256Hex;

export 'src/lzma.dart'
    show
        isPackedFile,
        maxUnpacked,
        packedMagic,
        unpackBlock,
        unpackFile,
        unpackLzma;

const _magic = [0x50, 0x54, 0x4c, 0x44, 0x49, 0x46, 0x31, 0x00];

/// The formats of diff [applyDiff] applies. A release names the last one in
/// its manifest, so that it is sent no diff it cannot apply.
const diffFormats = [1, 2, 3, 4];

/// Lengths and checksums of the files a diff connects.
class DiffInfo {
  const DiffInfo(this.oldLength, this.oldCrc, this.newLength, this.newCrc,
      [this.format = 1]);

  /// Which of [diffFormats] the diff is in.
  final int format;
  final int oldLength;
  final int oldCrc;
  final int newLength;
  final int newCrc;
}

/// Reads the header of [diff]. Throws a [FormatException] when it is none.
DiffInfo readDiffInfo(Uint8List diff) {
  if (diff.length < 24) throw const FormatException('diff too short');
  // The formats differ in the digit of their magic.
  final format = diff[6] - 0x30;
  for (var i = 0; i < _magic.length; i++) {
    if (i != 6 && diff[i] != _magic[i] || !diffFormats.contains(format)) {
      throw const FormatException('not a diff');
    }
  }
  final d = ByteData.sublistView(diff);
  return DiffInfo(
    d.getUint32(8, Endian.little),
    d.getUint32(12, Endian.little),
    d.getUint32(16, Endian.little),
    d.getUint32(20, Endian.little),
    format,
  );
}

/// Rebuilds the new file from [old] and [diff]. Throws a [FormatException]
/// when [old] is not the file the diff was made from or the result does not
/// match. [numbers] is the list of the old file's numbers, for a diff of
/// the second format or a later one that was made without it.
Uint8List applyDiff(Uint8List old, Uint8List diff, {Uint8List? numbers}) {
  final info = readDiffInfo(diff);
  if (old.length != info.oldLength || crc32(old) != info.oldCrc) {
    throw const FormatException('diff made from another file');
  }
  if (info.format >= 2) {
    final out = applySecondFormat(old, diff, info.newLength, numbers,
        format: info.format);
    if (crc32(out) != info.newCrc) {
      throw const FormatException('diff result does not match');
    }
    return out;
  }
  final d = ByteData.sublistView(diff);
  var offset = 24;
  Uint8List section() {
    final length = d.getUint32(offset, Endian.little);
    final bytes = Uint8List.sublistView(diff, offset + 4, offset + 4 + length);
    offset += 4 + length;
    return Uint8List.fromList(gzip.decode(bytes));
  }

  final control = section();
  final add = section();
  final extra = section();
  final c = ByteData.sublistView(control);
  final out = Uint8List(info.newLength);
  var oldPos = 0, newPos = 0, addPos = 0, extraPos = 0;
  for (var i = 0; i + 24 <= control.length; i += 24) {
    final addLength = c.getInt64(i, Endian.little);
    final copyLength = c.getInt64(i + 8, Endian.little);
    final seek = c.getInt64(i + 16, Endian.little);
    if (addLength < 0 ||
        copyLength < 0 ||
        newPos + addLength + copyLength > out.length ||
        oldPos < 0 ||
        oldPos + addLength > old.length ||
        addPos + addLength > add.length ||
        extraPos + copyLength > extra.length) {
      throw const FormatException('corrupt diff');
    }
    for (var k = 0; k < addLength; k++) {
      out[newPos + k] = old[oldPos + k] + add[addPos + k];
    }
    newPos += addLength;
    oldPos += addLength;
    addPos += addLength;
    out.setRange(newPos, newPos + copyLength, extra, extraPos);
    newPos += copyLength;
    extraPos += copyLength;
    oldPos += seek;
  }
  if (newPos != out.length || crc32(out) != info.newCrc) {
    throw const FormatException('diff result does not match');
  }
  return out;
}

final _crcTable = () {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    table[n] = c;
  }
  return table;
}();

/// CRC-32 (the zip and gzip checksum) of [data].
int crc32(Uint8List data, [int start = 0, int? end]) {
  var c = 0xFFFFFFFF;
  final stop = end ?? data.length;
  for (var i = start; i < stop; i++) {
    c = _crcTable[(c ^ data[i]) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}
