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
import '../../domain/services/user_engagement.dart';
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
  const ConnectionsWaitingSection({
    this.onOpen,
    this.onShowAll,
    this.now,
    super.key,
  });

  /// Navigates to a row's session.
  final WaitingOnYouOpener? onOpen;

  /// On Hosts, show the first decision with a link to the full queue.
  final VoidCallback? onShowAll;

  /// Clock override for tests.
  final DateTime Function()? now;

  @override
  ConsumerState<ConnectionsWaitingSection> createState() =>
      ConnectionsWaitingSectionState();
}

// Native forks are separate conversations even when they share a bridge.
// A terminal's window index may change as its neighbours close.
Object _conversationKey(WaitingEntry item) => switch (item) {
  WaitingOnYouItem(:final key) => key,
  WaitingTerminal(:final target) => (
    target.hostId,
    target.connectionId,
    target.tmuxSessionName,
    target.tmuxWindowId ?? target.tmuxWindowIndex,
  ),
};

int _hostId(WaitingEntry item) => switch (item) {
  WaitingOnYouItem(:final key) => key.hostId,
  WaitingTerminal(:final target) => target.hostId,
};

/// Local disclosure and numbering state for one conversation. Keep the
/// surviving numbers when a request is answered or a new one arrives.
class _Conversation {
  bool expanded = false;
  bool disclosure = false;
  int? ordinal;

  String get title =>
      ordinal == null ? summary.title : '${summary.title} · $ordinal';
  int _next = 0;
  final numbers = <Object, int>{};
  late List<WaitingEntry> requests;
  late WaitingEntry summary;
  late DateTime? oldest;

  void update(List<WaitingEntry> items) {
    summary = items.first;
    // Keep a disclosure a disclosure if the list shrinks under a finger.
    disclosure |= items.length > 1;
    final pending = {for (final item in items) item.identity};
    numbers.removeWhere((key, _) => !pending.contains(key));
    for (final item in items) {
      numbers.putIfAbsent(item.identity, () => ++_next);
    }
    requests = items
      ..sort((a, b) => numbers[a.identity]!.compareTo(numbers[b.identity]!));
    oldest = summary.since;
    for (final item in items) {
      if (item.since case final since?
          when oldest == null || since.isBefore(oldest!)) {
        oldest = since;
      }
    }
  }
}

