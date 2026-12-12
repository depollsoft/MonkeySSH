/// Session switching surfaces for the Agent workspace.
///
/// Provides a one-handed bottom sheet (mobile app bar) and an inline rail
/// (wide layouts) that list active, detached, and recent ACP sessions across
/// hosts and providers. Sessions waiting on the user (a permission request,
/// a question, a sign-in, or a host-reported request) sort first, matching the
/// Connections tab. Selecting a session navigates to its chat; a recent,
/// not-yet-live session is reconnected by the chat screen on open. Free users
/// can switch by replacement; the replacement itself is enforced by the
/// session manager, not just the UI.
library;

import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_recent_session.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/connection_attention.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/local_notification_service.dart';
import '../controllers/acp_open_chats.dart';
import '../providers/connection_attention_provider.dart';
import '../providers/entity_list_providers.dart';
import 'acp_new_session_sheet.dart';
import 'acp_session_presentation.dart';
import 'attention_presentation.dart';
import 'cursor_block.dart';

/// A switcher entry: either a tracked live/detached session or a recent ref.
@immutable
class AcpSwitcherEntry {
  /// Creates a switcher entry from a tracked session.
  const AcpSwitcherEntry.session(this.session) : recent = null;

  /// Creates a switcher entry from a recent (not tracked) reference.
  const AcpSwitcherEntry.recent(this.recent) : session = null;

  /// The tracked session, when this entry is live/detached.
  final AcpSessionState? session;

  /// The recent reference, when this entry is not currently tracked.
  final AcpRecentSessionRef? recent;

  /// The composite key value for this entry.
  String get keyValue => session?.key.value ?? recent!.key.value;

  /// The one-line title for this entry.
  String get title => session != null
      ? acpSessionDisplayTitle(session!)
      : (recent!.title?.trim().isNotEmpty ?? false
            ? recent!.title!
            : 'Session ${acpCwdSummary(recent!.cwd)}');
}

/// Why [entry] is waiting on the user, if it is.
///
/// A tracked session reads its own state, and its host's [bridges] metadata
/// while detached. A recent entry has no local state, so only a host-reported
/// request on its own bridge session counts. [attachedHere] lists the bridges
/// this app holds a live session's client on (see [locallyAttachedBridges]).
AttentionReason? acpSwitcherEntryWaitingReason(
  AcpSwitcherEntry entry, {
  HostBridgeMetadata? bridges,
  Set<(int, String)> attachedHere = const <(int, String)>{},
}) {
  final session = entry.session;
  if (session != null) {
    final key = session.key;
    return acpSessionWaitingReason(
      session,
      bridge: bridges?.bridge(key.hostId, key.bridgeId),
      attachedHere: attachedHere.contains((key.hostId, key.bridgeId)),
    );
  }
  final recent = entry.recent!;
  final bridge = bridges?.bridge(recent.hostId, recent.bridgeId);
  if (bridge == null || bridge.sessionId != recent.acpSessionId) return null;
  return bridgeWaitingReason(
    bridge,
    attachedHere: attachedHere.contains((recent.hostId, recent.bridgeId)),
  );
}

/// Merges tracked sessions with recent refs (deduped by key) into ordered
/// switcher entries: sessions waiting on the user first, then most recently
/// active first.
List<AcpSwitcherEntry> buildAcpSwitcherEntries({
  required List<AcpSessionState> sessions,
  required List<AcpRecentSessionRef> recents,
  HostBridgeMetadata? bridges,
}) {
  final trackedKeys = {for (final s in sessions) s.key.value};
  final attachedHere = locallyAttachedBridges(sessions);
  final entries = <AcpSwitcherEntry>[
    for (final session in sessions) AcpSwitcherEntry.session(session),
    for (final recent in recents)
      if (!trackedKeys.contains(recent.key.value))
        AcpSwitcherEntry.recent(recent),
  ];
  final waiting = {
    for (final entry in entries)
      entry.keyValue: acpSwitcherEntryWaitingReason(
        entry,
        bridges: bridges,
        attachedHere: attachedHere,
      ),
  };
  return entries..sort((a, b) {
    final aReason = waiting[a.keyValue]?.index ?? AttentionReason.values.length;
    final bReason = waiting[b.keyValue]?.index ?? AttentionReason.values.length;
    if (aReason != bReason) return aReason.compareTo(bReason);
    final aTime = a.session?.lastActivityAt ?? a.recent!.lastActivityAt;
    final bTime = b.session?.lastActivityAt ?? b.recent!.lastActivityAt;
    return bTime.compareTo(aTime);
  });
}

