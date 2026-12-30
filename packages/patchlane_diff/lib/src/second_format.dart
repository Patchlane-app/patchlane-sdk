/// The second format of a native patch's diff, and the later ones, applied.
///
/// A recompiled AOT library differs from the release's mostly in numbers
/// that only moved: a call's distance to a function that is 112 bytes
/// further on, the index of a constant behind a new one, the number of an
/// object after an added string. The first format stores every one of them.
/// This one has the device work them out from the release's library, and
/// stores what is left:
///
///  * a branch (B and BL of arm64, and from the fourth format on of ARM) is
///    aimed where the diff itself says its target went;
///  * the address of a function in the instructions table, and the index of
///    a function's code (in the snapshot's clusters and its dispatch table)
///    likewise follow the diff's own moves;
///  * a load from the object pool, the offset of a function's stack maps and
///    the offsets in them are moved by a small table the diff carries (from
///    this value on, add that much);
///  * a reference to an object, in the snapshot's clusters, is renumbered by
///    such a table too.
///
/// Where the numbers are is never guessed. Those in the clusters the
/// compiler lists and the diff passes the list on; the others are where the
/// file's own structure puts them. Whatever is worked out wrong is corrected
/// by the differences stored, and the caller checks the result against its
/// checksum.
///
/// Format (integers little endian; "n" is a LEB128 number, "z" a zigzag
/// one):
///
/// ```
/// magic        "PTLDIF2\0"
/// old length   u32, old crc32 u32
/// new length   u32, new crc32 u32
/// five sections, each u32 length + raw deflate of:
///   moves      n count, then for each: n add, n copy, z seek
///   tables     byte flags, then what the flags name (see _Plan)
///   numbers    n count, n runs, for each run: n kind, n how many; then
///              for each number: n bytes since the end of the one before
///              (the first: since the place the tables name). Empty when
///              the tables say the list is kept apart.
///   differences n count, then for each: n zero bytes skipped, byte added
///   new bytes  the copied bytes
/// ```
///
/// The third format, "PTLDIF3\0", is the second with the sections, and the
/// list kept apart, packed as blocks (lzma.dart) in place of deflate.
///
/// The fourth format, "PTLDIF4\0", is the third in which the tables may say
/// that the machine code is ARM (32 bit): its branches and its loads from the
/// object pool are then worked out as those of arm64 are.
///
/// patchlane makes these diffs, and this file
/// follows that one function by function.
library;

import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

import 'lzma.dart';

const _bad = FormatException('corrupt diff');

