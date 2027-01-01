import 'package:dartssh2/dartssh2.dart';

/// Restrict both the initial exchange and rekeys for a strict host.
const postQuantumAlgorithms = SSHAlgorithms(
  kex: [SSHKexType.mlkem768x25519],
  hostkey: [SSHHostkeyType.mlDsa44Ed25519],
);

/// A snapshot of the endpoint's negotiated transport and accepted factors.
/// Contains no credentials, key material, addresses, or user identifiers.
typedef SshSecurity = ({
  SSHNegotiatedAlgorithms transport,
  List<String> authentication,
});

/// Reads the actual connection only after successful authentication.
SshSecurity? sshSecurityOf(SSHClient client) {
  final transport = client.negotiatedAlgorithms;
  final authentication = client.authenticationMethods;
  if (transport == null || authentication == null) return null;
  return (transport: transport, authentication: authentication);
}

/// Never count an unsigned key probe or an empty list as a hybrid login.
extension PostQuantumSecurity on SshSecurity {
  /// Whether all three steps used the hybrid SSH algorithms.
  bool get isPostQuantum =>
      transport.keyExchange == SSHKexType.mlkem768x25519.name &&
      transport.hostKey == SSHHostkeyType.mlDsa44Ed25519.name &&
      authentication.isNotEmpty &&
      authentication.every(
        (name) => name == SSHHostkeyType.mlDsa44Ed25519.name,
      );
}
