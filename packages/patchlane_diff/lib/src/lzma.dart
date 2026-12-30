/// Unpacks what patchlane packed with LZMA: the
/// format of the LZMA SDK and of xz's raw LZMA1. Deflate reaches back
/// 32 KiB; a patch repeats itself over hundreds, and LZMA codes every bit
/// against what came before it.
///
/// A stream here is one properties byte, `(pb * 5 + lp) * 9 + lc`, and the
/// range coder's bytes: no dictionary size, no length and no end marker.
/// The length travels beside it, and the dictionary is the whole output.
///
/// A block is a length (little endian u32) and then either a stream of
/// that many bytes unpacked, or the bytes themselves: a block as long as
/// its data is its data.
///
/// A packed file is [packedMagic] and a block. A patch's container travels
/// so; what is stored and checked on the device is the container itself.
library;

import 'dart:typed_data';

const _bad = FormatException('corrupt packed data');

/// "PTLPACK1": what a packed file starts with.
const packedMagic = [0x50, 0x54, 0x4c, 0x50, 0x41, 0x43, 0x4b, 0x31];

/// The longest data a block unpacks to.
const maxUnpacked = 1 << 30;

/// Whether [file] is a packed file ([unpackFile]).
bool isPackedFile(Uint8List file) {
  if (file.length < packedMagic.length + 4) return false;
  for (var i = 0; i < packedMagic.length; i++) {
    if (file[i] != packedMagic[i]) return false;
  }
  return true;
}

/// The data of a packed file, of at most [limit] bytes. Throws a
/// [FormatException] for anything else.
Uint8List unpackFile(Uint8List file, int limit) {
  if (!isPackedFile(file)) throw _bad;
  return unpackBlock(Uint8List.sublistView(file, packedMagic.length), limit);
}

/// The data of a block, of at most [limit] bytes. Throws a
/// [FormatException] for anything that is no block.
Uint8List unpackBlock(Uint8List block, int limit) {
  if (block.length < 4) throw _bad;
  final length = ByteData.sublistView(block).getUint32(0, Endian.little);
  if (length > limit || length > maxUnpacked) throw _bad;
  final body = Uint8List.sublistView(block, 4);
  if (body.length == length) return Uint8List.fromList(body);
  return unpackLzma(body, length);
}

const _states = 12;
const _litStates = 7; // below it, the last step was a literal
const _minLength = 2;
const _lowLengths = 8, _midLengths = 8;
const _lengthStates = 4;
const _slotBits = 6, _alignBits = 4;
// A distance below 4 is its slot. From slot 14 on, the bits under the top
// two are sent as they are, but for the last four.
const _modelSlot = 4, _directSlot = 14;
const _probBits = 11, _probTotal = 1 << _probBits, _moveBits = 5;
const _top = 1 << 24;

// Where each table of probabilities starts in the one list.
const _isMatch = 0; // [state << 4 | position state]
const _isRep = _isMatch + (_states << 4);
const _isRepG0 = _isRep + _states;
const _isRepG1 = _isRepG0 + _states;
const _isRepG2 = _isRepG1 + _states;
const _isRep0Long = _isRepG2 + _states; // [state << 4 | position state]
const _slot = _isRep0Long + (_states << 4); // [length state << 6 | slot]
const _special = _slot + (_lengthStates << _slotBits);
const _align = _special + 115;
const _length = _align + (1 << _alignBits);
const _repLength = _length + _lengthsSize;
const _literal = _repLength + _lengthsSize;

// A length's probabilities: two choices, then three trees, the first two
// per position state.
const _choice = 0, _choice2 = 1;
const _low = 2;
const _mid = _low + (16 << 3);
const _high = _mid + (16 << 3);
const _lengthsSize = _high + 256;

class _Decoder {
  _Decoder(this.input, this.p);

  final Uint8List input;
  final Uint16List p;
  int at = 2;
  int width = 0xffffffff;
  int code = 0;
  // Read past the end: the bytes were zeros, and the stream is bad.
  bool short = false;

  int next() {
    if (at >= input.length) {
      short = true;
      return 0;
    }
    return input[at++];
  }

  int bit(int i) {
    final prob = p[i];
    final bound = (width >> _probBits) * prob;
    final int bit;
    if (code < bound) {
      width = bound;
      p[i] = prob + ((_probTotal - prob) >> _moveBits);
      bit = 0;
    } else {
      width -= bound;
      code -= bound;
      p[i] = prob - (prob >> _moveBits);
      bit = 1;
    }
    if (width < _top) {
      width <<= 8;
      code = code << 8 | next();
    }
    return bit;
  }

  /// [count] bits that were sent as they are.
  int direct(int count) {
    var v = 0;
    for (; count > 0; count--) {
      width >>= 1;
      var bit = 0;
      if (code >= width) {
        code -= width;
        bit = 1;
      }
      v = v << 1 | bit;
      if (width < _top) {
        width <<= 8;
        code = code << 8 | next();
      }
    }
    return v;
  }

  /// A number of [bits] bits, the top bit first.
  int tree(int base, int bits) {
    var m = 1;
    for (var i = 0; i < bits; i++) {
      m = m << 1 | bit(base + m);
    }
    return m - (1 << bits);
  }