/// Provider, optional host alias, working directory and recency for a switcher
/// row.
///
/// A recent entry has no live session, so its provider label comes from the
/// built-in provider catalogue by id.
String acpSwitcherEntrySubtitle(
  AcpSwitcherEntry entry, {
  String? hostLabel,
  DateTime? now,
  bool includeTime = true,
}) {
  final session = entry.session;
  final recent = entry.recent;
  final provider =
      session?.providerLabel ?? acpAppDefinedProviderLabel(recent!.providerId);
  final activity = session?.lastActivityAt ?? recent!.lastActivityAt;
  final trimmedHost = hostLabel?.trim();
  return [
    if (trimmedHost != null && trimmedHost.isNotEmpty) trimmedHost,
    ?provider,
    acpCwdSummary(session?.cwd ?? recent?.cwd),
    if (includeTime) acpRelativeTime(activity, now: now),
  ].join(' · ');
}

/// Navigates to the chat for [key], replacing the current chat route.
void _openChat(BuildContext context, AcpSessionKey key) {
  final location = buildAgentChatLocation(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
  );
  context.replace(location);
}

/// Opens the session switcher bottom sheet.
Future<void> showAcpSessionSwitcher(
  BuildContext context, {
  AcpSessionKey? currentKey,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) => _SessionSwitcherSheet(currentKey: currentKey),
);

class _SessionSwitcherSheet extends StatelessWidget {
  const _SessionSwitcherSheet({this.currentKey});

  final AcpSessionKey? currentKey;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      FluttyTheme.spacingMd,
      0,
      FluttyTheme.spacingMd,
      FluttyTheme.spacingLg,
    ),
    child: _SessionEntriesList(
      currentKey: currentKey,
      header: 'agent sessions',
      headerFontSize: 18,
      shrinkWrap: true,
      onOpen: (key) {
        Navigator.of(context).pop();
        _openChat(context, key);
      },
    ),
  );
}

/// Uses the normal live, recent and new chat list for a shared draft.
Widget buildShareSessionPicker(ValueChanged<AcpSessionKey> onOpen) =>
    _SessionEntriesList(
      currentKey: null,
      header: 'Add to an agent draft',
      headerFontSize: 18,
      shrinkWrap: true,
      forShare: true,
      onOpen: onOpen,
    );

/// The recents-backed session list shared by the sheet and the wide rail.
class _SessionEntriesList extends ConsumerStatefulWidget {
  const _SessionEntriesList({
    required this.currentKey,
    required this.header,
    required this.headerFontSize,
    required this.shrinkWrap,
    required this.onOpen,
    this.forShare = false,
  });

  final AcpSessionKey? currentKey;
  final bool forShare;
  final String header;
  final double headerFontSize;
  final bool shrinkWrap;
  final void Function(AcpSessionKey key) onOpen;

  @override
  ConsumerState<_SessionEntriesList> createState() =>
      _SessionEntriesListState();
}

class _SessionEntriesListState extends ConsumerState<_SessionEntriesList> {
  late Future<List<AcpRecentSessionRef>> _recents;
  int _trackedCount = 0;
  bool _awaitingShareTarget = false;
  HostBridgeMetadata? _bridges;

  @override
  void initState() {
    super.initState();
    _recents = _loadRecents();
  }

  Future<List<AcpRecentSessionRef>> _loadRecents() =>
      ref.read(acpSessionManagerProvider).loadRecentSessions();

