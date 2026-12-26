import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/database/database.dart';
import '../../domain/models/port_forward_type.dart';

/// Compact label for a rule's direction and endpoints, listener first, such
/// as `R 127.0.0.1:9000 → localhost:3000`.
String portForwardEndpointLabel(PortForward portForward) {
  final local = '${portForward.localHost}:${portForward.localPort}';
  final remote = '${portForward.remoteHost}:${portForward.remotePort}';
  return switch (portForward.forwardType) {
    dynamicPortForwardType =>
      'D ${dynamicPortForwardListenerLabel(portForward.localPort)} · '
          'SOCKS5 via host',
    localPortForwardType => 'L $local → $remote',
    _ => 'R $remote → $local',
  };
}

/// Confirms exposing a listener beyond its loopback interface.
Future<bool> confirmPortForwardExposure({
  required BuildContext context,
  required String host,
  required bool isRemote,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(
        isRemote ? 'Expose remote port forward?' : 'Expose port forward?',
      ),
      content: Text(
        isRemote
            ? 'Binding the remote listener to $host may make this forward '
                  'reachable from other devices that can access the SSH host.'
            : 'Binding to $host may make this forward reachable from other '
                  'devices on your local network.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Allow'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Forward direction controls shared by both editors.
class PortForwardTypeField extends StatelessWidget {
  /// Creates the direction selector.
  const PortForwardTypeField({
    required this.value,
    required this.onChanged,
    super.key,
  });

  /// Current direction.
  final String value;

  /// Updates the draft, or disables editing when null.
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Forward Type',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
      const SizedBox(height: 8),
      SegmentedButton<String>(
        segments: const [
          ButtonSegment(
            value: localPortForwardType,
            label: Text('Local'),
            icon: Icon(Icons.arrow_forward),
          ),
          ButtonSegment(
            value: remotePortForwardType,
            label: Text('Remote'),
            icon: Icon(Icons.arrow_back),
          ),
          ButtonSegment(
            value: dynamicPortForwardType,
            label: Text('SOCKS'),
            icon: Icon(Icons.hub_outlined),
          ),
        ],
        selected: {value},
        onSelectionChanged: onChanged == null
            ? null
            : (selected) => onChanged!(selected.first),
      ),
      const SizedBox(height: 8),
      Text(
        switch (value) {
          localPortForwardType => 'Forward local port to remote host',
          dynamicPortForwardType =>
            'SOCKS5 proxy: any address, reached and resolved from the host',
          _ => 'Forward remote port to local host',
        },
        // Muted Steel, the secondary-text token; the border colour
        // (`outline`) is far below AA for text.
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );
}

/// Local listener port for a SOCKS (dynamic) forward.
///
/// The listener always binds IPv4 loopback, so only the port is editable. An
/// empty port lets the system pick a free one each time the forward starts.
class SocksPortField extends StatelessWidget {
  /// Creates the port field.
  const SocksPortField({
    required this.portController,
    this.enabled = true,
    this.compact = false,
    super.key,
  });

  /// Draft port; empty means automatic.
  final TextEditingController portController;

  /// Whether the field is editable.
  final bool enabled;

  /// Uses outlined fields to match the compact sheet.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Listener', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        TextFormField(
          controller: portController,
          enabled: enabled,
          decoration: InputDecoration(
            labelText: 'Port on $dynamicPortForwardBindHost',
            hintText: 'Automatic',
            helperText:
                'Leave empty to pick a free port. Only this device can '
                'connect, and any app on it can use the proxy while it runs.',
            helperMaxLines: 3,
            border: compact ? const OutlineInputBorder() : null,
          ),
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          textInputAction: TextInputAction.done,
          validator: (value) {
            if (value == null || value.isEmpty) {
              return null;
            }
            final port = int.tryParse(value);
            if (port == null || port < 1 || port > 65535) {
              return compact
                  ? 'Invalid port (1-65535)'
                  : 'Port must be between 1 and 65535';
            }
            return null;
          },
        ),
      ],
    );
  }
}

/// Host and port fields for one forwarding endpoint.
class PortForwardEndpointFields extends StatelessWidget {
  /// Creates an endpoint row, preserving the sheet's compact field styling.
  const PortForwardEndpointFields({
    required this.label,
    required this.hostController,
    required this.portController,
    required this.hostHint,
    required this.portHint,
    this.enabled = true,
    this.compact = false,
    this.portInputAction = TextInputAction.next,
    super.key,
  });

  /// Endpoint label.
  final String label;

  /// Draft host.
  final TextEditingController hostController;

  /// Draft port.
  final TextEditingController portController;

  /// Example host.
  final String hostHint;

  /// Example port.
  final String portHint;

  /// Whether the fields are editable.
  final bool enabled;

  /// Uses outlined fields and compact spacing for the sheet.
  final bool compact;

  /// Keyboard action for the port.
  final TextInputAction portInputAction;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            flex: 2,
            child: TextFormField(
              controller: hostController,
              enabled: enabled,
              decoration: InputDecoration(
                labelText: 'Host',
                hintText: hostHint,
                border: compact ? const OutlineInputBorder() : null,
              ),
              textInputAction: compact ? null : TextInputAction.next,
              validator: (value) =>
                  value == null || value.trim().isEmpty ? 'Required' : null,
            ),
          ),
          SizedBox(width: compact ? 12 : 16),
          Expanded(
            child: TextFormField(
              controller: portController,
              enabled: enabled,
              decoration: InputDecoration(
                labelText: 'Port',
                hintText: portHint,
                border: compact ? const OutlineInputBorder() : null,
              ),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              textInputAction: compact ? null : portInputAction,
              validator: (value) {
                if (value == null || value.isEmpty) {
                  return compact ? 'Required' : 'Please enter a port';
                }
                final port = int.tryParse(value);
                if (port == null || port < 1 || port > 65535) {
                  return compact
                      ? 'Invalid port (1-65535)'
                      : 'Port must be between 1 and 65535';
                }
                return null;
              },
            ),
          ),
        ],
      ),
    ],
  );
}
