import 'dart:convert';
import 'dart:typed_data';

import 'package:monkeyssh/domain/services/host_key_verification.dart';

/// [value] as SSH writes an unsigned 32-bit number.
Uint8List sshUint32(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value);

/// [bytes] as an SSH string, with its length in front.
Uint8List sshString(List<int> bytes) =>
    Uint8List.fromList([...sshUint32(bytes.length), ...bytes]);

/// The Ed25519 host key [keyData] as a server sends it.
Uint8List ed25519HostKeyBlob(List<int> keyData) => Uint8List.fromList([
  ...sshString(utf8.encode('ssh-ed25519')),
  ...sshString(keyData),
]);

/// The Ed25519 host key [keyData] of the server at [hostname] and [port].
VerifiedHostKey ed25519VerifiedHostKey(
  String hostname,
  int port,
  List<int> keyData,
) => VerifiedHostKey(
  hostname: hostname,
  port: port,
  keyType: 'ssh-ed25519',
  hostKeyBytes: ed25519HostKeyBlob(keyData),
);
