/// The "waiting on you" section at the top of the Connections tab.
///
/// Lists every native agent session, on any connected host, that is blocked
/// until the user answers: a permission request, a question, a sign-in, or a
/// request the host reports for a session with no attached client. Each row
/// opens that exact session, where the request is shown with its full tool
/// details. Answers are never given from this list.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/connection_attention_provider.dart';
import 'acp_session_presentation.dart';
import 'agent_tool_icon.dart';
import 'attention_presentation.dart';
import 'mux_window_status_badge.dart';

/// Opens a route for a waiting row.
typedef WaitingOnYouOpener = void Function(
  BuildContext context,
  String location,
);

void _pushLocation(BuildContext context, String location) {
  unawaited(GoRouter.of(context).push<void>(location));
}

/// Section listing native sessions waiting on the user. Renders nothing when
/// no session is waiting or the surface is offstage.
class ConnectionsWaitingSection extends ConsumerStatefulWidget {
  /// Creates the section.
  const ConnectionsWaitingSection({
    this.onOpen = _pushLocation,
    this.onShowAll,
    this.now,
    super.key,
  });

  /// Navigates to a row's session.
  final WaitingOnYouOpener onOpen;

  /// When supplied, show only the highest-priority request with a path to
  /// the full queue. Both layouts use the same resolver at tap time.
  final VoidCallback? onShowAll;

  /// Clock override for tests.
  final DateTime Function()? now;

  @override
  ConsumerState<ConnectionsWaitingSection> createState() =>
      _ConnectionsWaitingSectionState();
}

