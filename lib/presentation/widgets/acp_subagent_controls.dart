import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../models/acp_subagent_presentation.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'agent_tool_icon.dart';

/// Supplies subagent actions to rows rendered deep in the thread: stopping a
/// child from its header and bringing a linked child's entry into view.
class AcpSubagentActions extends InheritedWidget {
  /// Creates a subagent action scope.
  const AcpSubagentActions({
    required super.child,
    super.key,
    this.onStop,
    this.onOpen,
  });

  /// Sends a stop for the child session with this ID.
  final ValueChanged<String>? onStop;

  /// Brings the entry of the child session with this ID into view.
  final ValueChanged<String>? onOpen;

  /// Returns the nearest subagent action scope, if any.
  static AcpSubagentActions? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AcpSubagentActions>();

  @override
  bool updateShouldNotify(AcpSubagentActions oldWidget) =>
      onStop != oldWidget.onStop || onOpen != oldWidget.onOpen;
}

/// A compact Stop control for one working subagent, labeled by [name].
///
/// Shows a disabled "Stopping…" once a stop was sent. Renders nothing when
/// [stop] is [AcpSubagentStop.unavailable] or there is no handler.
class AcpSubagentStopButton extends StatelessWidget {
  /// Creates a stop control.
  const AcpSubagentStopButton({
    required this.name,
    required this.stop,
    required this.onStop,
    this.surface,
    super.key,
  });

  /// The subagent's human-readable name.
  final String name;

  /// Whether the child can be stopped now.
  final AcpSubagentStop stop;

  /// Sends the stop; null hides the control.
  final VoidCallback? onStop;

  /// Background surface behind the control, used to guarantee WCAG AA contrast.
  final Color? surface;

  @override
  Widget build(BuildContext context) {
    final onStop = this.onStop;
    if (stop == AcpSubagentStop.unavailable || onStop == null) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    final foreground = legibleColor(
      scheme.error,
      background: surface ?? scheme.surface,
    );
    final style = TextButton.styleFrom(
      foregroundColor: foreground,
      minimumSize: const Size(44, 44),
      padding: const EdgeInsets.only(left: 6, right: FluttyTheme.spacingXs),
    );
    if (stop == AcpSubagentStop.stopping) {
      return Semantics(
        container: true,
        label: 'Stopping $name',
        excludeSemantics: true,
        child: TextButton(
          style: style,
          onPressed: null,
          child: const Text('Stopping…'),
        ),
      );
    }
    return Tooltip(
      message: 'Stop $name',
      excludeFromSemantics: true,
      child: Semantics(
        container: true,
        button: true,
        label: 'Stop $name',
        onTap: onStop,
        excludeSemantics: true,
        child: TextButton.icon(
          style: style,
          onPressed: onStop,
          icon: const Icon(Icons.stop_rounded, size: 15),
          label: const Text('Stop'),
        ),
      ),
    );
  }
}

/// A tool call's link to another session, led by its human-readable name.
///
/// A known subagent shows its live state and, when [onOpen] is given, opens
/// its entry. The main agent is a plain label. A session the client does not
/// know stays a plain label with its ID muted after "Session".
class AcpSessionLinkChip extends StatelessWidget {
  /// Creates a session link.
  const AcpSessionLinkChip({required this.link, this.onOpen, super.key});

  /// The linked session.
  final AcpSessionLink link;

  /// Brings the linked subagent's entry into view.
  final ValueChanged<String>? onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    if (!link.isSubagent) {
      final title = link.title;
      return Semantics(
        label: title ?? 'Linked session',
        excludeSemantics: true,
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: title ?? 'Session',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurface,
                ),
              ),
              if (title == null)
                TextSpan(
                  text: ' · ${link.sessionId}',
                  style: AcpChatTypography.monoStyleOf(context)
                      .copyWith(fontSize: 11, color: scheme.onSurfaceVariant),
                ),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    final label = acpSubagentLabel(link.title, link.role);
    final displayName = acpSubagentDisplayTitle(
      label.name,
      agentLabel: link.agentLabel,
    );
    final runtimeText = acpSubagentRuntimeText(
      agentLabel: link.agentLabel,
      modelLabel: link.modelLabel,
    );
    final agentTool = acpSubagentAgentTool(
      providerId: link.agentProviderId,
      agentLabel: link.agentLabel,
    );
    final stateLabel = acpSubagentStateLabel(link.liveState);
    final detail = runtimeText != null
        ? [runtimeText, ?label.role, ?stateLabel].join(' · ')
        : acpSubagentDetail(label, stateLabel);
    final iconColor = link.liveState == 'running'
        ? scheme.primary
        : scheme.onSurfaceVariant;
    final open = onOpen;
    final body = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: FluttyTheme.spacingSm,
        vertical: 6,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (link.agentLabel != null || link.agentProviderId != null)
            AgentToolIcon(
              tool: agentTool,
              toolName: link.agentLabel,
              size: 16,
              color: iconColor,
              fallbackIcon: Icons.account_tree_outlined,
            )
          else
            Icon(Icons.account_tree_outlined, size: 16, color: iconColor),
          const SizedBox(width: FluttyTheme.spacingSm),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail.isNotEmpty)
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: muted,
                  ),
              ],
            ),
          ),
          if (open != null) ...[
            const SizedBox(width: FluttyTheme.spacingXs),
            Icon(Icons.chevron_right, size: 16, color: scheme.onSurfaceVariant),
          ],
        ],
      ),
    );
    return Semantics(
      button: open != null,
      label: [displayName, if (detail.isNotEmpty) detail].join(', '),
      onTap: open == null ? null : () => open(link.sessionId),
      excludeSemantics: true,
      child: Material(
        color: scheme.surfaceContainerHighest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: open == null
            ? body
            : InkWell(onTap: () => open(link.sessionId), child: body),
      ),
    );
  }
}

/// The session links of one tool call, laid out in a wrapping row.
class AcpSessionLinks extends StatelessWidget {
  /// Creates the links row.
  const AcpSessionLinks({required this.links, super.key});

  /// Links in content order.
  final List<AcpSessionLink> links;

  @override
  Widget build(BuildContext context) {
    final onOpen = AcpSubagentActions.maybeOf(context)?.onOpen;
    return Wrap(
      spacing: FluttyTheme.spacingSm,
      runSpacing: FluttyTheme.spacingXs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final link in links)
          AcpSessionLinkChip(
            key: ValueKey('acp-session-link-${link.sessionId}'),
            link: link,
            onOpen: link.isSubagent ? onOpen : null,
          ),
      ],
    );
  }
}