/// Rebuilds the new file of [newLength] bytes from [old] and [diff], whose
/// header the caller has read: [format] is 2 to 4. [list] is the old file's
/// numbers for a diff made without them. The result is not checked here.
Uint8List applySecondFormat(
    Uint8List old, Uint8List diff, int newLength, Uint8List? list,
    {int format = 2}) {
  // Nothing a diff unpacks to is larger than the files it connects.
  final limit = old.length + newLength + (1 << 16);
  Uint8List unpack(Uint8List packed) {
    if (format < 3) return _inflate(packed, limit);
    try {
      return unpackBlock(packed, limit);
    } on FormatException {
      throw _bad;
    }
  }

  final d = ByteData.sublistView(diff);
  final sections = <Uint8List>[];
  var offset = 24;
  for (var i = 0; i < 5; i++) {
    if (offset + 4 > diff.length) throw _bad;
    final length = d.getUint32(offset, Endian.little);
    if (offset + 4 + length > diff.length) throw _bad;
    sections.add(
        unpack(Uint8List.sublistView(diff, offset + 4, offset + 4 + length)));
    offset += 4 + length;
  }
  if (offset != diff.length) throw _bad;
  final plan = _Plan.decode(sections[1], format);
  if (plan.textHi > old.length || plan.tableHi > old.length) throw _bad;
  var listed = sections[2];
  if (plan.apart) {
    if (list == null) {
      throw const FormatException(
          "diff needs the list of the old file's numbers");
    }
    if (listed.isNotEmpty) throw _bad;
    listed = unpack(list);
  }

  // The moves: what is the old file's, and what is new.
  final out = Uint8List(newLength);
  final moves = _Reader(sections[0]);
  final extra = sections[4];
  final count = moves.n();
  if (moves.bad || count > sections[0].length) throw _bad;
  final regions = _Regions(count);
  var oldAt = 0, newAt = 0, extraAt = 0;
  for (var i = 0; i < count; i++) {
    final add = moves.n(), copied = moves.n(), seek = moves.z();
    if (moves.bad ||
        oldAt < 0 ||
        oldAt + add > old.length ||
        newAt + add + copied > out.length ||
        copied > extra.length - extraAt) {
      throw _bad;
    }
    regions.o[i] = oldAt;
    regions.n[i] = newAt;
    regions.a[i] = add;
    out.setRange(newAt, newAt + add, old, oldAt);
    out.setRange(newAt + add, newAt + add + copied, extra, extraAt);
    extraAt += copied;
    newAt += add + copied;
    oldAt += add + seek;
  }
  if (newAt != out.length || extraAt != extra.length || !moves.done) {
    throw _bad;
  }

  // The old file's numbers: those listed, then the stack maps'.
  final numbers = _Numbers();
  final reader = _Reader(listed);
  final total = reader.n();
  var runs = reader.n();
  if (reader.bad ||
      total > listed.length ||
      runs > listed.length ||
      total > 0 && !plan.hasIds) {
    throw _bad;
  }
  final kinds = Uint8List(total);
  var filled = 0;
  for (; runs > 0; runs--) {
    final kind = reader.n(), length = reader.n();
    if (reader.bad || kind >= _listedKinds || length > total - filled) {
      throw _bad;
    }
    kinds.fillRange(filled, filled + length, kind);
    filled += length;
  }
  if (filled != total) throw _bad;
  var at = plan.where;
  for (var i = 0; i < total; i++) {
    at += reader.n();
    if (reader.bad || !_readNumber(kinds[i], old, at, old.length)) throw _bad;
    numbers.add(at, _length, _value, kinds[i]);
    at += _length;
  }
  if (!reader.done) throw _bad;
  _stackOffsets(old, plan.tableLo, plan.tableHi, numbers);
  plan.predict(old, out, regions, numbers);

  // The differences count along the regions' bytes laid end to end.
  final stored = _Reader(sections[3]);
  var next = 0, base = 0;
  at = 0;
  for (var left = stored.n(); left > 0; left--) {
    at += stored.n();
    final difference = stored.byte();
    while (next < count && at >= base + regions.a[next]) {
      base += regions.a[next];
      next++;
    }
    if (stored.bad || next == count) throw _bad;
    final to = regions.n[next] + at - base;
    out[to] = out[to] + difference;
    at++;
  }
  if (stored.bad || !stored.done) throw _bad;
  return out;
}

/// Unpacks at most [limit] bytes of raw deflate.
Uint8List _inflate(Uint8List packed, int limit) {
  final out = BytesBuilder(copy: false);
  final sink =
      ZLibDecoder(raw: true).startChunkedConversion(_Chunks(out, limit));
  try {
    sink.add(packed);
    sink.close();
  } on FormatException {
    throw _bad;
  }
  return out.takeBytes();
}

class _Chunks implements Sink<List<int>> {
  _Chunks(this.out, this.limit);
  final BytesBuilder out;
  final int limit;

  @override
  void add(List<int> chunk) {
    if (out.length + chunk.length > limit) throw _bad;
    out.add(chunk);
  }

  @override
  void close() {}
}

/// Reads a section's numbers. After a number that is not there, [bad] is
/// set and everything read is 0.
class _Reader {
  _Reader(this.b);
  final Uint8List b;
  int at = 0;
  bool bad = false;

  bool get done => at == b.length;

  int _raw(int most) {
    var value = 0;
    for (var shift = 0; shift < 35; shift += 7) {
      if (at >= b.length) break;
      final c = b[at++];
      value |= (c & 0x7f) << shift;
      if (c < 0x80) {
        if (value > most) break;
        return value;
      }
    }
    bad = true;
    return 0;
  }

  /// A number of at most 31 bits.
  int n() => _raw(0x7fffffff);