class _ConnectionsWaitingSectionState
    extends ConsumerState<ConnectionsWaitingSection> {
  Timer? _ageTicker;
  List<WaitingOnYouItem> _items = const <WaitingOnYouItem>[];
  AcpSessionKey? _opening;

  /// Resolves the owning connection and MonkeyMux window at tap time so every
  /// waiting row lands inside the right connection and MonkeyMux window.
  Future<void> _open(WaitingOnYouItem item) async {
    if (_opening != null) return;
    final sessionsNotifier = ref.read(activeSessionsProvider.notifier);
    final candidateSessions = ref
        .read(activeSessionsProvider)
        .keys
        .map(sessionsNotifier.getSession)
        .whereType<SshSession>()
        .where(
          (session) => session.hostId == item.key.hostId && !session.isClosing,
        )
        .toList();
    if (candidateSessions.isEmpty) {
      widget.onOpen(context, item.terminalLocation());
      return;
    }
    setState(() => _opening = item.key);
    try {
      final location = await resolveWaitingOnYouLocation(
        item,
        sessions: candidateSessions,
        listWindows: (session, workspace) =>
            ref.read(monkeyMuxServiceProvider).listWindows(session, workspace),
      );
      // The lookup takes a round trip; if the user moved on meanwhile, do
      // not push a terminal over wherever they went.
      if (mounted && attentionSurfaceVisible(context)) {
        widget.onOpen(context, location);
      }
    } finally {
      if (mounted) setState(() => _opening = null);
    }
  }

  @override
  void dispose() {
    _ageTicker?.cancel();
    super.dispose();
  }

  /// Keeps "5m ago" labels honest while rows are on screen.
  void _syncAgeTicker({required bool active}) {
    if (!active) {
      _ageTicker?.cancel();
      _ageTicker = null;
      return;
    }
    _ageTicker ??= Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    // Under a dialog or a covering route, keep the last rows without polling
    // so nothing moves behind it.
    final visible = attentionSurfaceVisible(context);
    if (visible) _items = ref.watch(waitingOnYouProvider).items;
    final items = _items;
    _syncAgeTicker(active: visible && items.isNotEmpty);
    if (items.isEmpty) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final now = widget.now?.call() ?? DateTime.now();
    if (widget.onShowAll case final showAll?) {
      final item = items.first;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
        child: Material(
          color: scheme.surfaceContainerHighest,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: scheme.outline),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WaitingOnYouRow(
                key: const ValueKey('hosts-top-request'),
                item: item,
                now: now,
                opening: _opening == item.key,
                onOpen: () => unawaited(_open(item)),
              ),
              if (items.length > 1) ...[
                const Divider(height: 1),
                TextButton(
                  onPressed: showAll,
                  child: Text('View all ${items.length} requests'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Padding(
      key: const ValueKey('connections-waiting-section'),
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
      ),
      child: Material(
        color: scheme.surfaceContainerHighest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          side: BorderSide(color: scheme.outline),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              container: true,
              header: true,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        'waiting on you',
                        style: FluttyTheme.displayMono(
                          fontSize: 15,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: FluttyTheme.spacingSm),
                    // A count pill, so the number does not read as a word
                    // of the header.
                    DecoratedBox(
                      key: const ValueKey('waiting-on-you-count'),
                      decoration: BoxDecoration(
                        border: Border.all(color: scheme.outline),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 1,
                        ),
                        child: Text(
                          '${items.length}',
                          semanticsLabel: items.length == 1
                              ? '1 session'
                              : '${items.length} sessions',
                          style: FluttyTheme.displayMono(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                            letterSpacing: 0,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            for (var index = 0; index < items.length; index++) ...[
              if (index > 0)
                Divider(
                  height: 1,
                  thickness: 1,
                  indent: 14,
                  endIndent: 14,
                  color: scheme.outline,
                ),
              WaitingOnYouRow(
                key: ValueKey('waiting-on-you-${items[index].key.value}'),
                item: items[index],
                now: now,
                opening: _opening == items[index].key,
                onOpen: () => unawaited(_open(items[index])),
              ),
            ],
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}

/// One waiting session. The whole row is the Open action.
class WaitingOnYouRow extends StatelessWidget {
  /// Creates a row.
  const WaitingOnYouRow({
    required this.item,
    required this.now,
    required this.onOpen,
    this.opening = false,
    super.key,
  });

  /// Whether Open is resolving this session's workspace.
  final bool opening;

  /// Session to show.
  final WaitingOnYouItem item;

  /// Reference time for the age label.
  final DateTime now;

  /// Opens the session.
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reason = item.reason;
    final (reasonForeground, reasonBackground) = attentionToneColors(
      scheme,
      reason.tone,
    );
    final age = acpRelativeTime(item.since, now: now);
    // Host and age first: they decide which to open, and long lines elide
    // from the end.
    final contextLabel = [
      item.hostLabel,
      age,
      if (item.providerLabel != item.title) item.providerLabel,
    ].join(' · ');
    final cwd = item.cwdSummary;
    final details = [contextLabel, ?cwd].join(' · ');
    final detailStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: 12,
      height: 1.3,
      color: scheme.onSurfaceVariant,
    );
    final reasonPill = DecoratedBox(
      key: ValueKey('waiting-reason-${reason.name}'),
      decoration: BoxDecoration(
        color: reasonBackground,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              reason.icon,
              size: statusPillIconSize(context),
              color: reasonForeground,
            ),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                reason.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  height: 1.2,
                  fontWeight: FontWeight.w600,
                  color: reasonForeground,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          item.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontSize: 16,
            color: scheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        // Wraps under large text instead of pushing the row past its width.
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            reasonPill,
            // Let a short absolute directory wrap as a unit, e.g. /api.
            // A normal line break after the slash separates it from its name.
            if (cwd != null && cwd.startsWith('/'))
              Wrap(
                spacing: 8,
                runSpacing: 3,
                children: [
                  Text(
                    contextLabel,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: detailStyle,
                  ),
                  Text(
                    cwd,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: detailStyle,
                  ),
                ],
              )
            else
              Text(
                details,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: detailStyle,
              ),
          ],
        ),
      ],
    );
    // The whole row opens the session; the chevron marks it as a way in
    // without spending a third of a phone row on a button.
    final trailing = opening
        ? const Padding(
            padding: EdgeInsets.all(4),
            child: SizedBox.square(
              key: ValueKey('waiting-on-you-opening'),
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : Icon(
            Icons.chevron_right,
            key: const ValueKey('waiting-on-you-chevron'),
            size: 24,
            color: scheme.onSurfaceVariant,
          );
    final icon = AgentToolIcon(tool: item.tool, color: scheme.onSurfaceVariant);
    return Semantics(
      container: true,
      button: true,
      label:
          '${opening ? 'Opening' : 'Open'} ${item.title}. ${item.providerLabel} '
          'on ${item.hostLabel} ${reason.description}, $age.',
      excludeSemantics: true,
      onTap: onOpen,
      child: InkWell(
        onTap: onOpen,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
            child: Row(
              children: [
                icon,
                const SizedBox(width: 12),
                Expanded(child: content),
                const SizedBox(width: 8),
                trailing,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
