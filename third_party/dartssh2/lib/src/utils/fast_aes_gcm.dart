import 'dart:typed_data';

import 'package:dartssh2/src/utils/int.dart';
import 'package:pointycastle/api.dart' show InvalidCipherTextException;

/// Fast, reusable AES-GCM (96-bit nonce, 128-bit tag) implementation tailored
/// to SSH's `aes128-gcm@openssh.com` and `aes256-gcm@openssh.com`.
///
/// Unlike PointyCastle's [GCMBlockCipher], this class:
/// - Expands the AES key schedule into a flat `Uint32List` and derives the
///   GHASH subkey `H` once per rekey instead of on every SSH packet.
/// - Runs a pure-Dart T-table AES-CTR encryption core directly over 32-bit
///   words with zero per-block `ByteData.view` or dynamic-dispatch overhead.
/// - Uses an 8-bit Shoup GHASH multiplication table (`4 KiB`) with a 256-entry
///   reduction table instead of a 128-iteration bit-by-bit loop.
/// - Reuses scratch buffers across packets for zero per-block heap allocations.
/// - Authenticates the tag before decrypting on receive.
class FastAesGcm {
  static const int blockSize = 16;
  static const int nonceSize = 12;
  static const int tagSize = 16;

  /// Precomputed 8-bit reduction table for GF(2^128) with polynomial
  /// `x^128 + x^7 + x^2 + x + 1` (represented as `0xE1000000` in bit-reflected
  /// GCM order).
  static final Uint32List _ghashReduction = _buildReductionTable();

  /// AES forward S-box and 32-bit encryption T-tables derived from GF(2^8).
  static final _AesTables _aesTables = _AesTables();
  static final Uint8List _sbox = _aesTables.sbox;
  static final Uint32List _te0 = _aesTables.te0;
  static final Uint32List _te1 = _aesTables.te1;
  static final Uint32List _te2 = _aesTables.te2;
  static final Uint32List _te3 = _aesTables.te3;

  static Uint32List _buildReductionTable() {
    final table = Uint32List(256);
    for (var rem = 0; rem < 256; rem++) {
      var r = 0;
      for (var bit = 0; bit < 8; bit++) {
        if ((rem & (1 << bit)) != 0) {
          r ^= 0xE1000000 >>> (7 - bit);
        }
      }
      table[rem] = r;
    }
    return table;
  }

  final Uint32List _roundKeys;
  final int _rounds;
  final Uint32List _ghashTable;
  final Uint8List _baseIv;

  // Reusable per-instance scratch buffers (single-threaded per transport).
  final Uint8List _partialBlock = Uint8List(16);
  final Uint8List _nonceBuf = Uint8List(12);
  late final ByteData _nonceView = ByteData.sublistView(_nonceBuf);

  // Counter block words (big-endian) and precomputed E_K(J0) words.
  int _c0 = 0;
  int _c1 = 0;
  int _c2 = 0;
  int _c3 = 0;
  int _j0_0 = 0;
  int _j0_1 = 0;
  int _j0_2 = 0;
  int _j0_3 = 0;

  // Last encrypted AES block words (keystream).
  int _k0 = 0;
  int _k1 = 0;
  int _k2 = 0;
  int _k3 = 0;

  // GHASH accumulator (four unsigned 32-bit big-endian words).
  int _s0 = 0;
  int _s1 = 0;
  int _s2 = 0;
  int _s3 = 0;