  /// A zigzag number of 32 bits.
  int z() {
    final u = _raw(0xffffffff);
    return (u & 1) != 0 ? ~(u >> 1) : u >> 1;
  }

  int byte() {
    if (at >= b.length) {
      bad = true;
      return 0;
    }
    return b[at++];
  }

  _DeltaMap deltaMap() {
    final count = n();
    if (bad || count > b.length - at) {
      bad = true;
      return _DeltaMap(0);
    }
    final m = _DeltaMap(count);
    var start = 0, delta = 0;
    for (var i = 0; i < count; i++) {
      start += n();
      delta += z();
      m.starts[i] = start;
      m.deltas[i] = delta;
    }
    return m;
  }
}

/// A function of a number that changes at few places: from `starts[i]` on,
/// `deltas[i]` is added. Below `starts[0]` nothing is.
class _DeltaMap {
  _DeltaMap(int count)
      : starts = Int64List(count),
        deltas = Int64List(count);
  final Int64List starts;
  final Int64List deltas;

  int at(int v) {
    // The last start that is not above v.
    var lo = 0, hi = starts.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (starts[mid] <= v) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo == 0 ? 0 : deltas[lo - 1];
  }
}

/// The moves: the new file's bytes `[n, n + a)` are made from the old
/// file's `[o, o + a)`. In the order of the new file.
class _Regions {
  _Regions(this.count)
      : o = Int32List(count),
        n = Int32List(count),
        a = Int32List(count);
  final int count;
  final Int32List o, n, a;
}

/// Answers where a place of the old file is in the new one.
class _RegionMap {
  _RegionMap(_Regions r) {
    final order = <int>[
      for (var i = 0; i < r.count; i++)
        if (r.a[i] > 0) i
    ];
    order.sort((i, j) {
      if (r.o[i] != r.o[j]) return r.o[i] - r.o[j];
      if (r.n[i] != r.n[j]) return r.n[i] - r.n[j];
      return r.a[i] - r.a[j];
    });
    final length = order.length;
    o = Int32List(length);
    n = Int32List(length);
    a = Int32List(length);
    reach = Int32List(length);
    for (var k = 0; k < length; k++) {
      final i = order[k];
      o[k] = r.o[i];
      n[k] = r.n[i];
      a[k] = r.a[i];
      // Which of the regions up to this one ends last. Regions overlap in
      // the old file, a few bytes of it used again inside a long stretch:
      // the long one is where the place went.
      reach[k] = k;
      if (k > 0) {
        final best = reach[k - 1];
        if (o[best] + a[best] >= o[k] + a[k]) reach[k] = best;
      }
    }
  }

  late final Int32List o, n, a, reach;

  /// Where x went, by the region that holds it, or else by the one that
  /// ends nearest before it: -1 when no region starts at or before x.
  int at(int x) {
    var lo = 0, hi = o.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (o[mid] <= x) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo == 0) return -1;
    final r = reach[lo - 1];
    return n[r] + (x - o[r]);
  }
}

// The kinds of number, each written its own way in 7 bit groups.

/// A reference to an object: the highest group first, the last one marked
/// by its top bit.
const _refNumber = 0;

/// The index of a function's code: the lowest group first, the last one
/// with 128 added.
const _codeNumber = 1;

/// A dispatch table entry that is an index of code: the lowest group first,
/// the last one, of 6 bits, with 192 added.
const _entryNumber = 2;

/// An offset in the stack maps' shared table (LEB128): the lowest group
/// first, all but the last marked by their top bit. Not listed: the
/// instructions table says where the stack maps are.
const _offsetNumber = 3;
const _listedKinds = _offsetNumber;

// What _readNumber read.
var _value = 0;
var _length = 0;