  /// A number of [bits] bits, the lowest bit first.
  int reverse(int base, int bits) {
    var m = 1, v = 0;
    for (var i = 0; i < bits; i++) {
      final b = bit(base + m);
      m = m << 1 | b;
      v |= b << i;
    }
    return v;
  }

  int length(int base, int posState) {
    if (bit(base + _choice) == 0) {
      return _minLength + tree(base + _low + (posState << 3), 3);
    }
    if (bit(base + _choice2) == 0) {
      return _minLength + _lowLengths + tree(base + _mid + (posState << 3), 3);
    }
    return _minLength + _lowLengths + _midLengths + tree(base + _high, 8);
  }
}

/// Unpacks a stream to its [length] bytes. Throws a [FormatException] for a
/// stream that is not the packed form of that many bytes.
Uint8List unpackLzma(Uint8List packed, int length) {
  if (length < 0 ||
      length > maxUnpacked ||
      packed.length < 6 ||
      packed[1] != 0) {
    throw _bad;
  }
  final properties = packed[0];
  if (properties >= 9 * 5 * 5) throw _bad;
  final lc = properties % 9, lp = properties ~/ 9 % 5, pb = properties ~/ 45;
  // As xz has it: more context makes the table of literals larger than
  // anything gains from.
  if (lc + lp > 4) throw _bad;
  // A bit costs at least a little of the stream: nothing unpacks to more
  // than this, whatever the length claimed.
  if (length > packed.length << 13) throw _bad;
  final p = Uint16List(_literal + (0x300 << (lc + lp)))
    ..fillRange(0, _literal + (0x300 << (lc + lp)), _probTotal >> 1);
  final r = _Decoder(packed, p);
  for (var i = 0; i < 4; i++) {
    r.code = r.code << 8 | r.next();
  }
  final out = Uint8List(length);
  final posMask = (1 << pb) - 1, lpMask = (1 << lp) - 1;
  var state = 0;
  var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0;
  var pos = 0;
  while (pos < length) {
    if (r.short) throw _bad;
    final posState = pos & posMask;
    final at = state << 4 | posState;
    if (r.bit(_isMatch + at) == 0) {
      final prev = pos > 0 ? out[pos - 1] : 0;
      final base =
          _literal + (((pos & lpMask) << lc) + (prev >> (8 - lc))) * 0x300;
      var symbol = 1;
      if (state >= _litStates) {
        // After a match the byte is coded against the one the match would
        // have gone on with, until they part.
        if (rep0 >= pos) throw _bad;
        var expect = out[pos - rep0 - 1];
        while (symbol < 0x100) {
          final e = expect >> 7 & 1;
          expect = expect << 1 & 0xff;
          final b = r.bit(base + ((1 + e) << 8) + symbol);
          symbol = symbol << 1 | b;
          if (e != b) break;
        }
      }
      while (symbol < 0x100) {
        symbol = symbol << 1 | r.bit(base + symbol);
      }
      out[pos++] = symbol & 0xff;
      state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6);
      continue;
    }
    final int count;
    if (r.bit(_isRep + state) == 0) {
      rep3 = rep2;
      rep2 = rep1;
      rep1 = rep0;
      count = r.length(_length, posState);
      state = state < _litStates ? 7 : 10;
      final lengthState =
          count < _minLength + _lengthStates ? count - _minLength : 3;
      final slot = r.tree(_slot + (lengthState << _slotBits), _slotBits);
      var distance = slot;
      if (slot >= _modelSlot) {
        final bits = (slot >> 1) - 1;
        distance = (2 | slot & 1) << bits;
        if (slot < _directSlot) {
          distance += r.reverse(_special + distance - slot, bits);
        } else {
          distance += r.direct(bits - _alignBits) << _alignBits;
          distance += r.reverse(_align, _alignBits);
        }
      }
      // 0xFFFFFFFF marks the end in a stream that has a marker: ours has
      // none, and no distance reaches that far back.
      if (distance >= pos) throw _bad;
      rep0 = distance;
    } else {
      if (rep0 >= pos) throw _bad;
      if (r.bit(_isRepG0 + state) == 0) {
        if (r.bit(_isRep0Long + at) == 0) {
          out[pos] = out[pos - rep0 - 1];
          pos++;
          state = state < _litStates ? 9 : 11;
          continue;
        }
      } else {
        final int distance;
        if (r.bit(_isRepG1 + state) == 0) {
          distance = rep1;
        } else {
          if (r.bit(_isRepG2 + state) == 0) {
            distance = rep2;
          } else {
            distance = rep3;
            rep3 = rep2;
          }
          rep2 = rep1;
        }
        rep1 = rep0;
        rep0 = distance;
        if (rep0 >= pos) throw _bad;
      }
      count = r.length(_repLength, posState);
      state = state < _litStates ? 8 : 11;
    }
    if (count > length - pos) throw _bad;
    // Byte by byte: a match may run into what it writes.
    final from = pos - rep0 - 1;
    for (var i = 0; i < count; i++) {
      out[pos + i] = out[from + i];
    }
    pos += count;
  }
  if (r.short || r.at != packed.length || r.code != 0) throw _bad;
  return out;
}