  FastAesGcm(Uint8List key, Uint8List baseIv)
      : _rounds = _roundsForKeyLength(key.length),
        _roundKeys = _expandEncryptionKey(key),
        _ghashTable = Uint32List(256 * 4),
        _baseIv = Uint8List.fromList(baseIv) {
    if (baseIv.length != nonceSize) {
      throw ArgumentError.value(
        baseIv,
        'baseIv',
        'AEAD IV must be $nonceSize bytes long',
      );
    }

    // Compute GHASH subkey H = AES_K(0^128).
    _encryptWords(0, 0, 0, 0);

    var w0 = _k0;
    var w1 = _k1;
    var w2 = _k2;
    var w3 = _k3;

    // M[0x80] = H, then M[0x40] = H*x, ..., M[0x01] = H*x^7.
    final table = _ghashTable;
    var base = 0x80 * 4;
    table[base] = w0;
    table[base + 1] = w1;
    table[base + 2] = w2;
    table[base + 3] = w3;

    for (var bit = 0x40; bit >= 1; bit >>= 1) {
      final carry = w3 & 1;
      w3 = (w3 >>> 1) | ((w2 & 1) << 31);
      w2 = (w2 >>> 1) | ((w1 & 1) << 31);
      w1 = (w1 >>> 1) | ((w0 & 1) << 31);
      w0 = (w0 >>> 1) ^ (carry != 0 ? 0xE1000000 : 0);

      base = bit * 4;
      table[base] = w0;
      table[base + 1] = w1;
      table[base + 2] = w2;
      table[base + 3] = w3;
    }

    // Fill linear combinations for all 256 byte values.
    for (var i = 2; i < 256; i <<= 1) {
      final iOff = i * 4;
      final i0 = table[iOff];
      final i1 = table[iOff + 1];
      final i2 = table[iOff + 2];
      final i3 = table[iOff + 3];
      for (var j = 1; j < i; j++) {
        final jOff = j * 4;
        final dst = (i | j) * 4;
        table[dst] = i0 ^ table[jOff];
        table[dst + 1] = i1 ^ table[jOff + 1];
        table[dst + 2] = i2 ^ table[jOff + 2];
        table[dst + 3] = i3 ^ table[jOff + 3];
      }
    }
  }

  static int _roundsForKeyLength(int keyLength) => switch (keyLength) {
        16 => 10,
        24 => 12,
        32 => 14,
        _ => throw ArgumentError.value(
            keyLength,
            'key.length',
            'AES key length must be 16, 24, or 32 bytes',
          ),
      };

  static Uint32List _expandEncryptionKey(Uint8List key) {
    final rounds = _roundsForKeyLength(key.length);
    final nk = key.length >>> 2;
    final totalWords = (rounds + 1) * 4;
    final rk = Uint32List(totalWords);
    final sbox = _aesTables.sbox;

    for (var i = 0; i < nk; i++) {
      rk[i] = _readUint32BE(key, i << 2);
    }

    var rcon = 1;
    for (var i = nk; i < totalWords; i++) {
      var temp = rk[i - 1];
      if (i % nk == 0) {
        temp = ((sbox[(temp >>> 16) & 0xff] << 24) |
                (sbox[(temp >>> 8) & 0xff] << 16) |
                (sbox[temp & 0xff] << 8) |
                sbox[(temp >>> 24) & 0xff]) ^
            (rcon << 24);
        rcon = ((rcon << 1) ^ ((rcon & 0x80) != 0 ? 0x1b : 0)) & 0xff;
      } else if (nk > 6 && i % nk == 4) {
        temp = (sbox[(temp >>> 24) & 0xff] << 24) |
            (sbox[(temp >>> 16) & 0xff] << 16) |
            (sbox[(temp >>> 8) & 0xff] << 8) |
            sbox[temp & 0xff];
      }
      rk[i] = (rk[i - nk] ^ temp) & 0xffffffff;
    }

    return rk;
  }

  /// Derives the 12-byte RFC 5647 nonce into [_nonceBuf] without allocating.
  Uint8List prepareNonce(int sequence) => _prepareNonce(sequence);

  Uint8List _prepareNonce(int sequence) {
    for (var i = 0; i < 12; i++) {
      _nonceBuf[i] = _baseIv[i];
    }
    _nonceView.addToUint64Split(4, sequence);
    return _nonceBuf;
  }