/// Reads the number of [kind] at `b[at..end)` into [_value] and [_length].
/// Only the shortest writing of a value is one.
bool _readNumber(int kind, Uint8List b, int at, int end) {
  var value = 0;
  for (var length = 0; length < 4 && at + length < end;) {
    var c = b[at + length];
    bool last;
    switch (kind) {
      case _refNumber:
        value = value << 7 | (c & 0x7f);
        last = c >= 0x80;
      case _codeNumber:
        last = c >= 0x80;
        if (last) c -= 0x80;
        value |= c << (7 * length);
      case _entryNumber:
        last = c >= 0xc0;
        if (last) {
          c -= 0xc0;
        } else if (c >= 0x80) {
          return false;
        }
        value |= c << (7 * length);
      default:
        value |= (c & 0x7f) << (7 * length);
        last = c < 0x80;
    }
    length++;
    if (last) {
      _value = value;
      _length = length;
      return _numberLength(kind, value) == length;
    }
  }
  return false;
}

/// How many bytes [value] takes as a number of [kind] (0: it cannot be
/// written).
int _numberLength(int kind, int value) {
  var bits = kind == _entryNumber ? 6 : 7;
  for (var length = 1; length <= 4; length++) {
    if (value >= 0 && value < 1 << bits) return length;
    bits += 7;
  }
  return 0;
}

/// Writes [value] in [length] bytes, which [_numberLength] gave.
void _putNumber(int kind, Uint8List b, int at, int value, int length) {
  if (kind == _refNumber) {
    for (var i = length - 1; i >= 0; i--) {
      b[at + i] = value & 0x7f;
      value >>= 7;
    }
    b[at + length - 1] |= 0x80;
    return;
  }
  for (var i = 0; i < length; i++) {
    b[at + i] = value & 0x7f;
    value >>= 7;
    if (kind == _offsetNumber && i + 1 < length) b[at + i] |= 0x80;
  }
  if (kind == _codeNumber) b[at + length - 1] += 0x80;
  if (kind == _entryNumber) b[at + length - 1] += 0xc0;
}

/// The old file's numbers that change when objects or code are added:
/// where each is, its length in bytes, its value and its kind. Ascending.
class _Numbers {
  var at = Int32List(1 << 12);
  var value = Int32List(1 << 12);
  var length = Uint8List(1 << 12);
  var kind = Uint8List(1 << 12);
  int count = 0;

  void add(int where, int bytes, int v, int k) {
    if (count == at.length) {
      at = Int32List(count * 2)..setRange(0, count, at);
      value = Int32List(count * 2)..setRange(0, count, value);
      length = Uint8List(count * 2)..setRange(0, count, length);
      kind = Uint8List(count * 2)..setRange(0, count, kind);
    }
    at[count] = where;
    value[count] = v;
    length[count] = bytes;
    kind[count] = k;
    count++;
  }

  /// The first number at or after [where].
  int from(int where) {
    var lo = 0, hi = count;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (at[mid] < where) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }
}

/// Finds the offsets into the shared table that the stack maps of a file
/// hold. The instructions table gives, for every function, where its stack
/// maps are from the table's own start, 16 bytes before the entries: a 32
/// bit header (bit 0: this is the shared table; bit 1: it is used; the
/// rest: the length) and, when the table is used, pairs of LEB128 numbers,
/// how far the code went on and the offset in the table.
void _stackOffsets(Uint8List b, int tableLo, int tableHi, _Numbers out) {
  final entries = (tableHi - tableLo) ~/ 8;
  final data = tableLo - 16;
  if (entries <= 0 || data < 0 || tableHi > b.length) return;
  final d = ByteData.sublistView(b);
  final starts = <int>[];
  for (var i = 0; i < entries; i++) {
    final offset = d.getUint32(tableLo + 8 * i + 4, Endian.little);
    if (offset >= 16 + 8 * entries) starts.add(offset);
  }
  starts.sort();
  var end = 0;
  for (var i = 0; i < starts.length; i++) {
    final at = data + starts[i];
    if (i > 0 && starts[i] == starts[i - 1] || at < end || at + 4 > b.length) {
      continue;
    }
    final header = d.getUint32(at, Endian.little);
    if (header & 3 != 2) continue;
    end = at + 4 + (header >> 2);
    if (end > b.length) end = b.length;
    for (var q = at + 4; q < end;) {
      // How far the code went on: any LEB128 number.
      while (q < end && b[q] >= 0x80) {
        q++;
      }
      q++;
      if (!_readNumber(_offsetNumber, b, q, end)) break;
      out.add(q, _length, _value, _offsetNumber);
      q += _length;
    }
  }
}