/// Reveals the queue when an external navigation selects Connections.
class ConnectionsWaitingSectionState
    extends ConsumerState<ConnectionsWaitingSection> {
  EngagementTimer? _ageTicker;
  WaitingOnYouSnapshot _snapshot = WaitingOnYouSnapshot.empty;
  Object? _opening;
  int _revealGeneration = 0;
  final _conversations = <Object, _Conversation>{};
  int _lastOrdinal = 0;

  /// A previous visit may have left the list scrolled past the requests.
  /// Only a single attached decision can be opened without choosing a row.
  void reveal({required bool openSingle}) {
    // A newer tap supersedes a pending lookup, even for the same row.
    _revealGeneration++;
    if (_opening != null) setState(() => _opening = null);
    if (!attentionSurfaceVisible(context)) return;
    final position = Scrollable.of(context).position;
    position.jumpTo(position.minScrollExtent);
    if (!openSingle || _snapshot.unavailable.isNotEmpty) return;
    if (_snapshot.items case [final WaitingOnYouItem item]
        when item.request != null &&
            ref.read(backgroundWorkCountsProvider).waiting == 1) {
      unawaited(_open(item));
    }
  }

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
    final generation = _revealGeneration;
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
      if (!mounted || generation != _revealGeneration || !_pending(item)) {
        return;
      }
      if (location == null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text(
                'Could not find the project. Tap the request to retry.',
              ),
            ),
          );
        return;
      }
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
      if (mounted && generation == _revealGeneration) {
        setState(() => _opening = null);
      }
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
    _ageTicker ??= EngagementTimer(
      interval: const Duration(seconds: 30),
      onTick: () {
        if (mounted) setState(() {});
      },
    );
  }

  // Preserve positions across metadata updates. Give each host its first
  // turn in the queue before showing more conversations on that host.
  List<_Conversation> _group(List<WaitingEntry> items) {
    final groups = <Object, List<WaitingEntry>>{};
    for (final item in items) {
      (groups[_conversationKey(item)] ??= []).add(item);
    }
    _conversations.removeWhere((key, _) => !groups.containsKey(key));
    for (final entry in groups.entries) {
      _conversations
          .putIfAbsent(entry.key, _Conversation.new)
          .update(entry.value);
    }
    final names = <(String, String, String), _Conversation>{};
    final byReason = <AttentionReason, List<_Conversation>>{};
    for (final group in _conversations.values) {
      final item = group.summary;
      (byReason[item.reason] ??= []).add(group);
      final name = (item.title, item.hostLabel, item.providerLabel);
      final previous = names[name];
      if (previous != null) {
        previous.ordinal ??= ++_lastOrdinal;
        group.ordinal ??= ++_lastOrdinal;
      }
      names[name] = group;
    }
    final hosts = <int>{};
    final first = <_Conversation>[];
    final others = <_Conversation>[];
    // Preserve first-seen order within an urgency level, even when the
    // newest card resolves. A newly blocked conversation can still surface.
    for (final reason in AttentionReason.values) {
      for (final group in byReason[reason] ?? const <_Conversation>[]) {
        if (hosts.add(_hostId(group.summary))) {
          first.add(group);
        } else {
          others.add(group);
        }
      }
    }
    return [...first, ...others];
  }

  Widget _conversation(_Conversation group, DateTime now) {
    final item = group.summary;
    final count = group.requests.length;
    final disclosure = group.disclosure;
    return Column(
      key: ValueKey(_conversationKey(item)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WaitingOnYouRow(
          item: item,
          now: now,
          since: group.oldest,
          conversationTitle: group.title,
          count: count,
          expanded: disclosure ? group.expanded : null,
          opening: !disclosure && _opening == item.identity,
          onOpen: disclosure
              ? () => setState(() => group.expanded = !group.expanded)
              : () => unawaited(_open(item)),
        ),
        if (group.expanded)
          for (final request in group.requests) ...[
            if (request != group.requests.first)
              Divider(
                height: 1,
                thickness: 1,
                indent: 46,
                endIndent: 14,
                color: Theme.of(context).colorScheme.outline,
              ),
            _DecisionRow(
              key: ValueKey(request.identity),
              item: request,
              title: group.title,
              number: group.numbers[request.identity]!,
              opening: _opening == request.identity,
              now: now,
              onOpen: () => unawaited(_open(request)),
            ),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // Under a dialog or a covering route, keep the last rows without polling
    // so nothing moves behind it.
    final visible = attentionSurfaceVisible(context);
    if (visible) _snapshot = ref.watch(waitingOnYouProvider);
    final items = _snapshot.items;
    final unavailable = _snapshot.unavailable;
    final groups = _group(items);
    _syncAgeTicker(active: visible && items.any((item) => item.since != null));
    if (items.isEmpty && (widget.onShowAll != null || unavailable.isEmpty)) {
      return const SizedBox.shrink();
    }

    final scheme = Theme.of(context).colorScheme;
    final now = widget.now?.call() ?? DateTime.now();
    if (widget.onShowAll case final showAll?) {
      final item = groups.first.summary;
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
                conversationTitle: groups.first.title,
                opening: _opening == item.identity,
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
            for (var index = 0; index < groups.length; index++) ...[
              if (index > 0)
                Divider(
                  height: 1,
                  thickness: 1,
                  indent: 14,
                  endIndent: 14,
                  color: scheme.outline,
                ),
              _conversation(groups[index], now),
            ],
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

String _status(WaitingEntry item) => switch (item) {
  WaitingOnYouItem(alsoNeedsInput: true) => 'Review and answer',
  WaitingOnYouItem(request: AcpRequestFocus(kind: AcpDecisionKind.browser)) =>
    'Continue in browser',
  WaitingOnYouItem(reason: AttentionReason.blocked) => 'Subagent needs input',
  _ => switch (item.reason) {
    AttentionReason.permission || AttentionReason.hostRequest => 'Needs review',
    AttentionReason.input => 'Question',
    AttentionReason.signIn => 'Sign in',
    AttentionReason.blocked => 'Needs input',
    _ => item.reason.label,
  },
};

String _action(WaitingEntry item) {
  if (item case WaitingOnYouItem(request: final request?)) {
    return switch (request.kind) {
      AcpDecisionKind.permission => request.toolAction ?? 'Tool approval',
      AcpDecisionKind.write => 'Write file',
      AcpDecisionKind.question => 'Answer question',
      AcpDecisionKind.browser => 'Continue in browser',
    };
  }
  return _status(item);
}

/// A single conversation. Open the only request directly, or disclose the
/// individual decisions without navigating or answering anything.
class WaitingOnYouRow extends StatelessWidget {
  /// Creates a conversation summary.
  const WaitingOnYouRow({
    required this.item,
    required this.now,
    required this.onOpen,
    this.since,
    this.conversationTitle,
    this.count = 1,
    this.expanded,
    this.opening = false,
    super.key,
  });

  /// Title with a stable local number for otherwise identical conversations.
  final String? conversationTitle;

  /// Highest-priority pending item.
  final WaitingEntry item;

  /// Time the oldest outstanding request was seen.
  final DateTime? since;

  /// Number of distinct inbox targets in this conversation.
  final int count;

  /// Disclosure state, or null for direct navigation.
  final bool? expanded;

  /// Reference time for the age label.
  final DateTime now;

  /// Whether the owning workspace is being located.
  final bool opening;

  /// Opens or expands the conversation.
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final native = item is WaitingOnYouItem ? item as WaitingOnYouItem : null;
    final title = conversationTitle ?? item.title;
    final date = since ?? item.since;
    final age = date == null ? null : acpRelativeTime(date, now: now);
    final reason = item.reason;
    final countText = count == 1 ? '1 request' : '$count requests';
    final detailStyle = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontSize: 13,
    );
    final (reasonForeground, reasonBackground) = attentionToneColors(
      scheme,
      reason.tone,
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
    final action = switch (expanded) {
      true => 'Hide $countText for',
      false => 'Show $countText for',
      null => opening ? 'Opening' : 'Open',
    };
    final description = native?.alsoNeedsInput == true
        ? 'needs permission and input'
        : reason.description;
    final label =
        '$action $title. ${item.providerLabel} on ${item.hostLabel} '
        '$description${native?.reported ?? false ? ', reported by host' : ''}'
        '${age == null ? '' : ', $age'}.';
    return _InboxButton(
      label: label,
      expanded: expanded,
      opening: opening,
      onTap: onOpen,
      leading: AgentToolIcon(
        tool: item.tool,
        color: scheme.onSurfaceVariant,
        fallbackIcon: item is WaitingTerminal
            ? Icons.terminal
            : Icons.smart_toy_outlined,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontSize: 16,
              color: scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          Wrap(
            spacing: 6,
            runSpacing: FluttyTheme.spacingXs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              reasonPill,
              if (expanded != null)
                Text(countText, style: theme.textTheme.labelMedium),
              if (native?.alsoNeedsInput ?? false)
                Text('and input', style: theme.textTheme.labelMedium),
              Text([item.hostLabel, ?age].join(' · '), style: detailStyle),
              if (item.providerLabel != item.title)
                Text(item.providerLabel, style: detailStyle),
              if (native?.reported ?? false)
                Text('reported by host', style: detailStyle),
              if (native?.cwdSummary case final folder?)
                Text(
                  folder,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    height: 1.3,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DecisionRow extends StatelessWidget {
  const _DecisionRow({
    required this.item,
    required this.number,
    required this.title,
    required this.now,
    required this.onOpen,
    required this.opening,
    super.key,
  });

  final WaitingEntry item;
  final int number;
  final String title;
  final DateTime now;
  final VoidCallback onOpen;
  final bool opening;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final action = _action(item);
    final age = item.since == null
        ? null
        : acpRelativeTime(item.since!, now: now);
    return Ink(
      color: scheme.surfaceContainerLow,
      child: _InboxButton(
        label:
            '${opening ? 'Opening' : 'Open'} request $number, $action. '
            '$title, ${item.providerLabel} on ${item.hostLabel}.',
        opening: opening,
        onTap: onOpen,
        leading: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 20),
          child: Text(
            '$number',
            textAlign: TextAlign.center,
            style: FluttyTheme.displayMono(
              fontSize: 13,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        child: Wrap(
          spacing: FluttyTheme.spacingSm,
          runSpacing: FluttyTheme.spacingXs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(action, style: theme.textTheme.labelLarge),
            if (age != null) Text(age, style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

class _InboxButton extends StatelessWidget {
  const _InboxButton({
    required this.label,
    required this.leading,
    required this.child,
    required this.opening,
    required this.onTap,
    this.expanded,
  });

  final String label;
  final Widget leading;
  final Widget child;
  final bool opening;
  final bool? expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    expanded: expanded,
    label: label,
    excludeSemantics: true,
    onTap: onTap,
    child: InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Row(
            children: [
              leading,
              const SizedBox(width: 12),
              Expanded(child: child),
              const SizedBox(width: FluttyTheme.spacingSm),
              if (opening)
                const Padding(
                  padding: EdgeInsets.all(4),
                  child: SizedBox.square(
                    key: ValueKey('waiting-on-you-opening'),
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else
                Icon(
                  switch (expanded) {
                    null => Icons.chevron_right,
                    true => Icons.expand_less,
                    false => Icons.expand_more,
                  },
                  key: expanded == null
                      ? const ValueKey('waiting-on-you-chevron')
                      : null,
                  size: 24,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