  /// Encrypts [plaintext] starting at [plaintextOffset] for [plaintextLength]
  /// bytes, writing ciphertext to [output] at [outputOffset] and the 16-byte
  /// authentication tag immediately after it (`outputOffset + plaintextLength`).
  ///
  /// Supports in-place encryption when [plaintext] and [output] alias at the
  /// same offset.
  void encryptInto({
    required int sequence,
    required Uint8List aad,
    required int aadOffset,
    required int aadLength,
    required Uint8List plaintext,
    required int plaintextOffset,
    required int plaintextLength,
    required Uint8List output,
    required int outputOffset,
  }) {
    final nonce = _prepareNonce(sequence);
    _initCounterAndJ0(nonce);

    // Reset GHASH and process AAD.
    _s0 = 0;
    _s1 = 0;
    _s2 = 0;
    _s3 = 0;
    _ghashUpdate(aad, aadOffset, aadLength);

    // AES-CTR encrypt + incremental GHASH over produced ciphertext.
    final rk = _roundKeys;
    final te0 = _te0;
    final te1 = _te1;
    final te2 = _te2;
    final te3 = _te3;
    final sbox = _sbox;
    final pairEnd = (_rounds - 1) << 2;
    final c0 = _c0;
    final c1 = _c1;
    final c2 = _c2;
    var c3 = _c3;

    final fullEnd = plaintextLength & ~15;
    var off = 0;
    while (off < fullEnd) {
      c3 = (c3 + 1) & 0xffffffff;
      _encryptWordsWithTables(
        c0,
        c1,
        c2,
        c3,
        rk,
        pairEnd,
        te0,
        te1,
        te2,
        te3,
        sbox,
      );
      final src = plaintextOffset + off;
      final dst = outputOffset + off;
      final x0 = _readUint32BE(plaintext, src) ^ _k0;
      final x1 = _readUint32BE(plaintext, src + 4) ^ _k1;
      final x2 = _readUint32BE(plaintext, src + 8) ^ _k2;
      final x3 = _readUint32BE(plaintext, src + 12) ^ _k3;
      _writeUint32BE(output, dst, x0);
      _writeUint32BE(output, dst + 4, x1);
      _writeUint32BE(output, dst + 8, x2);
      _writeUint32BE(output, dst + 12, x3);
      _s0 ^= x0;
      _s1 ^= x1;
      _s2 ^= x2;
      _s3 ^= x3;
      _ghashMultiply();
      off += 16;
    }

    final rem = plaintextLength - fullEnd;
    if (rem > 0) {
      c3 = (c3 + 1) & 0xffffffff;
      _encryptWordsWithTables(
        c0,
        c1,
        c2,
        c3,
        rk,
        pairEnd,
        te0,
        te1,
        te2,
        te3,
        sbox,
      );
      _writeUint32BE(_partialBlock, 0, _k0);
      _writeUint32BE(_partialBlock, 4, _k1);
      _writeUint32BE(_partialBlock, 8, _k2);
      _writeUint32BE(_partialBlock, 12, _k3);
      final src = plaintextOffset + fullEnd;
      final dst = outputOffset + fullEnd;
      for (var i = 0; i < rem; i++) {
        final c = plaintext[src + i] ^ _partialBlock[i];
        output[dst + i] = c;
        _partialBlock[i] = c;
      }
      for (var i = rem; i < 16; i++) {
        _partialBlock[i] = 0;
      }
      _ghashBlock(_partialBlock, 0);
    }
    _c3 = c3;

    _ghashLengths(aadLength, plaintextLength);
    _writeTag(output, outputOffset + plaintextLength);
  }

