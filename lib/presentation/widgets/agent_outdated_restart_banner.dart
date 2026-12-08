import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/agent_outdated_restart.dart';
import 'acp_floating_surface.dart';
import 'acp_tool_chrome.dart' show AcpCardMetrics;
import 'acp_turn_recovery_banner.dart' show AcpNoticeLayout;

/// Gentle, dismissible inline notice offering to restart an idle, resumable
/// agent window so it runs the newer version installed on the host.
class AgentOutdatedRestartBanner extends StatelessWidget {
  /// Creates an outdated-agent restart banner.
  const AgentOutdatedRestartBanner({
    required this.offer,
    required this.onRestart,
    required this.onDismiss,
    this.restarting = false,
    super.key,
  });

  /// Details of the outdated agent and installed version.
  final AgentOutdatedRestartOffer offer;

  /// Restarts the session with the currently installed version.
  final VoidCallback onRestart;

  /// Hides this offer for the current window and version pair.
  final VoidCallback onDismiss;

  /// Whether a restart is currently in progress.
  final bool restarting;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bodyStyle = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurface,
    );
    final versionStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: bodyStyle?.fontSize ?? 12,
      fontWeight: FontWeight.w600,
      color: scheme.onSurface,
    );
    final mutedStyle = bodyStyle?.copyWith(color: scheme.onSurfaceVariant);

    final message = restarting
        ? Text('Restarting ${offer.agentLabel}…', style: bodyStyle)
        : Text.rich(
            TextSpan(
              style: bodyStyle,
              children: [
                TextSpan(text: '${offer.agentLabel} '),
                TextSpan(text: offer.installedVersion, style: versionStyle),
                const TextSpan(text: ' is installed '),
                TextSpan(text: '(running ', style: mutedStyle),
                TextSpan(
                  text: offer.runningVersion,
                  style: versionStyle.copyWith(color: scheme.onSurfaceVariant),
                ),
                TextSpan(text: ').', style: mutedStyle),
              ],
            ),
          );

    final icon = restarting
        ? SizedBox.square(
            dimension: 15,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: scheme.onSurfaceVariant,
            ),
          )
        : Icon(
            Icons.restart_alt_rounded,
            size: AcpCardMetrics.leadingExtent,
            color: scheme.onSurfaceVariant,
          );

    return Semantics(
      container: true,
      liveRegion: true,
      child: AcpFloatingSurface(
        surfaceKey: const ValueKey('agent-outdated-restart-banner'),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(
            start: AcpCardMetrics.inset,
            top: FluttyTheme.spacingXs,
            bottom: FluttyTheme.spacingXs,
          ),
          child: AcpNoticeLayout(
            icon: icon,
            message: message,
            actionLabels: const ['Restart'],
            actions: [
              TextButton(
                key: const ValueKey('agent-outdated-restart-action'),
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 44),
                  foregroundColor: scheme.onSurface,
                  textStyle: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                onPressed: restarting ? null : onRestart,
                child: const Text('Restart'),
              ),
              IconButton(
                key: const ValueKey('agent-outdated-restart-dismiss'),
                tooltip: 'Dismiss',
                padding: const EdgeInsetsDirectional.only(
                  start:
                      44 - AcpCardMetrics.disclosureSize - AcpCardMetrics.inset,
                  end: AcpCardMetrics.inset,
                ),
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsetsDirectional.only(
                    start:
                        44 -
                        AcpCardMetrics.disclosureSize -
                        AcpCardMetrics.inset,
                    end: AcpCardMetrics.inset,
                  ),
                ),
                icon: Icon(
                  Icons.close,
                  size: AcpCardMetrics.disclosureSize,
                  color: scheme.onSurfaceVariant,
                ),
                onPressed: restarting ? null : onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