// arm64 instructions the new file's are worked out from.
const _branchMask = 0x7c000000, _branchBits = 0x14000000; // B, BL: imm26
const _poolLoadMask = 0xffc003e0, _poolLoad = 0xf9400360; // LDR Xt, [PP, #]
const _poolHighMask = 0xffc003e0, _poolHigh = 0x91400360; // ADD Xd, PP, #
const _loadMask = 0xffc00000, _loadBits = 0xf9400000; // LDR Xt, [Xn, #]
const _imm12Mask = 0x003ffc00;
const _imm26Mask = 0x03ffffff;
const _poolEntriesPerHigh = 512; // 4096 bytes of 8 byte entries
const _maxImm12 = 4096;

// ARM instructions. PP (R5) holds the pool's address tagged, so entry i is
// at _armPoolFirst + 4 * i from it. An offset of 4096 or more is split: its
// high part added to PP as an 8 bit number rotated right by twice 4 bits,
// the rest in the load.
const _armBranchMask = 0x0e000000, _armBranchBits = 0x0a000000; // B, BL
const _armImm24Mask = 0x00ffffff;
const _armAhead = 8; // a branch counts from two instructions on
const _armPoolLoadMask = 0x0fff0000, _armPoolLoad = 0x05950000; // LDR, [PP, #]
const _armPoolHighMask = 0x0fff0000, _armPoolHigh = 0x02850000; // ADD, PP, #
const _armLoadMask = 0x0ff00000, _armLoadBits = 0x05900000; // LDR Rd, [Rn, #]
const _armImm12Mask = 0x00000fff;
const _armPoolFirst = 7;

/// [x], of 32 bits, rotated left by [n] bits.
int _rotateLeft32(int x, int n) {
  n &= 31;
  return n == 0 ? x : ((x << n) | (x >> (32 - n))) & 0xffffffff;
}

const _hasIds = 1, _hasText = 2, _hasTable = 4, _listApart = 8;
const _textArm = 16; // the text is ARM code, not arm64 (the fourth format)

/// What the device needs, besides the moves, to work the new file's
/// numbers out.
class _Plan {
  _Plan._();

  bool hasIds = false;
  bool apart = false; // the list of numbers is not in the diff
  _DeltaMap ids = _DeltaMap(0); // the numbers of objects
  int base = 0; // what a dispatch table entry adds to an index of code
  int where = 0; // old file: the place the list of numbers counts from
  int textLo = 0, textHi = 0; // old file: machine code
  bool arm = false; // the machine code is ARM's, not arm64's
  _DeltaMap pool = _DeltaMap(0); // indexes of the object pool
  int tableLo = 0, tableHi = 0; // old file: the instructions table's entries
  int newTable = 0; // new file: where its entries start
  int oldCode = 0, newCode = 0; // where the code starts in each file
  _DeltaMap maps = _DeltaMap(0); // offsets of stack maps
  _DeltaMap globals = _DeltaMap(0); // offsets in their shared table

  // Set by predict.
  late ByteData _oldData, _outData;
  late _RegionMap _whereTo;

  static _Plan decode(Uint8List b, int format) {
    final r = _Reader(b);
    final p = _Plan._();
    final flags = r.byte();
    p.apart = flags & _listApart != 0;
    if (flags & _hasIds != 0) {
      p.hasIds = true;
      p.ids = r.deltaMap();
      p.base = r.n();
      p.where = r.n();
    }
    if (flags & _hasText != 0) {
      p.textLo = r.n();
      p.textHi = p.textLo + r.n();
      p.pool = r.deltaMap();
      p.arm = flags & _textArm != 0;
    }
    if (flags & _hasTable != 0) {
      p.tableLo = r.n();
      p.tableHi = p.tableLo + 8 * r.n();
      p.newTable = r.n();
      p.oldCode = r.n();
      p.newCode = r.n();
      p.maps = r.deltaMap();
      p.globals = r.deltaMap();
    }
    var known = _hasIds | _hasText | _hasTable | _listApart;
    if (format >= 4) known |= _textArm;
    if (r.bad ||
        !r.done ||
        flags & ~known != 0 ||
        flags & _textArm != 0 && flags & _hasText == 0 ||
        p.apart && !p.hasIds) {
      throw _bad;
    }
    return p;
  }

