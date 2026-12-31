import 'dart:typed_data';

import 'package:dartssh2/src/ssh_hostkey.dart';
import 'package:dartssh2/src/ssh_message.dart';
import 'package:pinenacl/ed25519.dart' as ed;
import 'package:pointycastle/digests/sha512.dart';
import 'package:pqcrypto/pqcrypto.dart' show DilithiumParams, MlDsa;

/// The composite SSH algorithm used by OpenSSH 10.6 (draft-ietf-sshm-composite-sigs).
/// The older experimental @openssh.com algorithm is incompatible.
class SSHMlDsa44Ed25519PublicKey implements SSHHostKey {
  /// Reads the concatenated ML-DSA-44 and Ed25519 public keys.
  SSHMlDsa44Ed25519PublicKey(this._key) {
    if (_key.length != _params.publicKeyBytes + 32) {
      throw const FormatException('Invalid composite public key length');
    }
  }

  /// Decodes a complete SSH public key blob.
  factory SSHMlDsa44Ed25519PublicKey.decode(Uint8List blob) =>
      SSHMlDsa44Ed25519PublicKey(_decode(blob));

  /// Expand the two independent seeds in the OpenSSH private field.
  factory SSHMlDsa44Ed25519PublicKey.derive(Uint8List seeds) {
    if (seeds.length != 64) {
      throw const FormatException('Invalid composite private key length');
    }
    final (pk, sk) = MlDsa.generateKeyPairSeeded(_params, seeds.sublist(0, 32));
    sk.fillRange(0, sk.length, 0);
    final edKey = ed.SigningKey.fromSeed(seeds.sublist(32));
    return SSHMlDsa44Ed25519PublicKey(
      Uint8List.fromList([...pk, ...edKey.verifyKey.asTypedList]),
    );
  }

  /// Wire name shared by the public key and signature.
  static const type = 'ssh-mldsa44-ed25519';

  /// Wire name for certificates in OpenSSH 10.6 and later.
  static const certificateType = '$type-cert';
  static const _params = DilithiumParams.mlDsa44;
  static final _label =
      Uint8List.fromList('COMPSIG-MLDSA44-Ed25519-SHA512'.codeUnits);

  final Uint8List _key;

  /// Writes the public field inside an OpenSSH private key.
  void writeTo(SSHMessageWriter writer) => writer.writeString(_key);

  static Uint8List _decode(Uint8List blob) {
    final reader = SSHMessageReader(blob);
    if (reader.readUtf8() != type) {
      throw const FormatException('Invalid composite algorithm');
    }
    final bytes = reader.readString();
    if (!reader.isDone) {
      throw const FormatException('Trailing composite data');
    }
    return bytes;
  }

  static Uint8List _encode(Uint8List bytes) => (SSHMessageWriter()
        ..writeUtf8(type)
        ..writeString(bytes))
      .takeBytes();

  @override
  Uint8List encode() => _encode(_key);

  // Both components sign the same M'. SSH's composite context is empty.
  // The ML-DSA operation additionally takes the label as its FIPS 204 context.
  static Uint8List _message(Uint8List data) => Uint8List.fromList([
        ...'CompositeAlgorithmSignatures2025'.codeUnits,
        ..._label,
        0,
        ...SHA512Digest().process(data),
      ]);

  /// Both components must verify against the same message.
  bool verify(Uint8List data, Uint8List signature) {
    final sig = _decode(signature);
    if (sig.length != _params.signatureBytes + 64) return false;
    final message = _message(data);
    return MlDsa.verify(
          _key.sublist(0, _params.publicKeyBytes),
          message,
          sig.sublist(0, _params.signatureBytes),
          _params,
          ctx: _label,
        ) &&
        ed.VerifyKey(_key.sublist(_params.publicKeyBytes)).verify(
          signature: ed.Signature(sig.sublist(_params.signatureBytes)),
          message: message,
        );
  }

  /// Signs with both seeds, using fresh randomness for the ML-DSA component.
  static SSHSignature sign(Uint8List seeds, Uint8List data) {
    final message = _message(data);
    final (_, sk) = MlDsa.generateKeyPairSeeded(_params, seeds.sublist(0, 32));
    try {
      final mlSig = MlDsa.sign(sk, message, _params, ctx: _label);
      final edKey = ed.SigningKey.fromSeed(seeds.sublist(32));
      final edSig = edKey.sign(message).asTypedList.sublist(0, 64);
      return SSHRawSignature(_encode(Uint8List.fromList([...mlSig, ...edSig])));
    } finally {
      sk.fillRange(0, sk.length, 0);
    }
  }
}
