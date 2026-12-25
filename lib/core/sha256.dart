import 'dart:typed_data';

/// SHA-256 (FIPS 180-4) of bytes given a piece at a time, so a file of any
/// size can be read in a small buffer.
class Sha256 {
  static final _k = Uint32List.fromList(const [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, //
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ]);

  final _hash = Uint32List.fromList(const [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19, //
  ]);
  final _words = Uint32List(64);
  final _block = Uint8List(64);
  late final _blockView = ByteData.sublistView(_block);
  int _filled = 0;
  int _length = 0;

  /// Adds [bytes] up to [end], or all of them.
  void add(Uint8List bytes, [int? end]) {
    final stop = end ?? bytes.length;
    _length += stop;
    final view = ByteData.sublistView(bytes);
    var at = 0;
    while (at < stop) {
      if (_filled == 0 && stop - at >= 64) {
        _mix(view, at);
        at += 64;
        continue;
      }
      final n = stop - at < 64 - _filled ? stop - at : 64 - _filled;
      _block.setRange(_filled, _filled + n, bytes, at);
      _filled += n;
      at += n;
      if (_filled == 64) {
        _mix(_blockView, 0);
        _filled = 0;
      }
    }
  }

  /// The digest of everything added, as 64 hexadecimal digits. Nothing can
  /// be added afterwards.
  String close() {
    final bits = _length * 8;
    final padding = Uint8List((_filled < 56 ? 56 : 120) - _filled + 8);
    padding[0] = 0x80;
    ByteData.sublistView(padding).setUint64(padding.length - 8, bits);
    add(padding);
    return [for (final h in _hash) h.toRadixString(16).padLeft(8, '0')].join();
  }

  void _mix(ByteData data, int at) {
    final w = _words, k = _k, h = _hash;
    for (var i = 0; i < 16; i++) {
      w[i] = data.getUint32(at + i * 4);
    }
    // A word written twice side by side turns a rotation into one shift.
    for (var i = 16; i < 64; i++) {
      final a = w[i - 15], b = w[i - 2];
      final aa = a | (a << 32), bb = b | (b << 32);
      final s0 = (aa >>> 7) ^ (aa >>> 18) ^ (a >>> 3);
      final s1 = (bb >>> 17) ^ (bb >>> 19) ^ (b >>> 10);
      w[i] = w[i - 16] + (s0 & 0xffffffff) + w[i - 7] + (s1 & 0xffffffff);
    }
    var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], j = h[7];
    for (var i = 0; i < 64; i++) {
      final ee = e | (e << 32), aa = a | (a << 32);
      final s1 = ((ee >>> 6) ^ (ee >>> 11) ^ (ee >>> 25)) & 0xffffffff;
      final t1 = j + s1 + ((e & f) ^ (~e & g)) + k[i] + w[i];
      final s0 = ((aa >>> 2) ^ (aa >>> 13) ^ (aa >>> 22)) & 0xffffffff;
      final t2 = s0 + ((a & b) ^ (a & c) ^ (b & c));
      j = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
    h[5] += f;
    h[6] += g;
    h[7] += j;
  }
}
