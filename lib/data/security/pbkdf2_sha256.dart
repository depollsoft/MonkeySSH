import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// Derives a key with the platform's own code, or returns null if it cannot.
typedef Pbkdf2NativeDerivation = Uint8List? Function({
  required Uint8List password,
  required Uint8List salt,
  required int iterations,
});

/// Derives a 32-byte key with PBKDF2-HMAC-SHA256 (RFC 8018).
///
/// Apple platforms run it in CommonCrypto, which uses the CPU's SHA-256
/// instructions. Other platforms, and Apple ones if that call is refused, use
/// [derivePbkdf2Sha256InDart]. Both return the same bytes. This blocks for as
/// long as the [iterations] take, so call it away from the UI isolate.
Uint8List derivePbkdf2Sha256({
  required Uint8List password,
  required Uint8List salt,
  required int iterations,
  @visibleForTesting
  Pbkdf2NativeDerivation native = derivePbkdf2Sha256WithCommonCrypto,
}) {
  // Reject invalid counts before crossing a native unsigned boundary.
  RangeError.checkValueInInterval(iterations, 1, 1000000, 'iterations');
  return native(password: password, salt: salt, iterations: iterations) ??
      derivePbkdf2Sha256InDart(
        password: password,
        salt: salt,
        iterations: iterations,
      );
}

const _keyLength = 32;

/// Derives the key with CommonCrypto, or returns null where that is not
/// available.
@visibleForTesting
Uint8List? derivePbkdf2Sha256WithCommonCrypto({
  required Uint8List password,
  required Uint8List salt,
  required int iterations,
}) {
  if (iterations < 1 ||
      iterations > 1000000 ||
      (!Platform.isIOS && !Platform.isMacOS)) {
    return null;
  }
  final library = DynamicLibrary.process();
  const symbol = 'CCKeyDerivationPBKDF';
  if (!library.providesSymbol(symbol)) return null;
  final derive = library
      .lookupFunction<
        Int32 Function(
          Uint32 algorithm,
          Pointer<Uint8> password,
          Size passwordLength,
          Pointer<Uint8> salt,
          Size saltLength,
          Uint32 pseudoRandomAlgorithm,
          Uint32 rounds,
          Pointer<Uint8> derivedKey,
          Size derivedKeyLength,
        ),
        int Function(
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          int,
          int,
          Pointer<Uint8>,
          int,
        )
      >(symbol);
  const pbkdf2 = 2; // kCCPBKDF2
  const hmacSha256 = 3; // kCCPRFHmacAlgSHA256
  const success = 0; // kCCSuccess

  final length = _keyLength + password.length + salt.length;
  final buffer = malloc<Uint8>(length);
  final bytes = buffer.asTypedList(length)
    ..setAll(_keyLength, password)
    ..setAll(_keyLength + password.length, salt);
  try {
    final status = derive(
      pbkdf2,
      buffer + _keyLength,
      password.length,
      buffer + _keyLength + password.length,
      salt.length,
      hmacSha256,
      iterations,
      buffer,
      _keyLength,
    );
    return status == success
        ? Uint8List.fromList(Uint8List.sublistView(bytes, 0, _keyLength))
        : null;
  } finally {
    bytes.fillRange(0, length, 0);
    malloc.free(buffer);
  }
}

/// Derives the key in Dart.
///
/// The two HMAC pads depend only on the password, so they are hashed once and
/// every iteration costs two SHA-256 blocks.
@visibleForTesting
Uint8List derivePbkdf2Sha256InDart({
  required Uint8List password,
  required Uint8List salt,
  required int iterations,
}) {
  RangeError.checkValueInInterval(iterations, 1, 1000000, 'iterations');
  final hmacKey = Uint8List(_blockBytes)
    ..setAll(
      0,
      password.length > _blockBytes
          ? crypto.sha256.convert(password).bytes
          : password,
    );
  final roundConstants = Uint32List.fromList(_roundConstants);
  final schedule = Uint32List(64);

  Uint32List hashPad(int pad) {
    final block = ByteData.sublistView(
      Uint8List.fromList([for (final byte in hmacKey) byte ^ pad]),
    );
    for (var i = 0; i < 16; i++) {
      schedule[i] = block.getUint32(i * 4);
    }
    final state = Uint32List(8);
    _compress(
      roundConstants,
      schedule,
      Uint32List.fromList(_initialState),
      state,
    );
    return state;
  }

  final innerPad = hashPad(0x36);
  final outerPad = hashPad(0x5c);

  final firstMac = ByteData.sublistView(
    Uint8List.fromList(
      crypto.Hmac(crypto.sha256, password).convert([...salt, 0, 0, 0, 1]).bytes,
    ),
  );
  final mac = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    mac[i] = firstMac.getUint32(i * 4);
  }
  final result = Uint32List.fromList(mac);

  // Hashes [mac] after the pad block that led to [padState].
  void hashMacAfter(Uint32List padState) {
    schedule
      ..setRange(0, 8, mac)
      ..[8] = 0x80000000
      ..fillRange(9, 15, 0)
      ..[15] = (_blockBytes + _keyLength) * 8;
    _compress(roundConstants, schedule, padState, mac);
  }

  for (var iteration = 1; iteration < iterations; iteration++) {
    hashMacAfter(innerPad);
    hashMacAfter(outerPad);
    for (var i = 0; i < 8; i++) {
      result[i] ^= mac[i];
    }
  }

  final key = ByteData(_keyLength);
  for (var i = 0; i < 8; i++) {
    key.setUint32(i * 4, result[i]);
  }
  return key.buffer.asUint8List();
}

const _blockBytes = 64;
const _mask32 = 0xffffffff;

/// Runs the SHA-256 compression function on the block in the first 16 words
/// of [schedule], from [state] into [output].
void _compress(
  Uint32List roundConstants,
  Uint32List schedule,
  Uint32List state,
  Uint32List output,
) {
  // A word repeated in both halves of an integer turns a 32-bit rotation into
  // a plain shift.
  for (var i = 16; i < 64; i++) {
    final w15 = schedule[i - 15];
    final w2 = schedule[i - 2];
    final d15 = w15 | (w15 << 32);
    final d2 = w2 | (w2 << 32);
    schedule[i] =
        schedule[i - 16] +
        schedule[i - 7] +
        (((d15 >>> 7) ^ (d15 >>> 18) ^ (w15 >>> 3)) & _mask32) +
        (((d2 >>> 17) ^ (d2 >>> 19) ^ (w2 >>> 10)) & _mask32);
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
    final ee = e | (e << 32);
    final aa = a | (a << 32);
    final t1 =
        h +
        (((ee >>> 6) ^ (ee >>> 11) ^ (ee >>> 25)) & _mask32) +
        (g ^ (e & (f ^ g))) +
        roundConstants[i] +
        schedule[i];
    final t2 =
        (((aa >>> 2) ^ (aa >>> 13) ^ (aa >>> 22)) & _mask32) +
        ((a & b) | (c & (a | b)));
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask32;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask32;
  }
  output[0] = state[0] + a;
  output[1] = state[1] + b;
  output[2] = state[2] + c;
  output[3] = state[3] + d;
  output[4] = state[4] + e;
  output[5] = state[5] + f;
  output[6] = state[6] + g;
  output[7] = state[7] + h;
}

const _initialState = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

const _roundConstants = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, //
  0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
  0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
  0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
  0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
  0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];
