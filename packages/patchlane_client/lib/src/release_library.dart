import 'dart:io';
import 'dart:typed_data';

import 'package:patchlane_diff/patchlane_diff.dart' show crc32;

/// The release's own AOT library (`libapp.so`) as installed on this Android
/// device, found by its length and CRC-32 (the base a native patch's diff was
/// made from), or null.
///
/// Android maps the installed APKs (and an extracted `libapp.so`, if the app
/// extracts native libraries) into the process. Usually the library is stored
/// uncompressed in the base APK or, from an app bundle, in the APK split for
/// the device's ABI: it is read from there, without unpacking anything.
Uint8List? findReleaseLibrary(int length, int crc) {
  final Set<String> candidates;
  try {
    candidates = {
      for (final line in File('/proc/self/maps').readAsLinesSync())
        if (line.endsWith('.apk') || line.endsWith('/libapp.so'))
          line.substring(line.indexOf('/')),
    };
  } on FileSystemException {
    return null;
  }
  for (final path in candidates) {
    try {
      if (path.endsWith('/libapp.so')) {
        final bytes = File(path).readAsBytesSync();
        if (bytes.length == length && crc32(bytes) == crc) return bytes;
        continue;
      }
      final found = _storedZipEntry(path, length, crc);
      if (found != null) return found;
    } on Object {
      continue;
    }
  }
  return null;
}

/// An entry of the zip file at [path] stored without compression whose name
/// ends in `/libapp.so` and whose length and CRC-32 match.
Uint8List? _storedZipEntry(String path, int length, int crc) {
  final file = File(path).openSync();
  try {
    final size = file.lengthSync();
    // End of central directory: in the last 64 KiB + 22 bytes.
    final tailLength = size < 65557 ? size : 65557;
    file.setPositionSync(size - tailLength);
    final tail = file.readSync(tailLength);
    final t = ByteData.sublistView(tail);
    var eocd = -1;
    for (var i = tail.length - 22; i >= 0; i--) {
      if (t.getUint32(i, Endian.little) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) return null;
    final entries = t.getUint16(eocd + 10, Endian.little);
    final dirSize = t.getUint32(eocd + 12, Endian.little);
    final dirOffset = t.getUint32(eocd + 16, Endian.little);
    file.setPositionSync(dirOffset);
    final dir = file.readSync(dirSize);
    final d = ByteData.sublistView(dir);
    var p = 0;
    for (var e = 0; e < entries && p + 46 <= dir.length; e++) {
      if (d.getUint32(p, Endian.little) != 0x02014b50) return null;
      final method = d.getUint16(p + 10, Endian.little);
      final entryCrc = d.getUint32(p + 16, Endian.little);
      final stored = d.getUint32(p + 20, Endian.little);
      final nameLength = d.getUint16(p + 28, Endian.little);
      final extraLength = d.getUint16(p + 30, Endian.little);
      final commentLength = d.getUint16(p + 32, Endian.little);
      final local = d.getUint32(p + 42, Endian.little);
      final name = String.fromCharCodes(dir, p + 46, p + 46 + nameLength);
      p += 46 + nameLength + extraLength + commentLength;
      if (method != 0 ||
          stored != length ||
          entryCrc != crc ||
          !name.endsWith('/libapp.so')) {
        continue;
      }
      file.setPositionSync(local);
      final header = ByteData.sublistView(file.readSync(30));
      if (header.getUint32(0, Endian.little) != 0x04034b50) return null;
      file.setPositionSync(local +
          30 +
          header.getUint16(26, Endian.little) +
          header.getUint16(28, Endian.little));
      final bytes = file.readSync(length);
      if (bytes.length == length && crc32(bytes) == crc) return bytes;
    }
    return null;
  } finally {
    file.closeSync();
  }
}
