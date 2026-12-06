import 'package:dartssh2/src/algorithm/ssh_cipher_type.dart';

/// The default cipher preference on the Dart VM, ordered by speed and
/// Terrapin resilience.
///
/// This vendored fork uses `FastAesGcm` on non-Windows Dart VM targets and
/// Windows CNG on Windows, making AES-GCM faster than ChaCha20-Poly1305 on
/// every native platform while avoiding CVE-2023-48795 exposure against peers
/// that do not advertise strict KEX.
List<SSHCipherType> defaultCipherTypes() => _aesGcmFirst;

const _aesGcmFirst = [
  SSHCipherType.aes256gcm,
  SSHCipherType.aes128gcm,
  SSHCipherType.chacha20poly1305,
  SSHCipherType.aes256ctr,
  SSHCipherType.aes128ctr,
];
