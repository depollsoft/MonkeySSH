import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// Derives a 32-byte key with PBKDF2-HMAC-SHA256 (RFC 8018, section 5.2).
///
/// An HMAC over 32 bytes hashes four SHA-256 blocks, two of which hold nothing
/// but the padded password. `package:cryptography`, `package:crypto` and
/// pointycastle hash all four in every iteration. This hashes the password's
/// two once and starts each iteration from the states that follow from them.
/// `package:crypto` still does the hashing of variable length.
///
/// Blocks the isolate it runs in, so call it through `compute`.
Uint8List pbkdf2HmacSha256({
  required List<int> password,
  required List<int> salt,
  required int iterations,
}) {
  if (iterations < 1) {
    throw ArgumentError.value(iterations, 'iterations', 'must be positive');
  }
  final key = Uint8List(64)
    ..setAll(
      0,
      password.length > 64 ? sha256.convert(password).bytes : password,
    );
  final firstMac = Hmac(sha256, key).convert([...salt, 0, 0, 0, 1]).bytes;

  final block = Uint32List(64);
  Uint32List stateAfterPad(int pad) {
    final keyWords = ByteData.sublistView(key);
    for (var i = 0; i < 16; i++) {
      block[i] = keyWords.getUint32(i * 4) ^ pad;
    }
    _hashBlock(_initialState, block);
    return block.sublist(0, 8);
  }

  final inner = stateAfterPad(0x36363636);
  final outer = stateAfterPad(0x5c5c5c5c);

  // From here on, every message is the 64-byte pad followed by a 32-byte MAC
  // or hash. Words 8 to 15 hold the padding for that length: 96 bytes, 768 bits.
  final mac = ByteData.sublistView(Uint8List.fromList(firstMac));
  final result = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    result[i] = block[i] = mac.getUint32(i * 4);
  }
  block
    ..fillRange(8, 16, 0)
    ..[8] = 0x80000000
    ..[15] = 768;
  for (var n = 1; n < iterations; n++) {
    _hashBlock(inner, block);
    _hashBlock(outer, block);
    for (var i = 0; i < 8; i++) {
      result[i] ^= block[i];
    }
  }

  final bytes = ByteData(32);
  for (var i = 0; i < 8; i++) {
    bytes.setUint32(i * 4, result[i]);
  }
  return bytes.buffer.asUint8List();
}

/// How many blocks [pbkdf2HmacSha256] has hashed itself, in debug builds only.
@visibleForTesting
int debugHashedBlocks = 0;

/// The SHA-256 compression function (FIPS 180-4, section 6.2.2).
///
/// Reads the message from the first 16 words of [w] and leaves the state
/// that follows [state] in the first 8. Words 8 to 15 stay as they are.
///
/// Rotations and sums may carry bits above the lower 32. They never matter:
/// shifts to the right only see masked words, and the lists keep 32 bits.
void _hashBlock(Uint32List state, Uint32List w) {
  assert(() {
    debugHashedBlocks++;
    return true;
  }());
  final k = _roundConstants;
  for (var i = 16; i < 64; i++) {
    final x = w[i - 15];
    final y = w[i - 2];
    final s0 = (x >>> 7 | x << 25) ^ (x >>> 18 | x << 14) ^ (x >>> 3);
    final s1 = (y >>> 17 | y << 15) ^ (y >>> 19 | y << 13) ^ (y >>> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  var a = state[0];
  var b = state[1];
  var c = state[2];
  var d = state[3];
  var e = state[4];
  var f = state[5];
  var g = state[6];
  var h = state[7];
  for (var i = 0; i < 64; i++) {
    final s1 = (e >>> 6 | e << 26) ^ (e >>> 11 | e << 21) ^ (e >>> 25 | e << 7);
    final ch = g ^ (e & (f ^ g));
    final t1 = h + s1 + ch + k[i] + w[i];
    final s0 =
        (a >>> 2 | a << 30) ^ (a >>> 13 | a << 19) ^ (a >>> 22 | a << 10);
    final maj = (a & b) | (c & (a | b));
    final t2 = s0 + maj;
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask;
  }
  w[0] = state[0] + a;
  w[1] = state[1] + b;
  w[2] = state[2] + c;
  w[3] = state[3] + d;
  w[4] = state[4] + e;
  w[5] = state[5] + f;
  w[6] = state[6] + g;
  w[7] = state[7] + h;
}

const _mask = 0xffffffff;

final _initialState = Uint32List.fromList(const [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, //
  0x1f83d9ab, 0x5be0cd19,
]);

final _roundConstants = Uint32List.fromList(const [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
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
]);
