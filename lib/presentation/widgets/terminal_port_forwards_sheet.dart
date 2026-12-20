import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/port_forward_repository.dart';
import '../../domain/models/port_forward_type.dart';
import '../../domain/services/port_forward_runtime_service.dart';
import '../../domain/services/socks_browser_proxy_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/entity_list_providers.dart';
import '../screens/port_forward_browser_screen.dart';
import 'brand_empty_state.dart';
import 'brand_error_state.dart';
import 'brand_list_skeleton.dart';
import 'host_port_forward_editor_sheet.dart';
import 'terminal_overlay_focus.dart';

/// Opens live port-forward controls for the current terminal connection.
///
/// [onLinkHoldEnded] runs when the user ends the forwarding hold a link
/// placed on the host, by starting detection or switching it here.
Future<void> showTerminalPortForwardsSheet({
  required BuildContext context,
  required int hostId,
  required int connectionId,
  required SshSession session,
  required Future<void> Function(ActiveTunnelInfo tunnel) onOpenInBrowser,
  VoidCallback? onLinkHoldEnded,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  useSafeArea: true,
  requestFocus: terminalOverlayRouteRequestFocus(context),
  builder: (context) => DraggableScrollableSheet(
    initialChildSize: 0.68,
    minChildSize: 0.42,
    maxChildSize: 0.9,
    expand: false,
    builder: (context, scrollController) => _TerminalPortForwardsSheet(
      hostId: hostId,
      connectionId: connectionId,
      session: session,
      onOpenInBrowser: onOpenInBrowser,
      onLinkHoldEnded: onLinkHoldEnded,
      scrollController: scrollController,
    ),
  ),
);

class _TerminalPortForwardsSheet extends ConsumerStatefulWidget {
  const _TerminalPortForwardsSheet({
    required this.hostId,
    required this.connectionId,
    required this.session,
    required this.onOpenInBrowser,
    required this.scrollController,
    this.onLinkHoldEnded,
  });

  final int hostId;
  final int connectionId;
  final SshSession session;
  final Future<void> Function(ActiveTunnelInfo tunnel) onOpenInBrowser;
  final VoidCallback? onLinkHoldEnded;
  final ScrollController scrollController;

  @override
  ConsumerState<_TerminalPortForwardsSheet> createState() =>
      _TerminalPortForwardsSheetState();
}

class _TerminalPortForwardsSheetState
    extends ConsumerState<_TerminalPortForwardsSheet> {
  final Set<int> _pendingPortForwardIds = {};
  bool _isUpdatingAutoForwardPorts = false;

  @override
  Widget build(BuildContext context) {
    final portForwards = ref.watch(portForwardsForHostProvider(widget.hostId));
    final activeSessionStates = ref.watch(activeSessionsProvider);
    final autoForwardPorts = ref.watch(
      hostByIdProvider(widget.hostId)
          .select((host) => host.asData?.value?.autoForwardPorts),
    );
    final isConnected =
        activeSessionStates[widget.connectionId] ==
        SshConnectionState.connected;
    final activeTunnels = {
      for (final tunnel in widget.session.activeTunnels)
        tunnel.portForwardId: tunnel,
    };
    final sessions = ref.read(activeSessionsProvider.notifier);
    final automaticGroups = <bool, List<ActiveTunnelInfo>>{true: [], false: []};
    for (final connectionId in sessions.getConnectionsForHost(widget.hostId)) {
      final tunnels = connectionId == widget.connectionId
          ? activeTunnels.values
          : sessions.getSession(connectionId)?.activeTunnels ?? const [];
      for (final tunnel in tunnels) {
        if (tunnel.isAutomatic) {
          automaticGroups[tunnel.isShellRelated]!.add(tunnel);
        }
      }
    }
    automaticGroups.removeWhere((_, tunnels) => tunnels.isEmpty);
    for (final tunnels in automaticGroups.values) {
      tunnels.sort(
        (left, right) => left.remotePort.compareTo(right.remotePort),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            0,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Port Forwards',
                      style: FluttyTheme.displayMono(
                        fontSize: 18,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingXs),
                    Text(
                      'Live controls for this host',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (!isConnected)
          Container(
            width: double.infinity,
            color: Theme.of(context).colorScheme.errorContainer,
            padding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: FluttyTheme.spacingSm,
            ),
            child: Row(
              children: [
                Icon(
                  Icons.link_off_rounded,
                  size: 18,
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    'Connection closed. Reconnect to change live forwards.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
        _buildAutoForwardToggle(
          context,
          autoForwardPorts: autoForwardPorts,
          hasAutomaticTunnels: automaticGroups.isNotEmpty,
          isConnected: isConnected,
          // A link-opened connection keeps detection off until the user
          // starts it, even though the host setting is on.
          isHeld:
              (autoForwardPorts ?? false) &&
              sessions.isForwardingHeldForConnection(
                widget.hostId,
                widget.connectionId,
              ),
        ),
        const Divider(height: 1),
        Expanded(
          child: portForwards.when(
            loading: () => const BrandListSkeleton(rowCount: 4),
            error: (_, _) => BrandErrorState(
              title: 'couldn’t load forwards',
              message: 'Saved forwards for this host didn’t load.',
              onRetry: () =>
                  ref.invalidate(portForwardsForHostProvider(widget.hostId)),
            ),
            data: (forwards) {
              if (forwards.isEmpty && automaticGroups.isEmpty) {
                return _buildEmptyState(context);
              }
              return _buildForwardList(
                context,
                forwards: forwards,
                automaticGroups: automaticGroups,
                activeTunnels: activeTunnels,
                isConnected: isConnected,
              );
            },
          ),
        ),
        if ((portForwards.asData?.value.isNotEmpty ?? false) ||
            automaticGroups.isNotEmpty) ...[
          const Divider(height: 1),
          SafeArea(
            top: false,
            minimum: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _openEditor,
                icon: const Icon(Icons.add),
                label: const Text('Add Forward'),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildAutoForwardToggle(
    BuildContext context, {
    required bool? autoForwardPorts,
    required bool hasAutomaticTunnels,
    required bool isConnected,
    required bool isHeld,
  }) {
    final theme = Theme.of(context);
    final isEnabled = autoForwardPorts ?? false;
    final toggle = SwitchListTile.adaptive(
      key: const Key('terminal-auto-forward-ports-switch'),
      dense: true,
      secondary: _isUpdatingAutoForwardPorts
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(
              isHeld ? Icons.pause_circle_outline : Icons.radar_rounded,
              color: isEnabled && !isHeld
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
            ),
      title: const Text('Detect open ports'),
      subtitle: Text(
        isHeld
            ? 'Paused because a link opened this host'
            : switch ((isEnabled, isConnected, hasAutomaticTunnels)) {
                (false, _, _) =>
                  'Automatically proxy new remote listeners on this host',
                (true, false, _) =>
                  'Will watch for new remote listeners once connected',
                (true, true, true) =>
                  'Proxying new remote listeners while connected',
                (true, true, false) =>
                  'Watching this host for new remote listeners',
              },
        style: theme.textTheme.bodySmall,
      ),
      value: isEnabled,
      onChanged: autoForwardPorts == null || _isUpdatingAutoForwardPorts
          ? null
          : (enabled) => unawaited(_setAutoForwardPorts(enabled: enabled)),
    );
    if (!isHeld) return toggle;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        toggle,
        Padding(
          padding: const EdgeInsets.only(
            right: FluttyTheme.spacingSm,
            bottom: FluttyTheme.spacingXs,
          ),
          child: TextButton.icon(
            key: const Key('terminal-auto-forward-ports-resume'),
            style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
            onPressed: _isUpdatingAutoForwardPorts
                ? null
                : () => unawaited(_resumeAutoForwardPorts()),
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: const Text('Start detection'),
          ),
        ),
      ],
    );
  }

  /// Ends a link-opened connection's hold so detection runs as configured.
  Future<void> _resumeAutoForwardPorts() async {
    final sessions = ref.read(activeSessionsProvider.notifier);
    final onLinkHoldEnded = widget.onLinkHoldEnded;
    setState(() => _isUpdatingAutoForwardPorts = true);
    try {
      await sessions.startForwardingForConnection(
        widget.hostId,
        widget.connectionId,
      );
      onLinkHoldEnded?.call();
      if (mounted) {
        _showMessage('Detecting open ports on this host.');
      }
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'port forwards',
          context: ErrorDescription(
            'while starting held automatic port forwarding for a host',
          ),
        ),
      );
      if (mounted) {
        _showMessage('Could not start automatic port detection.');
      }
    } finally {
      if (mounted) {
        setState(() => _isUpdatingAutoForwardPorts = false);
      }
    }
  }

  Future<void> _setAutoForwardPorts({required bool enabled}) async {
    if (_isUpdatingAutoForwardPorts) {
      return;
    }
    // Captured before the first await so dismissing the sheet mid-save still
    // applies the change to live sessions.
    final hostId = widget.hostId;
    final connectionId = widget.connectionId;
    final hostRepository = ref.read(hostRepositoryProvider);
    final sessions = ref.read(activeSessionsProvider.notifier);
    final onLinkHoldEnded = widget.onLinkHoldEnded;
    setState(() => _isUpdatingAutoForwardPorts = true);
    try {
      final updated = await hostRepository.setAutoForwardPorts(
        hostId,
        enabled: enabled,
      );
      if (!updated) {
        if (mounted) {
          _showMessage('Could not update automatic port detection.');
        }
        return;
      }
      // Turning detection off changes the saved preference. It grants
      // no permission to start the connection's saved forwards.
      if (enabled &&
          sessions.getConnectionsForHost(hostId).contains(connectionId)) {
        await sessions.startForwardingForConnection(hostId, connectionId);
        onLinkHoldEnded?.call();
      } else {
        // Also applies if the displayed connection closed during the save.
        await sessions.reconfigureAutomaticPortForwardingForHost(hostId);
      }
      if (mounted) {
        _showMessage(
          enabled
              ? 'Detecting open ports on this host.'
              : 'Stopped detecting open ports on this host.',
        );
      }
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'port forwards',
          context: ErrorDescription(
            'while changing automatic port forwarding for a host',
          ),
        ),
      );
      if (mounted) {
        _showMessage('Could not update automatic port detection.');
      }
    } finally {
      if (mounted) {
        setState(() => _isUpdatingAutoForwardPorts = false);
      }
    }
  }

  Widget _buildEmptyState(BuildContext context) => Center(
    child: SingleChildScrollView(
      controller: widget.scrollController,
      padding: const EdgeInsets.all(FluttyTheme.spacingLg),
      child: BrandEmptyState(
        title: 'no forwards for this host',
        message: 'Add a rule, then start it without leaving the terminal.',
        primaryLabel: 'Add Forward',
        onPrimary: _openEditor,
      ),
    ),
  );

  Widget _buildForwardList(
    BuildContext context, {
    required List<PortForward> forwards,
    required Map<bool, List<ActiveTunnelInfo>> automaticGroups,
    required Map<int, ActiveTunnelInfo> activeTunnels,
    required bool isConnected,
  }) => ListView(
    controller: widget.scrollController,
    padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingSm),
    children: [
      for (final group in automaticGroups.entries) ...[
        _buildGroupLabel(
          context,
          group.key ? 'This saved host' : 'Shared host services',
        ),
        for (final tunnel in group.value) ...[
          _buildAutomaticForwardRow(context, tunnel),
          const Divider(height: 1),
        ],
      ],
      if (forwards.isNotEmpty) ...[
        if (automaticGroups.isNotEmpty)
          _buildGroupLabel(context, 'Saved forwards'),
        for (var index = 0; index < forwards.length; index++) ...[
          _buildForwardRow(
            context,
            forwards[index],
            activeTunnel: activeTunnels[forwards[index].id],
            isConnected: isConnected,
          ),
          if (index < forwards.length - 1) const Divider(height: 1),
        ],
      ],
    ],
  );

  Widget _buildGroupLabel(BuildContext context, String label) => Padding(
    padding: const EdgeInsets.fromLTRB(
      FluttyTheme.spacingMd,
      FluttyTheme.spacingSm,
      FluttyTheme.spacingMd,
      FluttyTheme.spacingXs,
    ),
    child: Text(
      label.toLowerCase(),
      style: FluttyTheme.displayMono(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Widget _buildAutomaticForwardRow(
    BuildContext context,
    ActiveTunnelInfo tunnel,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final proxyHost = tunnel.browserHost ?? tunnel.localHost;
    final proxyPort = tunnel.browserPort ?? tunnel.localPort;
    final endpoint = '$proxyHost:$proxyPort';
    final canOpenInBrowser =
        tunnel.browserHost != null && tunnel.browserPort != null;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingXs,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingXs,
      ),
      leading: Icon(Icons.radar_rounded, color: colorScheme.primary),
      onTap: canOpenInBrowser
          ? () => unawaited(widget.onOpenInBrowser(tunnel))
          : null,
      title: Text(
        'Port ${tunnel.remotePort}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: FluttyTheme.monoStyle.copyWith(
          color: colorScheme.onSurface,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(
        '${tunnel.remoteHost}:${tunnel.remotePort} → $endpoint\n'
        '${tunnel.isShellRelated ? 'Started from this saved host' : 'Shared host service (Docker/background)'}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: FluttyTheme.monoStyle.copyWith(
          fontSize: 11,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (canOpenInBrowser)
            ExcludeSemantics(
              child: Icon(
                Icons.open_in_browser_rounded,
                size: 20,
                color: colorScheme.primary,
              ),
            ),
          IconButton(
            tooltip: 'Copy $endpoint',
            onPressed: () => _copyAutomaticEndpoint(endpoint),
            icon: const Icon(Icons.copy_rounded),
          ),
        ],
      ),
    );
  }

  Future<void> _copyAutomaticEndpoint(String endpoint) async {
    await Clipboard.setData(ClipboardData(text: endpoint));
    if (mounted) {
      _showMessage('Copied $endpoint');
    }
  }

  Widget _buildForwardRow(
    BuildContext context,
    PortForward portForward, {
    required ActiveTunnelInfo? activeTunnel,
    required bool isConnected,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isActive = activeTunnel != null;
    final isPending = _pendingPortForwardIds.contains(portForward.id);
    final isLocal = portForward.forwardType == 'local';
    final isDynamic = isDynamicPortForwardType(portForward.forwardType);
    final socksSupport = isDynamic
        ? ref.watch(socksBrowserRoutingSupportProvider).asData?.value
        : null;
    // A stopped SOCKS rule browses too: the browser starts the forward and
    // stops it again on close, as from the Port Forwards list.
    final canOpenInBrowser = isDynamic
        ? socksSupport?.isSupported ?? false
        : isLocal &&
              activeTunnel?.browserHost != null &&
              activeTunnel?.browserPort != null;
    final endpoint = isDynamic
        ? '${dynamicPortForwardListenerLabel(activeTunnel?.localPort ?? portForward.localPort)}'
              ' · SOCKS5 via host'
        : isLocal
        ? '${portForward.localHost}:${portForward.localPort} → '
              '${portForward.remoteHost}:${portForward.remotePort}'
        : '${portForward.remoteHost}:${portForward.remotePort} → '
              '${portForward.localHost}:${portForward.localPort}';
    final socksNote = socksSupport?.forwardRowNote;

    return Semantics(
      button: canOpenInBrowser,
      label: canOpenInBrowser
          ? (isDynamic
                ? 'Browse through ${portForward.name} in the in-app browser'
                : 'Open ${portForward.name} in the in-app browser')
          : null,
      child: InkWell(
        onTap: canOpenInBrowser
            ? () => unawaited(
                isDynamic
                    ? _openSocksBrowser(portForward)
                    : widget.onOpenInBrowser(activeTunnel!),
              )
            : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
          ),
          child: Row(
            children: [
              Icon(
                isDynamic
                    ? Icons.hub_outlined
                    : isLocal
                    ? Icons.arrow_forward_rounded
                    : Icons.arrow_back_rounded,
                color: isActive
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: FluttyTheme.spacingMd),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      portForward.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: FluttyTheme.spacingXs),
                    Text(
                      endpoint,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 11,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingXs),
                    Text(
                      [
                        if (isActive) 'Active now' else 'Stopped',
                        if (portForward.autoStart) 'Auto-start',
                      ].join(' • '),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: isActive
                            ? colorScheme.primary
                            : colorScheme.onSurfaceVariant,
                        fontWeight: isActive ? FontWeight.w600 : null,
                      ),
                    ),
                    if (socksNote != null) ...[
                      const SizedBox(height: FluttyTheme.spacingXs),
                      Text(
                        socksNote,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Edit ${portForward.name}',
                onPressed: () => _openEditor(existing: portForward),
                icon: const Icon(Icons.edit_outlined),
              ),
              SizedBox(
                width: 52,
                height: 48,
                child: Center(
                  child: isPending
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Semantics(
                          label: isActive
                              ? 'Stop ${portForward.name}'
                              : 'Start ${portForward.name}',
                          toggled: isActive,
                          child: Switch(
                            key: Key('port-forward-switch-${portForward.id}'),
                            value: isActive,
                            onChanged: !isConnected
                                ? null
                                : (enabled) => _setForwardActive(
                                    portForward,
                                    enabled: enabled,
                                  ),
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _setForwardActive(
    PortForward portForward, {
    required bool enabled,
  }) async {
    if (_pendingPortForwardIds.contains(portForward.id)) {
      return;
    }
    setState(() => _pendingPortForwardIds.add(portForward.id));

    try {
      if (enabled) {
        final started = await startSavedPortForward(
          session: widget.session,
          portForward: portForward,
          readCurrent: ref.read(portForwardRepositoryProvider).getById,
        );
        if (!started && mounted) {
          _showMessage(
            'Could not start "${portForward.name}". Check the configured ports.',
          );
        }
      } else {
        await widget.session.stopForward(portForward.id);
      }
    } on Exception catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'port forwards',
          context: ErrorDescription('while changing a live port forward'),
        ),
      );
      if (mounted) {
        _showMessage('Could not update "${portForward.name}". Try again.');
      }
    } finally {
      if (mounted) {
        setState(() => _pendingPortForwardIds.remove(portForward.id));
      }
    }
  }

  Future<void> _openSocksBrowser(PortForward portForward) =>
      openSocksForwardBrowser(
        context,
        portForward: portForward,
        hostLabel: ref
            .read(hostByIdProvider(widget.hostId))
            .asData
            ?.value
            ?.label,
      );

  Future<void> _openEditor({PortForward? existing}) async {
    final result = await showHostPortForwardEditorSheet(
      context: context,
      hostId: widget.hostId,
      existing: existing,
      preferredConnectionId: widget.connectionId,
      requestFocus: terminalOverlayRouteRequestFocus(context),
    );
    if (result != null && mounted) {
      _showMessage(result.message);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