  /// Writes into [out], which holds the old file's bytes of every region
  /// already, what the plan works out.
  void predict(
      Uint8List old, Uint8List out, _Regions regions, _Numbers numbers) {
    _oldData = ByteData.sublistView(old);
    _outData = ByteData.sublistView(out);
    _whereTo = _RegionMap(regions);
    for (var i = 0; i < regions.count; i++) {
      final o = regions.o[i], n = regions.n[i], a = regions.a[i];
      if (textHi > textLo) _predictCode(o, n, a);
      if (tableHi > tableLo) _predictTable(o, n, a);
      // The numbers that lie wholly in the region.
      for (var k = numbers.from(o);
          k < numbers.count && numbers.at[k] + numbers.length[k] <= o + a;
          k++) {
        final kind = numbers.kind[k], value = numbers.value[k];
        final moved = _moved(kind, value);
        if (moved != value && _numberLength(kind, moved) == numbers.length[k]) {
          _putNumber(
              kind, out, n + (numbers.at[k] - o), moved, numbers.length[k]);
        }
      }
    }
  }

  /// The number the new file has for one of the old file.
  int _moved(int kind, int value) {
    switch (kind) {
      case _refNumber:
        return value + ids.at(value);
      case _codeNumber:
        return _movedCode(value);
      case _entryNumber:
        return value >= base ? _movedCode(value - base) + base : value;
      case _offsetNumber:
        return value + globals.at(value);
    }
    return value;
  }

  /// The index a function's code has in the new file: one more than its
  /// entry in the instructions table, which went where the moves say.
  int _movedCode(int index) {
    if (index < 1 || index > (tableHi - tableLo) ~/ 8) return index;
    final to = _whereTo.at(tableLo + 8 * (index - 1));
    if (to < newTable || (to - newTable) % 8 != 0) return index;
    return (to - newTable) ~/ 8 + 1;
  }

  // What _poolIndex read: which entry, and how many instructions the load
  // takes (0: not one).
  int _index = 0;

  int _poolIndex(int q, int end) {
    final w = _oldData.getUint32(q, Endian.little);
    if (arm) return _armPoolIndex(w, q, end);
    if (w & _poolLoadMask == _poolLoad) {
      _index = (w & _imm12Mask) >> 10;
      return 1;
    }
    if (w & _poolHighMask == _poolHigh && q + 8 <= end) {
      final next = _oldData.getUint32(q + 4, Endian.little);
      if (next & _loadMask == _loadBits && (next >> 5) & 31 == w & 31) {
        _index = ((w & _imm12Mask) >> 10) * _poolEntriesPerHigh +
            ((next & _imm12Mask) >> 10);
        return 2;
      }
    }
    return 0;
  }

  void _putImm12(int at, int value) {
    final w = _outData.getUint32(at, Endian.little);
    _outData.setUint32(at, w & ~_imm12Mask | value << 10, Endian.little);
  }

  int _armPoolIndex(int w, int q, int end) {
    int offset, words;
    if (w & _armPoolLoadMask == _armPoolLoad) {
      offset = w & _armImm12Mask;
      words = 1;
    } else if (w & _armPoolHighMask == _armPoolHigh && q + 8 <= end) {
      final next = _oldData.getUint32(q + 4, Endian.little);
      final rd = (w >> 12) & 15;
      if (next & _armLoadMask != _armLoadBits ||
          (next >> 16) & 15 != rd ||
          (next >> 12) & 15 != rd ||
          next >> 28 != w >> 28) {
        return 0;
      }
      final high = _rotateLeft32(w & 0xff, 32 - 2 * ((w >> 8) & 15));
      // As the compiler splits it, and no other way.
      if (high == 0 || high & _armImm12Mask != 0 || high >= 1 << 30) return 0;
      offset = high + (next & _armImm12Mask);
      words = 2;
    } else {
      return 0;
    }
    if (offset < _armPoolFirst || (offset - _armPoolFirst) % 4 != 0) return 0;
    _index = (offset - _armPoolFirst) ~/ 4;
    return words;
  }