  /// Authenticates and decrypts [ciphertextAndTag] (containing `ciphertext || tag`)
  /// into a newly allocated [Uint8List] of length `ciphertextAndTagLength - 16`.
  ///
  /// Throws [InvalidCipherTextException] if the authentication tag is invalid.
  Uint8List decrypt({
    required int sequence,
    required Uint8List aad,
    required int aadOffset,
    required int aadLength,
    required Uint8List ciphertextAndTag,
    required int ciphertextOffset,
    required int ciphertextAndTagLength,
  }) {
    if (ciphertextAndTagLength < tagSize) {
      throw InvalidCipherTextException('Ciphertext shorter than GCM tag');
    }

    final ctLength = ciphertextAndTagLength - tagSize;
    final nonce = _prepareNonce(sequence);
    _initCounterAndJ0(nonce);

    // Authenticate BEFORE decrypting: compute GHASH(AAD, ciphertext) and
    // verify the tag in constant time.
    _s0 = 0;
    _s1 = 0;
    _s2 = 0;
    _s3 = 0;
    _ghashUpdate(aad, aadOffset, aadLength);
    _ghashUpdate(ciphertextAndTag, ciphertextOffset, ctLength);
    _ghashLengths(aadLength, ctLength);

    // Compare expected tag words in constant time without allocating a view.
    final tagOffset = ciphertextOffset + ctLength;
    final diff = ((_s0 ^ _j0_0) ^ _readUint32BE(ciphertextAndTag, tagOffset)) |
        ((_s1 ^ _j0_1) ^ _readUint32BE(ciphertextAndTag, tagOffset + 4)) |
        ((_s2 ^ _j0_2) ^ _readUint32BE(ciphertextAndTag, tagOffset + 8)) |
        ((_s3 ^ _j0_3) ^ _readUint32BE(ciphertextAndTag, tagOffset + 12));
    if (diff != 0) {
      throw InvalidCipherTextException('mac check in GCM failed');
    }

    // Tag is valid: decrypt ciphertext with AES-CTR.
    final rk = _roundKeys;
    final te0 = _te0;
    final te1 = _te1;
    final te2 = _te2;
    final te3 = _te3;
    final sbox = _sbox;
    final pairEnd = (_rounds - 1) << 2;
    final c0 = _c0;
    final c1 = _c1;
    final c2 = _c2;
    var c3 = _c3;

    final plaintext = Uint8List(ctLength);
    final fullEnd = ctLength & ~15;
    var off = 0;
    while (off < fullEnd) {
      c3 = (c3 + 1) & 0xffffffff;
      _encryptWordsWithTables(
        c0,
        c1,
        c2,
        c3,
        rk,
        pairEnd,
        te0,
        te1,
        te2,
        te3,
        sbox,
      );
      final src = ciphertextOffset + off;
      _writeUint32BE(
          plaintext, off, _readUint32BE(ciphertextAndTag, src) ^ _k0);
      _writeUint32BE(
          plaintext, off + 4, _readUint32BE(ciphertextAndTag, src + 4) ^ _k1);
      _writeUint32BE(
          plaintext, off + 8, _readUint32BE(ciphertextAndTag, src + 8) ^ _k2);
      _writeUint32BE(
          plaintext, off + 12, _readUint32BE(ciphertextAndTag, src + 12) ^ _k3);
      off += 16;
    }

    final rem = ctLength - fullEnd;
    if (rem > 0) {
      c3 = (c3 + 1) & 0xffffffff;
      _encryptWordsWithTables(
        c0,
        c1,
        c2,
        c3,
        rk,
        pairEnd,
        te0,
        te1,
        te2,
        te3,
        sbox,
      );
      _writeUint32BE(_partialBlock, 0, _k0);
      _writeUint32BE(_partialBlock, 4, _k1);
      _writeUint32BE(_partialBlock, 8, _k2);
      _writeUint32BE(_partialBlock, 12, _k3);
      final src = ciphertextOffset + fullEnd;
      for (var i = 0; i < rem; i++) {
        plaintext[fullEnd + i] = ciphertextAndTag[src + i] ^ _partialBlock[i];
      }
    }
    _c3 = c3;

    return plaintext;
  }

  @pragma('vm:prefer-inline')
  void _initCounterAndJ0(Uint8List nonce) {
    _c0 = _readUint32BE(nonce, 0);
    _c1 = _readUint32BE(nonce, 4);
    _c2 = _readUint32BE(nonce, 8);
    _c3 = 1;
    // Precompute AES_K(J0) for final tag XOR while counter == J0.
    _encryptWords(_c0, _c1, _c2, 1);
    _j0_0 = _k0;
    _j0_1 = _k1;
    _j0_2 = _k2;
    _j0_3 = _k3;
  }

  @pragma('vm:prefer-inline')
  void _encryptWords(int b0, int b1, int b2, int b3) {
    _encryptWordsWithTables(
      b0,
      b1,
      b2,
      b3,
      _roundKeys,
      (_rounds - 1) << 2,
      _te0,
      _te1,
      _te2,
      _te3,
      _sbox,
    );
  }

