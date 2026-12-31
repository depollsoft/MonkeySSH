import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/services/ssh_security.dart';

/// Negotiated algorithms for one SSH connection, separate from any jumps.
class SshSecurityDetails extends StatelessWidget {
  /// Shows the destination, or a numbered jump counted from the destination.
  const SshSecurityDetails({required this.security, this.jump, super.key});

  /// Snapshot taken when the user opened connection details.
  final SshSecurity security;

  /// The immediately preceding jump is 1.
  final int? jump;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final transport = security.transport;
    final hybrid = security.isPostQuantum;
    final sameCipher =
        transport.clientCipher == transport.serverCipher &&
        transport.clientMac == transport.serverMac;

    Widget algorithm(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 2),
          SelectableText(
            value,
            style: FluttyTheme.monoStyle.copyWith(
              fontSize: 14,
              color: colors.onSurface,
            ),
          ),
        ],
      ),
    );

    String cipher(String name, String? mac) =>
        mac == null ? name : '$name · $mac';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 32),
        Row(
          children: [
            Icon(
              Icons.shield_outlined,
              size: 20,
              color: colors.onPrimaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                jump == null ? 'SSH security' : 'Jump host $jump',
                style: theme.textTheme.titleMedium,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          hybrid
              ? 'Post-quantum key exchange and authentication'
              : transport.keyExchange == postQuantumAlgorithms.kex.single.name
              ? 'Post-quantum key exchange'
              : 'Classical key exchange',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: hybrid ? colors.onPrimaryContainer : colors.onSurfaceVariant,
          ),
        ),
        algorithm('Key exchange', transport.keyExchange),
        algorithm('Server key', transport.hostKey),
        algorithm('Your login', security.authentication.join(' + ')),
        if (sameCipher)
          algorithm(
            'Encryption · both directions',
            cipher(transport.clientCipher, transport.clientMac),
          )
        else ...[
          algorithm(
            'Encryption · sent',
            cipher(transport.clientCipher, transport.clientMac),
          ),
          algorithm(
            'Encryption · received',
            cipher(transport.serverCipher, transport.serverMac),
          ),
        ],
      ],
    );
  }
}