  void _putArmImm12(int at, int value) {
    final w = _outData.getUint32(at, Endian.little);
    _outData.setUint32(at, w & ~_armImm12Mask | value, Endian.little);
  }

  void _putArmPoolIndex(int at, int words, int index) {
    if (index < 0 || index >= 1 << 27) return;
    final offset = _armPoolFirst + 4 * index;
    final high = offset & ~_armImm12Mask, low = offset & _armImm12Mask;
    if (words == 1) {
      if (high == 0) _putArmImm12(at, low);
      return;
    }
    if (high == 0) return;
    // The first rotation that leaves 8 bits, as the compiler picks it.
    for (var rot = 0; rot < 16; rot++) {
      final imm8 = _rotateLeft32(high, 2 * rot);
      if (imm8 < 256) {
        _putArmImm12(at, rot << 8 | imm8);
        _putArmImm12(at + 4, low);
        return;
      }
    }
  }

  void _putPoolIndex(int at, int words, int index) {
    if (arm) return _putArmPoolIndex(at, words, index);
    if (index < 0) return;
    if (words == 1) {
      if (index < _maxImm12) _putImm12(at, index);
      return;
    }
    final high = index ~/ _poolEntriesPerHigh;
    if (high >= _maxImm12) return;
    _putImm12(at, high);
    _putImm12(at + 4, index % _poolEntriesPerHigh);
  }

  void _predictCode(int o, int n, int a) {
    var q = o > textLo ? o : textLo;
    q += (4 - (q - textLo) % 4) % 4;
    final end = o + a < textHi ? o + a : textHi;
    // A branch's distance, in instructions, is the signed number in mask,
    // counted from ahead bytes after the branch.
    final mask = arm ? _armImm24Mask : _imm26Mask;
    final reach = (mask + 1) >> 1;
    final ahead = arm ? _armAhead : 0;
    for (; q + 4 <= end; q += 4) {
      final w = _oldData.getUint32(q, Endian.little);
      final to = n + (q - o);
      // ARM: B and BL under any condition. The compiler calls shared code
      // with a conditional BL.
      final branch = arm
          ? w & _armBranchMask == _armBranchBits && w >> 28 != 15
          : w & _branchMask == _branchBits;
      if (branch) {
        var far = w & mask;
        if (far >= reach) far -= 2 * reach;
        final target = q + ahead + far * 4;
        if (target < textLo || target >= textHi) continue;
        final moved = _whereTo.at(target);
        if (moved < 0) continue;
        final distance = moved - to - ahead;
        if (distance % 4 == 0 &&
            distance ~/ 4 >= -reach &&
            distance ~/ 4 < reach) {
          _outData.setUint32(
              to, w & ~mask | (distance ~/ 4) & mask, Endian.little);
        }
        continue;
      }
      final words = _poolIndex(q, end);
      if (words != 0) {
        final delta = pool.at(_index);
        if (delta != 0) _putPoolIndex(to, words, _index + delta);
        q += 4 * (words - 1);
      }
    }
  }

  void _predictTable(int o, int n, int a) {
    var q = o > tableLo ? o : tableLo;
    q += (8 - (q - tableLo) % 8) % 8;
    final end = o + a < tableHi ? o + a : tableHi;
    for (; q + 8 <= end; q += 8) {
      final to = n + (q - o);
      final moved = _whereTo.at(_oldData.getUint32(q, Endian.little) + oldCode);
      if (moved >= 0 && moved >= newCode) {
        _outData.setUint32(to, (moved - newCode) & 0xffffffff, Endian.little);
      }
      final offset = _oldData.getUint32(q + 4, Endian.little);
      final delta = maps.at(offset);
      if (delta != 0 && offset + delta >= 0) {
        _outData.setUint32(
            to + 4, (offset + delta) & 0xffffffff, Endian.little);
      }
    }
  }
}