  Future<void> _newSession() async {
    final router = GoRouter.of(context);
    final launch = await showAcpNewSessionSheet(context);
    if (launch == null || !mounted) return;
    final open = widget.onOpen;
    // A share must not follow an unnamed bridge to whichever conversation
    // happens to be active later. Wait for this launch's actual session ID.
    if (widget.forShare && launch.key.acpSessionId.isEmpty) {
      setState(() => _awaitingShareTarget = true);
      final result = await launch.outcome;
      if (!mounted) return;
      setState(() => _awaitingShareTarget = false);
      if (result is AcpSessionLaunchStarted &&
          result.key.acpSessionId.isNotEmpty &&
          result.key.bridge == launch.key.bridge &&
          result.key.providerId == launch.key.providerId) {
        open(result.key);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Couldn’t open that agent. Choose a session to continue.',
            ),
          ),
        );
      }
      return;
    }
    open(launch.key);
    final openChats = ref.read(acpOpenChatsProvider);
    final manager = ref.read(acpSessionManagerProvider);
    final key = launch.key;
    unawaited(
      launch.outcome.then((result) {
        if (result is! AcpSessionLaunchFailed) return;
        notifyNativeAcpSetupFailed(
          openChats: openChats,
          manager: manager,
          key: key,
          // The switcher may be gone by then; its chat route is not.
          show: () => mounted
              ? open(key)
              : unawaited(
                  router.push<void>(
                    buildAgentChatLocation(
                      hostId: key.hostId,
                      providerId: key.providerId,
                      bridgeId: key.bridgeId,
                      acpSessionId: key.acpSessionId,
                    ),
                  ),
                ),
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_awaitingShareTarget) {
      return const ListTile(
        leading: CircularProgressIndicator(),
        title: Text('Starting agent…'),
      );
    }
    final colorScheme = Theme.of(context).colorScheme;
    final manager = ref.watch(acpSessionManagerProvider);
    ref.watch(
      acpSessionManagerStateProvider.select(
        (asyncState) => _AcpSwitcherSessionsDigest.fromSessions(
          asyncState.asData?.value.sessions ?? const <AcpSessionState>[],
        ),
      ),
    );
    final sessions =
        ref.read(acpSessionManagerStateProvider).asData?.value.sessions ??
        manager.state.sessions;
    // Under a dialog or a covering route, keep the last order without polling.
    if (attentionSurfaceVisible(context)) {
      _bridges = ref.watch(connectionBridgeMetadataProvider);
    }
    final bridges = _bridges;
    final attachedHere = locallyAttachedBridges(sessions);
    // A session that ends while the list is open becomes a recent entry.
    if (sessions.length < _trackedCount) _recents = _loadRecents();
    _trackedCount = sessions.length;
    final list = FutureBuilder<List<AcpRecentSessionRef>>(
      future: _recents,
      builder: (context, snapshot) {
        final entries = buildAcpSwitcherEntries(
          sessions: sessions,
          recents: snapshot.data ?? const <AcpRecentSessionRef>[],
          bridges: bridges,
        );
        final distinctHosts = {
          for (final entry in entries)
            entry.session?.key.hostId ?? entry.recent!.hostId,
        };
        final showHost = widget.forShare || distinctHosts.length > 1;
        Widget buildList(Map<int, String> hostLabels) => ListView(
          shrinkWrap: widget.shrinkWrap,
          children: [
            for (final entry in entries)
              if (!widget.forShare ||
                  (entry.session?.key ?? entry.recent!.key)
                      .acpSessionId
                      .isNotEmpty)
                AcpSessionTile(
                  entry: entry,
                  hostLabel: showHost
                      ? hostLabels[entry.session?.key.hostId ??
                            entry.recent!.hostId]
                      : null,
                  selected: entry.keyValue == widget.currentKey?.value,
                  waitingReason: acpSwitcherEntryWaitingReason(
                    entry,
                    bridges: bridges,
                    attachedHere: attachedHere,
                  ),
                  onTap: () =>
                      widget.onOpen(entry.session?.key ?? entry.recent!.key),
                ),
          ],
        );
        if (!showHost) return buildList(const <int, String>{});
        // Watch allHostsProvider directly when multiple hosts are present so
        // direct deep-links into a standalone agent chat still initialize the
        // host stream and resolve host labels.
        return Consumer(
          builder: (context, ref, _) {
            final hosts =
                ref.watch(allHostsProvider).asData?.value ?? const <Host>[];
            return buildList({for (final host in hosts) host.id: host.label});
          },
        );
      },
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingXs,
          ),
          child: Text(
            widget.header,
            style: FluttyTheme.displayMono(
              fontSize: widget.headerFontSize,
              color: colorScheme.onSurface,
            ),
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        if (widget.shrinkWrap) Flexible(child: list) else Expanded(child: list),
        const SizedBox(height: FluttyTheme.spacingSm),
        FilledButton.icon(
          onPressed: _newSession,
          icon: const Icon(Icons.add),
          label: const Text('New session'),
        ),
      ],
    );
  }
}

/// A single session row shared by the switcher sheet and the wide rail.
class AcpSessionTile extends StatelessWidget {
  /// Creates a session tile.
  const AcpSessionTile({
    required this.entry,
    required this.onTap,
    this.hostLabel,
    this.selected = false,
    this.waitingReason,
    super.key,
  });

  /// The entry to render.
  final AcpSwitcherEntry entry;

  /// Optional host alias displayed when entries span multiple hosts.
  final String? hostLabel;

  /// Why the session waits on the user, shown in place of its activity.
  final AttentionReason? waitingReason;

  /// Whether this entry is the current session.
  final bool selected;