  /// Encrypts a single 128-bit block given as four big-endian 32-bit words,
  /// storing the result in `(_k0, _k1, _k2, _k3)` with zero allocations.
  @pragma('vm:prefer-inline')
  void _encryptWordsWithTables(
    int b0,
    int b1,
    int b2,
    int b3,
    Uint32List rk,
    int pairEnd,
    Uint32List te0,
    Uint32List te1,
    Uint32List te2,
    Uint32List te3,
    Uint8List sbox,
  ) {
    var s0 = b0 ^ rk[0];
    var s1 = b1 ^ rk[1];
    var s2 = b2 ^ rk[2];
    var s3 = b3 ^ rk[3];

    // AES-128 (10 rounds), AES-192 (12 rounds), and AES-256 (14 rounds) all
    // have an even number of rounds, so rounds 1..Nr-2 always come in pairs,
    // followed by one regular round (Nr-1) and the final S-box round (Nr).
    var k = 4;
    while (k < pairEnd) {
      final t0 = te0[(s0 >>> 24) & 0xff] ^
          te1[(s1 >>> 16) & 0xff] ^
          te2[(s2 >>> 8) & 0xff] ^
          te3[s3 & 0xff] ^
          rk[k];
      final t1 = te0[(s1 >>> 24) & 0xff] ^
          te1[(s2 >>> 16) & 0xff] ^
          te2[(s3 >>> 8) & 0xff] ^
          te3[s0 & 0xff] ^
          rk[k + 1];
      final t2 = te0[(s2 >>> 24) & 0xff] ^
          te1[(s3 >>> 16) & 0xff] ^
          te2[(s0 >>> 8) & 0xff] ^
          te3[s1 & 0xff] ^
          rk[k + 2];
      final t3 = te0[(s3 >>> 24) & 0xff] ^
          te1[(s0 >>> 16) & 0xff] ^
          te2[(s1 >>> 8) & 0xff] ^
          te3[s2 & 0xff] ^
          rk[k + 3];

      s0 = te0[(t0 >>> 24) & 0xff] ^
          te1[(t1 >>> 16) & 0xff] ^
          te2[(t2 >>> 8) & 0xff] ^
          te3[t3 & 0xff] ^
          rk[k + 4];
      s1 = te0[(t1 >>> 24) & 0xff] ^
          te1[(t2 >>> 16) & 0xff] ^
          te2[(t3 >>> 8) & 0xff] ^
          te3[t0 & 0xff] ^
          rk[k + 5];
      s2 = te0[(t2 >>> 24) & 0xff] ^
          te1[(t3 >>> 16) & 0xff] ^
          te2[(t0 >>> 8) & 0xff] ^
          te3[t1 & 0xff] ^
          rk[k + 6];
      s3 = te0[(t3 >>> 24) & 0xff] ^
          te1[(t0 >>> 16) & 0xff] ^
          te2[(t1 >>> 8) & 0xff] ^
          te3[t2 & 0xff] ^
          rk[k + 7];
      k += 8;
    }

    // Round Nr - 1.
    final t0 = te0[(s0 >>> 24) & 0xff] ^
        te1[(s1 >>> 16) & 0xff] ^
        te2[(s2 >>> 8) & 0xff] ^
        te3[s3 & 0xff] ^
        rk[k];
    final t1 = te0[(s1 >>> 24) & 0xff] ^
        te1[(s2 >>> 16) & 0xff] ^
        te2[(s3 >>> 8) & 0xff] ^
        te3[s0 & 0xff] ^
        rk[k + 1];
    final t2 = te0[(s2 >>> 24) & 0xff] ^
        te1[(s3 >>> 16) & 0xff] ^
        te2[(s0 >>> 8) & 0xff] ^
        te3[s1 & 0xff] ^
        rk[k + 2];
    final t3 = te0[(s3 >>> 24) & 0xff] ^
        te1[(s0 >>> 16) & 0xff] ^
        te2[(s1 >>> 8) & 0xff] ^
        te3[s2 & 0xff] ^
        rk[k + 3];
    k += 4;

    // Final round Nr (SubBytes + ShiftRows + AddRoundKey).
    _k0 = ((sbox[(t0 >>> 24) & 0xff] << 24) |
            (sbox[(t1 >>> 16) & 0xff] << 16) |
            (sbox[(t2 >>> 8) & 0xff] << 8) |
            sbox[t3 & 0xff]) ^
        rk[k];
    _k1 = ((sbox[(t1 >>> 24) & 0xff] << 24) |
            (sbox[(t2 >>> 16) & 0xff] << 16) |
            (sbox[(t3 >>> 8) & 0xff] << 8) |
            sbox[t0 & 0xff]) ^
        rk[k + 1];
    _k2 = ((sbox[(t2 >>> 24) & 0xff] << 24) |
            (sbox[(t3 >>> 16) & 0xff] << 16) |
            (sbox[(t0 >>> 8) & 0xff] << 8) |
            sbox[t1 & 0xff]) ^
        rk[k + 2];
    _k3 = ((sbox[(t3 >>> 24) & 0xff] << 24) |
            (sbox[(t0 >>> 16) & 0xff] << 16) |
            (sbox[(t1 >>> 8) & 0xff] << 8) |
            sbox[t2 & 0xff]) ^
        rk[k + 3];
  }

