/// SHA-256 (FIPS 180-4), written here so the client carries no third party
/// dependency: a package embedded in other apps must not clash with the
/// versions they already use. The one use is content hashes, where
/// `package:crypto` gave `sha256.convert(bytes).toString()`; [sha256Hex]
/// returns the same lowercase hex.
library;

import 'dart:typed_data';

// The first 32 bits of the fractional parts of the cube roots of the first
// 64 primes.
const List<int> _k = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const int _mask = 0xffffffff;

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & _mask;

/// The SHA-256 digest of [data], as 32 bytes.
Uint8List sha256(Uint8List data) {
  // The eight working words: the first 32 bits of the fractional parts of
  // the square roots of the first 8 primes.
  var h0 = 0x6a09e667,
      h1 = 0xbb67ae85,
      h2 = 0x3c6ef372,
      h3 = 0xa54ff53a,
      h4 = 0x510e527f,
      h5 = 0x9b05688c,
      h6 = 0x1f83d9ab,
      h7 = 0x5be0cd19;

  final bitLen = data.length * 8;
  // The message, a 0x80 byte, zeros, and the length as a 64 bit big endian
  // number, padded so the whole is a multiple of 64 bytes.
  final padded = ((data.length + 8) ~/ 64 + 1) * 64;
  final msg = Uint8List(padded)..setRange(0, data.length, data);
  msg[data.length] = 0x80;
  // The high 32 bits of the length fit any input this is used on; write the
  // low 32 bits big endian in the last four bytes.
  msg[padded - 4] = (bitLen >> 24) & 0xff;
  msg[padded - 3] = (bitLen >> 16) & 0xff;
  msg[padded - 2] = (bitLen >> 8) & 0xff;
  msg[padded - 1] = bitLen & 0xff;

  final w = Uint32List(64);
  for (var i = 0; i < padded; i += 64) {
    for (var t = 0; t < 16; t++) {
      final j = i + t * 4;
      w[t] = (msg[j] << 24) | (msg[j + 1] << 16) | (msg[j + 2] << 8) | msg[j + 3];
    }
    for (var t = 16; t < 64; t++) {
      final s0 = _rotr(w[t - 15], 7) ^ _rotr(w[t - 15], 18) ^ (w[t - 15] >> 3);
      final s1 = _rotr(w[t - 2], 17) ^ _rotr(w[t - 2], 19) ^ (w[t - 2] >> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & _mask;
    }

    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (var t = 0; t < 64; t++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ (~e & g);
      final t1 = (h + s1 + ch + _k[t] + w[t]) & _mask;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & _mask;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & _mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & _mask;
    }

    h0 = (h0 + a) & _mask;
    h1 = (h1 + b) & _mask;
    h2 = (h2 + c) & _mask;
    h3 = (h3 + d) & _mask;
    h4 = (h4 + e) & _mask;
    h5 = (h5 + f) & _mask;
    h6 = (h6 + g) & _mask;
    h7 = (h7 + h) & _mask;
  }

  final out = Uint8List(32);
  var o = 0;
  for (final v in [h0, h1, h2, h3, h4, h5, h6, h7]) {
    out[o++] = (v >> 24) & 0xff;
    out[o++] = (v >> 16) & 0xff;
    out[o++] = (v >> 8) & 0xff;
    out[o++] = v & 0xff;
  }
  return out;
}

const String _hex = '0123456789abcdef';

/// The SHA-256 digest of [data] as lowercase hex.
String sha256Hex(Uint8List data) {
  final d = sha256(data);
  final buf = StringBuffer();
  for (final b in d) {
    buf.write(_hex[(b >> 4) & 0xf]);
    buf.write(_hex[b & 0xf]);
  }
  return buf.toString();
}
