/// The "waiting on you" section at the top of the Connections tab.
///
/// Live decisions open their own card. Host reports and explicitly blocked
/// terminal programs open the owning chat or terminal window. All decisions
/// stay in their original context.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/connection_attention.dart';
import '../../domain/services/local_notification_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/ssh_service.dart';
import '../models/acp_request_focus.dart';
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

/// The cross-host inbox on Connections. When covered, it releases its
/// subscriptions and keeps the last layout for the back gesture.
class ConnectionsWaitingSection extends ConsumerStatefulWidget {
  /// Creates the section.
  const ConnectionsWaitingSection({this.onOpen, this.now, super.key});

  /// Navigates to a row's session.
  final WaitingOnYouOpener? onOpen;

  /// Clock override for tests.
  final DateTime Function()? now;

  @override
  ConsumerState<ConnectionsWaitingSection> createState() =>
      _ConnectionsWaitingSectionState();
}

class _ConnectionsWaitingSectionState
    extends ConsumerState<ConnectionsWaitingSection> {
  Timer? _ageTicker;
  WaitingOnYouSnapshot _snapshot = WaitingOnYouSnapshot.empty;
  Object? _opening;
  bool _expanded = false;
  static const _previewLimit = 3;

  void _navigate(String location, {Object? extra}) {
    if (widget.onOpen case final open?) {
      open(context, location);
    } else {
      unawaited(GoRouter.of(context).push<void>(location, extra: extra));
    }
  }

  bool _pending(WaitingEntry item) =>
      mounted &&
      attentionSurfaceVisible(context) &&
      ref
          .read(waitingOnYouProvider)
          .items
          .any((row) => row.identity == item.identity);

  Future<void> _open(WaitingEntry item) async {
    if (_opening != null || !_pending(item)) return;
    if (item is WaitingTerminal) {
      _navigate(
        buildTerminalNotificationLocation(item.target),
        extra: item.target.tmuxWindowIndex == null ? item.target : null,
      );
      return;
    }
    if (item is! WaitingOnYouItem) return;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final candidates = [
      for (final entry in ref.read(activeSessionsProvider).entries)
        if (entry.value == SshConnectionState.connected)
          if (sessions.getSession(entry.key) case final session?
              when session.hostId == item.key.hostId && !session.isClosing)
            session,
    ];
    if (candidates.isEmpty) return;
    setState(() => _opening = item.identity);
    try {
      final location = await resolveWaitingOnYouLocation(
        item,
        sessions: candidates,
        listWindows: (session, workspace) =>
            ref.read(monkeyMuxServiceProvider).listWindows(session, workspace),
      );
      // The user may have left, or the agent replaced this request with
      // another in the very same session during the window lookup.
      if (!_pending(item)) return;
      final owner = Uri.parse(location).queryParameters['connectionId'];
      final states = ref.read(activeSessionsProvider);
      if (!candidates.any(
        (session) =>
            (owner == null || owner == '${session.connectionId}') &&
            states[session.connectionId] == SshConnectionState.connected &&
            !session.isClosing &&
            identical(sessions.getSession(session.connectionId), session),
      )) {
        return;
      }
      _navigate(location, extra: item.request);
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
    if (visible) _snapshot = ref.watch(waitingOnYouProvider);
    final items = _snapshot.items;
    final unavailable = _snapshot.unavailable;
    if (items.length <= _previewLimit) _expanded = false;
    final shown = _expanded || items.length <= _previewLimit
        ? items.length
        : _previewLimit;
    _syncAgeTicker(active: visible && items.any((item) => item.since != null));
    if (items.isEmpty && unavailable.isEmpty) return const SizedBox.shrink();
    // Number otherwise identical simultaneous decisions without revealing
    // commands, paths, questions or approval text.
    final counts = <Object, int>{};
    final ordinals = <Object, int>{};
    for (final item in items.whereType<WaitingOnYouItem>()) {
      final group = (item.key, item.request?.kind);
      ordinals[item.identity] = counts.update(
        group,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
    }
    String? position(WaitingEntry item) {
      if (item is! WaitingOnYouItem) return null;
      final count = counts[(item.key, item.request?.kind)]!;
      return count > 1 ? '${ordinals[item.identity]} of $count' : null;
    }

    final scheme = Theme.of(context).colorScheme;
    final now = widget.now?.call() ?? DateTime.now();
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
            if (items.isNotEmpty)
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
                                ? '1 pending item'
                                : '${items.length} pending items',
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
            for (var index = 0; index < shown; index++) ...[
              if (index > 0)
                Divider(
                  height: 1,
                  thickness: 1,
                  indent: 14,
                  endIndent: 14,
                  color: scheme.outline,
                ),
              WaitingOnYouRow(
                key: ValueKey(items[index].identity),
                position: position(items[index]),
                item: items[index],
                now: now,
                opening: _opening == items[index].identity,
                onOpen: () => unawaited(_open(items[index])),
              ),
            ],
            if (items.length > _previewLimit)
              TextButton(
                onPressed: () => setState(() => _expanded = !_expanded),
                child: Text(
                  _expanded ? 'Show fewer' : 'Show all ${items.length}',
                ),
              ),
            if (unavailable.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                child: Row(
                  children: [
                    Icon(
                      Icons.cloud_off_outlined,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        unavailable.join('\n'),
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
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
    this.position,
    super.key,
  });

  /// Whether Open is resolving this session's workspace.
  final bool opening;

  /// Session to show.
  final WaitingEntry item;

  /// Ordinal among similar requests in this session.
  final String? position;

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
    final native = item is WaitingOnYouItem ? item as WaitingOnYouItem : null;
    final age = item.since == null
        ? null
        : acpRelativeTime(item.since!, now: now);
    final (label, description) = switch (native?.request?.kind) {
      AcpDecisionKind.write => ('file write', 'needs file write approval'),
      AcpDecisionKind.browser => (
        'browser',
        'needs you to finish in the browser',
      ),
      _ when native?.alsoNeedsInput ?? false => (
        'permission + input',
        'needs permission and input',
      ),
      _ when native != null && reason == AttentionReason.blocked => (
        'subagent',
        'has a subagent waiting for input',
      ),
      _ when reason == AttentionReason.input => (
        'question',
        reason.description,
      ),
      _ => (reason.label, reason.description),
    };
    final pillLabel = [label, ?position].join(' ');
    // Host and age first: they decide which to open, and long lines elide
    // from the end.
    final details = [
      item.hostLabel,
      ?age,
      if (native?.reported ?? false) 'reported by host',
      if (item.providerLabel != item.title) item.providerLabel,
      ?native?.cwdSummary,
    ].join(' · ');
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
                pillLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 11,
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
            // Two lines, so the working directory, often the only thing
            // that tells two sessions of one agent apart, is not elided.
            Text(
              details,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 11,
                height: 1.2,
                color: scheme.onSurfaceVariant,
              ),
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
    final icon = AgentToolIcon(
      tool: item.tool,
      color: scheme.onSurfaceVariant,
      fallbackIcon: item is WaitingTerminal
          ? Icons.terminal
          : Icons.smart_toy_outlined,
    );
    return Semantics(
      container: true,
      button: true,
      label:
          '${opening ? 'Opening' : 'Open'} ${item.title}. ${item.providerLabel} '
          'on ${item.hostLabel} $description'
          '${position == null ? '' : ', $position'}'
          '${native?.reported ?? false ? ', reported by host' : ''}'
          '${age == null ? '' : ', $age'}.',
      excludeSemantics: true,
      onTap: onOpen,
      child: InkWell(
        onTap: onOpen,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 10, 8),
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