  void _ghashUpdate(Uint8List data, int offset, int length) {
    final fullEnd = length & ~15;
    var off = 0;
    while (off < fullEnd) {
      _ghashBlock(data, offset + off);
      off += 16;
    }
    final rem = length - fullEnd;
    if (rem > 0) {
      final src = offset + fullEnd;
      for (var i = 0; i < rem; i++) {
        _partialBlock[i] = data[src + i];
      }
      for (var i = rem; i < 16; i++) {
        _partialBlock[i] = 0;
      }
      _ghashBlock(_partialBlock, 0);
    }
  }

  void _ghashLengths(int aadBytes, int ctBytes) {
    // Bit lengths as two big-endian 64-bit integers.
    final aadBitsHi = aadBytes >>> 29;
    final aadBitsLo = (aadBytes << 3) & 0xffffffff;
    final ctBitsHi = ctBytes >>> 29;
    final ctBitsLo = (ctBytes << 3) & 0xffffffff;
    _s0 ^= aadBitsHi;
    _s1 ^= aadBitsLo;
    _s2 ^= ctBitsHi;
    _s3 ^= ctBitsLo;
    _ghashMultiply();
  }

  @pragma('vm:prefer-inline')
  void _ghashBlock(Uint8List data, int offset) {
    _s0 ^= _readUint32BE(data, offset);
    _s1 ^= _readUint32BE(data, offset + 4);
    _s2 ^= _readUint32BE(data, offset + 8);
    _s3 ^= _readUint32BE(data, offset + 12);
    _ghashMultiply();
  }

  /// Multiplies the 128-bit accumulator `(_s0, _s1, _s2, _s3)` by `H` in
  /// GF(2^128) using the 8-bit Shoup table.
  @pragma('vm:prefer-inline')
  void _ghashMultiply() {
    final table = _ghashTable;
    final red = _ghashReduction;
    final x0 = _s0;
    final x1 = _s1;
    final x2 = _s2;
    final x3 = _s3;

    // Start with byte 15 (least significant byte of x3).
    var idx = (x3 & 0xff) << 2;
    var z0 = table[idx];
    var z1 = table[idx + 1];
    var z2 = table[idx + 2];
    var z3 = table[idx + 3];

    // Bytes 14, 13, 12 from x3.
    for (var shift = 8; shift <= 24; shift += 8) {
      final rem = z3 & 0xff;
      z3 = (z3 >>> 8) | ((z2 & 0xff) << 24);
      z2 = (z2 >>> 8) | ((z1 & 0xff) << 24);
      z1 = (z1 >>> 8) | ((z0 & 0xff) << 24);
      z0 = (z0 >>> 8) ^ red[rem];
      idx = ((x3 >>> shift) & 0xff) << 2;
      z0 ^= table[idx];
      z1 ^= table[idx + 1];
      z2 ^= table[idx + 2];
      z3 ^= table[idx + 3];
    }

    // Bytes 11..8 from x2.
    for (var shift = 0; shift <= 24; shift += 8) {
      final rem = z3 & 0xff;
      z3 = (z3 >>> 8) | ((z2 & 0xff) << 24);
      z2 = (z2 >>> 8) | ((z1 & 0xff) << 24);
      z1 = (z1 >>> 8) | ((z0 & 0xff) << 24);
      z0 = (z0 >>> 8) ^ red[rem];
      idx = ((x2 >>> shift) & 0xff) << 2;
      z0 ^= table[idx];
      z1 ^= table[idx + 1];
      z2 ^= table[idx + 2];
      z3 ^= table[idx + 3];
    }

    // Bytes 7..4 from x1.
    for (var shift = 0; shift <= 24; shift += 8) {
      final rem = z3 & 0xff;
      z3 = (z3 >>> 8) | ((z2 & 0xff) << 24);
      z2 = (z2 >>> 8) | ((z1 & 0xff) << 24);
      z1 = (z1 >>> 8) | ((z0 & 0xff) << 24);
      z0 = (z0 >>> 8) ^ red[rem];
      idx = ((x1 >>> shift) & 0xff) << 2;
      z0 ^= table[idx];
      z1 ^= table[idx + 1];
      z2 ^= table[idx + 2];
      z3 ^= table[idx + 3];
    }

    // Bytes 3..0 from x0.
    for (var shift = 0; shift <= 24; shift += 8) {
      final rem = z3 & 0xff;
      z3 = (z3 >>> 8) | ((z2 & 0xff) << 24);
      z2 = (z2 >>> 8) | ((z1 & 0xff) << 24);
      z1 = (z1 >>> 8) | ((z0 & 0xff) << 24);
      z0 = (z0 >>> 8) ^ red[rem];
      idx = ((x0 >>> shift) & 0xff) << 2;
      z0 ^= table[idx];
      z1 ^= table[idx + 1];
      z2 ^= table[idx + 2];
      z3 ^= table[idx + 3];
    }

    _s0 = z0;
    _s1 = z1;
    _s2 = z2;
    _s3 = z3;
  }