  /// Tap handler.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final session = entry.session;
    final reason = waitingReason;
    final status = reason != null
        ? AcpStatusDisplay(
            label: reason.label,
            icon: reason.icon,
            tone: reason.tone,
            needsInput: true,
          )
        : session != null
        ? acpSessionActivityDisplay(session)
        : const AcpStatusDisplay(
            label: 'recent',
            icon: Icons.history,
            tone: AcpStatusTone.neutral,
          );
    final tileBackground = selected
        ? Color.alphaBlend(
            colorScheme.primary.withValues(alpha: 0.14),
            colorScheme.surface,
          )
        : colorScheme.surface;
    final statusTone = status.isReady && !status.needsInput
        ? AcpStatusTone.neutral
        : status.tone;
    final statusColor = acpStatusColor(
      colorScheme,
      statusTone,
      background: tileBackground,
    );
    final activity = session?.lastActivityAt ?? entry.recent!.lastActivityAt;
    final relativeTime = acpRelativeTime(activity);
    final locationSubtitle = acpSwitcherEntrySubtitle(
      entry,
      hostLabel: hostLabel,
      includeTime: false,
    );
    return Semantics(
      selected: selected,
      button: true,
      child: ListTile(
        selected: selected,
        selectedColor: colorScheme.onSurface,
        selectedTileColor: tileBackground,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        ),
        onTap: onTap,
        minVerticalPadding: 10,
        leading: SizedBox(
          width: 24,
          child: Center(
            child: selected
                ? CursorBlock(
                    blink: false,
                    size: 12,
                    color: acpStatusColor(
                      colorScheme,
                      AcpStatusTone.active,
                      background: tileBackground,
                    ),
                  )
                : Icon(status.icon, size: 20, color: statusColor),
          ),
        ),
        title: Text(
          entry.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodyLarge?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                locationSubtitle,
                style: FluttyTheme.monoStyle.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 2),
              Wrap(
                spacing: 4,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    status.label,
                    style: FluttyTheme.monoStyle.copyWith(
                      color: statusColor,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    '· $relativeTime',
                    style: FluttyTheme.monoStyle.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The persistent session rail shown alongside the conversation on wide
/// layouts.
class AcpSessionRail extends ConsumerStatefulWidget {
  /// Creates a session rail.
  const AcpSessionRail({required this.currentKey, this.width, super.key});

  /// The currently open session.
  final AcpSessionKey currentKey;

  /// Explicit rail width (e.g. matching a foldable display's leading page).
  final double? width;

  @override
  ConsumerState<AcpSessionRail> createState() => _AcpSessionRailState();
}

class _AcpSessionRailState extends ConsumerState<AcpSessionRail> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final railWidth = widget.width ?? (viewportWidth >= 1000 ? 340.0 : 300.0);
    return Container(
      width: railWidth,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: colorScheme.outline.withValues(alpha: 0.24)),
        ),
      ),
      child: Material(
        color: colorScheme.surface,
        child: SafeArea(
          right: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingMd,
              FluttyTheme.spacingMd,
              FluttyTheme.spacingMd,
              FluttyTheme.spacingMd,
            ),
            child: _SessionEntriesList(
              currentKey: widget.currentKey,
              header: 'sessions',
              headerFontSize: 16,
              shrinkWrap: false,
              onOpen: (key) => _openChat(context, key),
            ),
          ),
        ),
      ),
    );
  }
}

@immutable
final class _AcpSwitcherSessionsDigest {
  const _AcpSwitcherSessionsDigest(this.entries);

  factory _AcpSwitcherSessionsDigest.fromSessions(
    List<AcpSessionState> sessions,
  ) {
    // Capture exact live-session recency order so any session overtaking
    // another immediately reorders the switcher, while bucketing timestamps
    // to 5s + rendered relative-time labels avoids per-token rebuilds.
    final sortedByActivity = [...sessions]
      ..sort((a, b) => b.lastActivityAt.compareTo(a.lastActivityAt));
    return _AcpSwitcherSessionsDigest([
      for (final session in sortedByActivity) session.key,
      for (final session in sessions)
        (
          session.key,
          session.status,
          session.attached,
          session.promptStatus,
          session.title,
          session.providerLabel,
          session.cwd,
          session.createdAt,
          session.lastActivityAt.millisecondsSinceEpoch ~/ 5000,
          acpRelativeTime(session.lastActivityAt),
          session.pendingAuthentication,
          session.error,
          session.pendingPermissions.length,
          session.pendingPermissions.firstOrNull?.requestKey,
          session.pendingWrites.length,
          session.pendingWrites.firstOrNull?.requestKey,
          session.pendingElicitations.length,
          session.pendingElicitations.firstOrNull?.requestKey,
          session.awaitingElicitations.length,
          AcpActivitySnapshot.fromSession(session),
          session.remoteWriter != null,
        ),
    ]);
  }

  final List<Object?> entries;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _AcpSwitcherSessionsDigest ||
        entries.length != other.entries.length) {
      return false;
    }
    for (var i = 0; i < entries.length; i++) {
      if (entries[i] != other.entries[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(entries);
}