  void _writeTag(Uint8List output, int offset) {
    _writeUint32BE(output, offset, _s0 ^ _j0_0);
    _writeUint32BE(output, offset + 4, _s1 ^ _j0_1);
    _writeUint32BE(output, offset + 8, _s2 ^ _j0_2);
    _writeUint32BE(output, offset + 12, _s3 ^ _j0_3);
  }

  @pragma('vm:prefer-inline')
  static int _readUint32BE(Uint8List b, int offset) =>
      (b[offset] << 24) |
      (b[offset + 1] << 16) |
      (b[offset + 2] << 8) |
      b[offset + 3];

  @pragma('vm:prefer-inline')
  static void _writeUint32BE(Uint8List b, int offset, int value) {
    b[offset] = (value >>> 24) & 0xff;
    b[offset + 1] = (value >>> 16) & 0xff;
    b[offset + 2] = (value >>> 8) & 0xff;
    b[offset + 3] = value & 0xff;
  }
}

/// Lazily generated AES forward S-box and 32-bit encryption T-tables derived
/// algebraically in GF(2^8) with polynomial `x^8 + x^4 + x^3 + x + 1`.
final class _AesTables {
  final Uint8List sbox = Uint8List(256);
  final Uint32List te0 = Uint32List(256);
  final Uint32List te1 = Uint32List(256);
  final Uint32List te2 = Uint32List(256);
  final Uint32List te3 = Uint32List(256);

  _AesTables() {
    final exp = Uint8List(256);
    final log = Uint8List(256);
    var g = 1;
    for (var i = 0; i < 255; i++) {
      exp[i] = g;
      log[g] = i;
      g = (g ^ _xtime(g)) & 0xff;
    }
    exp[255] = 1;

    for (var x = 0; x < 256; x++) {
      final inv = x == 0 ? 0 : exp[255 - log[x]];
      final s = (inv ^
              _rotl8(inv, 1) ^
              _rotl8(inv, 2) ^
              _rotl8(inv, 3) ^
              _rotl8(inv, 4) ^
              0x63) &
          0xff;
      sbox[x] = s;
      final s2 = _xtime(s);
      final s3 = s2 ^ s;
      te0[x] = (s2 << 24) | (s << 16) | (s << 8) | s3;
      te1[x] = (s3 << 24) | (s2 << 16) | (s << 8) | s;
      te2[x] = (s << 24) | (s3 << 16) | (s2 << 8) | s;
      te3[x] = (s << 24) | (s << 16) | (s3 << 8) | s2;
    }
  }

  static int _xtime(int v) => ((v << 1) ^ ((v & 0x80) != 0 ? 0x1b : 0)) & 0xff;

  static int _rotl8(int v, int shift) =>
      ((v << shift) | (v >>> (8 - shift))) & 0xff;
}
