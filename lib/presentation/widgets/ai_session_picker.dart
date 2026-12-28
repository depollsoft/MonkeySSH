import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_state.dart'
    show AcpSessionError, AcpSessionErrorKind;
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/tmux_state.dart';
import '../../domain/services/acp_session_status_lookup.dart';
import '../../domain/services/agent_session_discovery_service.dart';
import '../models/acp_resumable_sessions.dart';
import 'acp_session_presentation.dart';
import 'acp_session_status_badge.dart';
import 'agent_tool_icon.dart';
import 'brand_empty_state.dart';
import 'cursor_block.dart';
import 'terminal_overlay_focus.dart';

/// Derived UI state for a discovered-session provider row.
class AiSessionProviderEntry {
  /// Creates a new [AiSessionProviderEntry].
  const AiSessionProviderEntry({
    required this.toolName,
    required this.hasSessions,
    required this.wasAttempted,
    required this.hasFailure,
    required this.isLoading,
    this.tool,
  }) : allAgents = false;

  /// Shortcut to the combined list, independent of individual probe results.
  const AiSessionProviderEntry.allAgents()
    : allAgents = true,
      toolName = 'All agents',
      tool = null,
      hasSessions = false,
      wasAttempted = false,
      hasFailure = false,
      isLoading = false;

  /// Whether tapping the row should open the picker without an agent filter.
  final bool allAgents;

  /// Provider display name.
  final String toolName;

  /// Canonical agent tool for this provider, if known.
  final AgentLaunchTool? tool;

  /// Resolves [tool] directly or falls back to matching [toolName] in the
  /// canonical agent catalog.
  AgentLaunchTool? get resolvedTool =>
      tool ?? agentDescriptorForLabel(toolName)?.tool;

  /// Whether the provider currently has at least one discovered session.
  final bool hasSessions;

  /// Whether discovery finished for this provider in the current pass.
  final bool wasAttempted;

  /// Whether discovery failed for this provider.
  final bool hasFailure;

  /// Whether this provider is still pending during the current load.
  final bool isLoading;

  /// Full status text for roomy list tiles.
  String get statusLabel {
    if (allAgents) return 'Browse sessions by most recent activity';
    if (hasFailure) return 'Could not load recent sessions';
    if (hasSessions) return 'Recent sessions available';
    if (isLoading) return 'Loading recent sessions…';
    if (wasAttempted) return 'No recent sessions for this project';
    return 'Tap to view recent sessions';
  }

  /// Compact status text for tighter provider rows.
  String get compactStatusLabel {
    if (hasFailure) return 'error';
    if (hasSessions) return 'ready';
    if (isLoading) return 'loading';
    if (wasAttempted) return 'no recent';
    return '';
  }
}

/// A discovered-session provider row shared by the mux pickers.
class AiSessionProviderTile extends StatelessWidget {
  /// Creates a provider tile with the surrounding picker's spacing.
  const AiSessionProviderTile({
    required this.provider,
    required this.onTap,
    required this.visualDensity,
    required this.contentPadding,
    required this.minLeadingWidth,
    required this.iconColor,
    this.iconSize = 20,
    super.key,
  });

  /// Current provider status.
  final AiSessionProviderEntry provider;

  /// Opens or retries discovery for this provider.
  final VoidCallback onTap;

  /// Tile density.
  final VisualDensity visualDensity;

  /// Padding matching the surrounding rows.
  final EdgeInsetsGeometry contentPadding;

  /// Space reserved for the provider icon.
  final double minLeadingWidth;

  /// Provider icon color.
  final Color iconColor;

  /// Provider icon size.
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      visualDensity: visualDensity,
      minVerticalPadding: 2,
      contentPadding: contentPadding,
      horizontalTitleGap: 12,
      minLeadingWidth: minLeadingWidth,
      leading: AgentToolIcon(
        fallbackIcon: Icons.history,
        tool: provider.resolvedTool,
        toolName: provider.toolName,
        size: iconSize,
        color: iconColor,
      ),
      title: Text(
        provider.toolName,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: provider.hasFailure
              ? theme.colorScheme.error
              : theme.colorScheme.onSurface,
        ),
      ),
      subtitle: Text(
        provider.statusLabel,
        style: theme.textTheme.bodySmall?.copyWith(
          color: provider.hasFailure
              ? theme.colorScheme.error
              : theme.colorScheme.onSurfaceVariant,
        ),
      ),
      trailing: provider.isLoading && !provider.hasSessions
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator.adaptive(strokeWidth: 2),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (provider.isLoading) ...[
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                  ),
                  const SizedBox(width: 4),
                ],
                Icon(
                  Icons.chevron_right,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ],
            ),
      onTap: onTap,
    );
  }
}

/// Loader callback used by [AiSessionPickerDialog] and [AiSessionProviderList].
typedef AiSessionLoader = Stream<DiscoveredSessionsResult> Function(
  int maxSessions,
);

/// Loader callback used by [AiSessionPickerSheet] when archive filtering is
/// supported by the agent.
typedef AiSessionArchiveLoader = Stream<DiscoveredSessionsResult> Function(
  int maxSessions,
  AcpSessionArchiveFilter archiveFilter,
);

/// Builder callback used by [AiSessionProviderList].
typedef AiSessionProviderEntryBuilder = Widget Function(
  BuildContext context,
  AiSessionProviderEntry provider,
);

/// Stable provider rows that live-update as each provider finishes loading.
class AiSessionProviderList extends StatefulWidget {
  /// Creates a new [AiSessionProviderList].
  const AiSessionProviderList({
    required this.loadSessions,
    required this.itemBuilder,
    this.orderedTools,
    this.tools,
    this.initialMaxSessions = 6,
    this.includeAllAgents = false,
    super.key,
  }) : assert(
         orderedTools != null || tools != null,
         'Either orderedTools or tools must be provided.',
       );

  /// Ordered provider names to render.
  final Iterable<String>? orderedTools;

  /// Ordered canonical tools to render, preferred over [orderedTools] when set.
  final Iterable<AgentLaunchTool>? tools;

  /// Loads recent sessions for all rendered providers.
  final AiSessionLoader loadSessions;

  /// Builds each provider row.
  final AiSessionProviderEntryBuilder itemBuilder;

  /// Offer a combined list when more than one agent is available.
  final bool includeAllAgents;

  /// Initial number of sessions to request per provider row.
  final int initialMaxSessions;

  @override
  State<AiSessionProviderList> createState() => _AiSessionProviderListState();
}

class _AiSessionProviderListState extends State<AiSessionProviderList> {
  final Map<String, ValueNotifier<AiSessionProviderEntry>> _entryNotifiers =
      <String, ValueNotifier<AiSessionProviderEntry>>{};
  final Map<String, bool> _currentLoadHasSessions = <String, bool>{};
  // ignore: cancel_subscriptions
  StreamSubscription<DiscoveredSessionsResult>? _subscription;
  late List<String> _orderedTools;
  late Map<String, AgentLaunchTool?> _toolByName;
  int _loadGeneration = 0;

  static ({List<String> names, Map<String, AgentLaunchTool?> toolByName})
  _resolveOrderedTools(AiSessionProviderList widget) {
    final names = <String>[];
    final toolByName = <String, AgentLaunchTool?>{};
    if (widget.tools case final tools?) {
      for (final tool in tools) {
        final name = tool.discoveredSessionToolName ?? tool.label;
        names.add(name);
        toolByName[name] = tool;
      }
      return (names: List<String>.unmodifiable(names), toolByName: toolByName);
    }
    for (final toolName in widget.orderedTools!) {
      names.add(toolName);
      toolByName[toolName] = agentDescriptorForLabel(toolName)?.tool;
    }
    return (names: List<String>.unmodifiable(names), toolByName: toolByName);
  }

  @override
  void initState() {
    super.initState();
    final resolved = _resolveOrderedTools(widget);
    _orderedTools = resolved.names;
    _toolByName = resolved.toolByName;
    _disposeObsoleteNotifiers();
    _startLoadingProviders();
  }

  @override
  void didUpdateWidget(covariant AiSessionProviderList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final resolved = _resolveOrderedTools(widget);
    final orderedTools = resolved.names;
    _toolByName = resolved.toolByName;
    if (_sameOrderedTools(_orderedTools, orderedTools) &&
        oldWidget.initialMaxSessions == widget.initialMaxSessions) {
      _orderedTools = orderedTools;
      return;
    }

    if (_sameToolSet(_orderedTools, orderedTools) &&
        oldWidget.initialMaxSessions == widget.initialMaxSessions) {
      return;
    }

    _orderedTools = orderedTools;
    unawaited(_restartLoadingProviders());
  }

  @override
  void dispose() {
    _loadGeneration++;
    final subscription = _subscription;
    _subscription = null;
    unawaited(subscription?.cancel());
    for (final notifier in _entryNotifiers.values) {
      notifier.dispose();
    }
    super.dispose();
  }

  bool _sameOrderedTools(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }

  bool _sameToolSet(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    return a.toSet().containsAll(b);
  }

  Future<void> _restartLoadingProviders() async {
    await _cancelSubscriptions();
    if (!mounted) return;
    _disposeObsoleteNotifiers();
    for (final toolName in _orderedTools) {
      final current = _entryForTool(toolName);
      _setEntry(
        toolName,
        hasSessions: current.hasSessions,
        wasAttempted: current.wasAttempted,
        hasFailure: current.hasFailure,
        isLoading: false,
      );
    }
    _startLoadingProviders();
  }

  Future<void> _cancelSubscriptions() async {
    _loadGeneration++;
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
  }

  void _disposeObsoleteNotifiers() {
    final orderedToolSet = _orderedTools.toSet();
    final obsoleteToolNames = _entryNotifiers.keys
        .where((toolName) => !orderedToolSet.contains(toolName))
        .toList(growable: false);
    for (final toolName in obsoleteToolNames) {
      _currentLoadHasSessions.remove(toolName);
      _entryNotifiers.remove(toolName)?.dispose();
    }
  }

  AiSessionProviderEntry _createInitialEntry(String toolName) =>
      AiSessionProviderEntry(
        toolName: toolName,
        tool: _toolByName[toolName] ?? agentDescriptorForLabel(toolName)?.tool,
        wasAttempted: false,
        hasFailure: false,
        isLoading: false,
        hasSessions: false,
      );

  ValueNotifier<AiSessionProviderEntry> _entryNotifier(String toolName) =>
      _entryNotifiers.putIfAbsent(
        toolName,
        () => ValueNotifier<AiSessionProviderEntry>(
          _createInitialEntry(toolName),
        ),
      );

  AiSessionProviderEntry _entryForTool(String toolName) =>
      _entryNotifier(toolName).value;

  bool _sameEntry(AiSessionProviderEntry a, AiSessionProviderEntry b) =>
      a.toolName == b.toolName &&
      a.tool == b.tool &&
      a.hasSessions == b.hasSessions &&
      a.wasAttempted == b.wasAttempted &&
      a.hasFailure == b.hasFailure &&
      a.isLoading == b.isLoading;

  void _setEntry(
    String toolName, {
    required bool hasSessions,
    required bool wasAttempted,
    required bool hasFailure,
    required bool isLoading,
  }) {
    final notifier = _entryNotifier(toolName);
    final next = AiSessionProviderEntry(
      toolName: toolName,
      tool: _toolByName[toolName] ?? agentDescriptorForLabel(toolName)?.tool,
      wasAttempted: wasAttempted,
      hasFailure: hasFailure,
      isLoading: isLoading,
      hasSessions: hasSessions,
    );
    if (_sameEntry(notifier.value, next)) {
      return;
    }
    notifier.value = next;
  }

  void _startLoadingProviders() {
    final generation = _loadGeneration;
    for (final toolName in _orderedTools) {
      _currentLoadHasSessions[toolName] = false;
      final current = _entryForTool(toolName);
      final hasVisibleState =
          current.hasSessions || current.wasAttempted || current.hasFailure;
      if (!hasVisibleState) {
        _setEntry(
          toolName,
          hasSessions: false,
          wasAttempted: false,
          hasFailure: false,
          isLoading: true,
        );
      }
    }
    _subscription = widget
        .loadSessions(widget.initialMaxSessions)
        .listen(
          (result) {
            if (!mounted || generation != _loadGeneration) return;
            _applyDiscoveryResult(result);
          },
          onError: (Object _) {
            if (!mounted || generation != _loadGeneration) return;
            for (final toolName in _orderedTools) {
              final current = _entryForTool(toolName);
              _setEntry(
                toolName,
                hasSessions:
                    current.hasSessions ||
                    (_currentLoadHasSessions[toolName] ?? false),
                wasAttempted: true,
                hasFailure: true,
                isLoading: false,
              );
              _currentLoadHasSessions.remove(toolName);
            }
            _subscription = null;
          },
          onDone: () {
            if (!mounted || generation != _loadGeneration) return;
            for (final toolName in _orderedTools) {
              final current = _entryForTool(toolName);
              _setEntry(
                toolName,
                hasSessions:
                    current.hasSessions ||
                    (_currentLoadHasSessions[toolName] ?? false),
                wasAttempted: true,
                hasFailure: current.hasFailure,
                isLoading: false,
              );
              _currentLoadHasSessions.remove(toolName);
            }
            _subscription = null;
          },
          cancelOnError: true,
        );
  }

  void _applyDiscoveryResult(DiscoveredSessionsResult result) {
    final sessionsByTool = result.sessionTools;
    final attemptedTools = result.attemptedTools;
    final failedTools = result.failedTools;

    for (final toolName in _orderedTools) {
      final sawSessions = sessionsByTool.contains(toolName);
      if (sawSessions) {
        _currentLoadHasSessions[toolName] = true;
      }
      final wasAttempted =
          attemptedTools.contains(toolName) ||
          failedTools.contains(toolName) ||
          sawSessions;
      if (!wasAttempted) continue;

      final current = _entryForTool(toolName);
      _setEntry(
        toolName,
        hasSessions:
            current.hasSessions || (_currentLoadHasSessions[toolName] ?? false),
        wasAttempted: true,
        hasFailure: failedTools.contains(toolName),
        isLoading: false,
      );
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (widget.includeAllAgents && _orderedTools.length > 1)
        widget.itemBuilder(context, const AiSessionProviderEntry.allAgents()),
      for (final toolName in _orderedTools)
        RepaintBoundary(
          child: ValueListenableBuilder<AiSessionProviderEntry>(
            key: ValueKey<String>('ai-session-provider-$toolName'),
            valueListenable: _entryNotifier(toolName),
            builder: (context, provider, _) =>
                widget.itemBuilder(context, provider),
          ),
        ),
    ],
  );
}

/// Shows a sheet for picking one of a provider's recent sessions.
///
/// The sheet keeps its height while rows stream in, so nothing moves under a
/// thumb that is already reaching for a row. [title] replaces the default
/// "Resume Claude Code session" style header. The row for [currentSessionId] is marked as
/// the session already open and cannot be picked. [longPressHint] is a short
/// line telling the user what holding a row does; it only shows together with
/// [onSessionLongPress]. With [querySessionStatus], rows the agent holds open
/// are marked as open.
Future<ToolSessionInfo?> showAiSessionPickerDialog({
  required BuildContext context,
  required String toolName,
  required AiSessionLoader loadSessions,
  AgentLaunchTool? tool,
  int initialMaxSessions = 12,
  int sessionFetchStep = 12,
  ValueChanged<ToolSessionInfo>? onSessionLongPress,
  String? longPressHint,
  String? currentSessionId,
  String? title,
  Future<AcpSessionStatus?> Function(String sessionId)? querySessionStatus,
  bool supportsArchive = false,
  AiSessionArchiveLoader? loadSessionsWithArchiveFilter,
  Future<AcpSessionError?> Function(ToolSessionInfo session)? onArchiveSession,
  Future<AcpSessionError?> Function(ToolSessionInfo session)?
  onUnarchiveSession,
  bool Function(ToolSessionInfo session)? canArchiveSession,
}) => AiSessionPickerSheet(
  toolName: toolName,
  tool: tool,
  loadSessions: loadSessions,
  initialMaxSessions: initialMaxSessions,
  sessionFetchStep: sessionFetchStep,
  onSessionLongPress: onSessionLongPress,
  longPressHint: longPressHint,
  currentSessionId: currentSessionId,
  title: title,
  querySessionStatus: querySessionStatus,
  supportsArchive: supportsArchive,
  loadSessionsWithArchiveFilter: loadSessionsWithArchiveFilter,
  onArchiveSession: onArchiveSession,
  onUnarchiveSession: onUnarchiveSession,
  canArchiveSession: canArchiveSession,
).show(context);

const _monthAbbreviations = <String>[
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// When [session] was last used: relative within a week, a date after that.
String _aiSessionWhenLabel(ToolSessionInfo session, {DateTime? now}) {
  final lastActive = session.lastActive;
  if (lastActive == null) return '';
  final reference = now ?? DateTime.now();
  if (reference.difference(lastActive).inDays < 7) {
    return session.timeAgoLabel;
  }
  final local = lastActive.toLocal();
  final month = _monthAbbreviations[local.month - 1];
  return local.year == reference.year
      ? '$month ${local.day}'
      : '$month ${local.day}, ${local.year}';
}

/// The session's title on one line, or null when the agent recorded none.
String? _aiSessionTitle(ToolSessionInfo session) {
  final collapsed = session.summary?.replaceAll(RegExp(r'\s+'), ' ').trim();
  return collapsed == null || collapsed.isEmpty ? null : collapsed;
}

String _aiSessionShortId(ToolSessionInfo session) =>
    session.sessionId.length <= 8
    ? session.sessionId
    : session.sessionId.substring(0, 8);

/// Builds a compact, identifiable subtitle for one recent session.
///
/// Titles commonly come from the first prompt and can repeat across
/// worktrees/subtrees, so the final cwd segment precedes recency whenever the
/// provider reports a working directory. A session without a title also shows
/// the start of its id, the only other thing that tells it apart. With nothing
/// else to show, the subtitle falls back to the tool name.
String aiSessionSubtitle(ToolSessionInfo session) {
  final parts = <String>[
    if (session.workingDirectory?.trim().isNotEmpty ?? false)
      acpCwdSummary(session.workingDirectory),
    _aiSessionWhenLabel(session),
  ].where((part) => part.isNotEmpty).toList();
  if (_aiSessionTitle(session) == null && session.sessionId.isNotEmpty) {
    if (parts.isEmpty) return _aiSessionShortId(session);
    parts.add(_aiSessionShortId(session));
  }
  return parts.isEmpty ? session.toolName : parts.join(' · ');
}

String _aiSessionRowKey(ToolSessionInfo session) =>
    '${session.toolName}\u0000${session.sessionId}';

/// Folds a newer discovery result into the rows already on screen.
///
/// Rows keep the position they were first shown at: a later emission that only
/// fills in titles or reorders by a refreshed timestamp must not move a row
/// the user is about to tap. Sessions the sheet has not shown yet are placed
/// below every shown row that precedes them in [incoming]. Rows missing from
/// [incoming] stay unless [prune] is set, because a partial emission can list
/// fewer sessions than the one before it. Agents in [retain] did not finish
/// their refresh, so keep their earlier rows even when pruning.
///
/// `shifted` reports whether a row already on screen moved, meaning one was
/// inserted above it or removed.
@visibleForTesting
({List<ToolSessionInfo> rows, bool shifted}) mergeAiSessionRows(
  List<ToolSessionInfo> shown,
  List<ToolSessionInfo> incoming, {
  required bool prune,
  Set<String> retain = const {},
}) {
  final incomingByKey = <String, ToolSessionInfo>{
    for (final session in incoming) _aiSessionRowKey(session): session,
  };
  var shifted = false;
  final rows = <ToolSessionInfo>[];
  for (final session in shown) {
    final fresh = incomingByKey[_aiSessionRowKey(session)];
    if (fresh != null) {
      rows.add(fresh);
    } else if (prune && !retain.contains(session.toolName)) {
      shifted = true;
    } else {
      rows.add(session);
    }
  }
  final placed = {for (final session in rows) _aiSessionRowKey(session)};
  var anchor = -1;
  for (final session in incoming) {
    final key = _aiSessionRowKey(session);
    if (placed.contains(key)) {
      // The lowest row seen so far: the screen order can differ from
      // [incoming], and a new row must not land between two shown ones that
      // both precede it.
      anchor = math.max(
        anchor,
        rows.indexWhere((row) => _aiSessionRowKey(row) == key),
      );
      continue;
    }
    anchor += 1;
    if (anchor < rows.length) shifted = true;
    rows.insert(anchor, session);
    placed.add(key);
  }
  return (rows: rows, shifted: shifted && shown.isNotEmpty);
}

/// Sheet content for picking a recent session.
class AiSessionPickerSheet extends StatefulWidget {
  /// Creates a picker confined to one agent, e.g. for in-place resume.
  AiSessionPickerSheet({
    required String toolName,
    required AiSessionLoader loadSessions,
    AgentLaunchTool? tool,
    int initialMaxSessions = 12,
    int sessionFetchStep = 12,
    ValueChanged<ToolSessionInfo>? onSessionLongPress,
    String? longPressHint,
    String? currentSessionId,
    String? title,
    Future<AcpSessionStatus?> Function(String sessionId)? querySessionStatus,
    bool supportsArchive = false,
    AiSessionArchiveLoader? loadSessionsWithArchiveFilter,
    Future<AcpSessionError?> Function(ToolSessionInfo session)?
    onArchiveSession,
    Future<AcpSessionError?> Function(ToolSessionInfo session)?
    onUnarchiveSession,
    bool Function(ToolSessionInfo session)? canArchiveSession,
    Key? key,
  }) : this.forAgents(
         agents: {
           toolName: AcpResumableSessionPickerConfig(
             acpSession: null,
             supportsArchive: supportsArchive,
             querySessionStatus: querySessionStatus,
             loadSessions: loadSessions,
             loadSessionsWithArchiveFilter: loadSessionsWithArchiveFilter,
             onArchiveSession: onArchiveSession,
             onUnarchiveSession: onUnarchiveSession,
             canArchiveSession: canArchiveSession,
           ),
         },
         tool: tool,
         initialMaxSessions: initialMaxSessions,
         sessionFetchStep: sessionFetchStep,
         onSessionLongPress: onSessionLongPress,
         longPressHint: longPressHint,
         currentToolName: toolName,
         currentSessionId: currentSessionId,
         title: title,
         key: key,
       );

  /// Creates a picker with a filter for the available agents.
  const AiSessionPickerSheet.forAgents({
    required this.agents,
    this.initialToolName,
    this.tool,
    this.initialMaxSessions = 12,
    this.sessionFetchStep = 12,
    this.onSessionLongPress,
    this.longPressHint,
    this.currentToolName,
    this.currentSessionId,
    this.title,
    super.key,
  });

  /// Loaders and actions keyed by the tool name on each session.
  final Map<String, AcpResumableSessionPickerConfig> agents;

  /// Agent shortcut used to enter the picker. Null shows all agents.
  final String? initialToolName;

  /// Agent owning [currentSessionId], which is only unique within an agent.
  final String? currentToolName;

  /// Canonical tool for a single-agent picker.
  final AgentLaunchTool? tool;

  /// Initial number of sessions to request.
  final int initialMaxSessions;

  /// Step to use when the user asks for more sessions.
  final int sessionFetchStep;

  /// Called when a session is held for a one-off launch-mode choice.
  final ValueChanged<ToolSessionInfo>? onSessionLongPress;

  /// One quiet line saying what holding a row does.
  final String? longPressHint;

  /// The session already open where the picker was summoned, if any.
  final String? currentSessionId;

  /// Header text. Defaults to "Resume" plus the tool name and "session".
  final String? title;

  /// Presents this picker as a bottom sheet above the terminal keyboard.
  Future<ToolSessionInfo?> show(BuildContext context) =>
      showModalBottomSheet<ToolSessionInfo>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        requestFocus: terminalOverlayRouteRequestFocus(context),
        builder: (_) => this,
      );

  @override
  State<AiSessionPickerSheet> createState() => _AiSessionPickerSheetState();
}

class _AiSessionPickerSheetState extends State<AiSessionPickerSheet> {
  static const _loadMoreScrollThreshold = 240.0;

  /// Below this many rows a filter is more chrome than help.
  static const _filterThreshold = 8;

  /// How long taps are ignored after rows moved under the finger.
  static const _shiftTapGuard = Duration(milliseconds: 350);

  static const _placeholderRowCount = 6;

  final ScrollController _scrollController = ScrollController();
  final TextEditingController _filterController = TextEditingController();
  final _titleLines = _TitleLineCache();
  final _headerKey = GlobalKey();
  // ignore: cancel_subscriptions
  StreamSubscription<DiscoveredSessionsResult>? _subscription;
  Timer? _shiftGuardTimer;
  List<ToolSessionInfo> _rows = const <ToolSessionInfo>[];
  DiscoveredSessionsResult? _latest;
  String? _error;
  String? _actionError;
  var _incomplete = false;
  String _query = '';
  AcpSessionArchiveFilter _archiveFilter = AcpSessionArchiveFilter.exclude;
  final Set<String> _busyArchiveRows = <String>{};
  final Map<String, int> _pendingArchiveRefreshGenerations = <String, int>{};
  late int _maxSessions;
  int _loadGeneration = 0;
  bool _isLoading = false;
  bool _canLoadMore = false;
  bool _showFilter = false;
  bool _rowsAwaitLayout = false;
  final _statusLookups = <String, AcpSessionStatusLookup>{};
  String? _toolName;

  bool get _supportsArchive => _toolName == null
      ? widget.agents.values.any((agent) => agent.supportsArchive)
      : widget.agents[_toolName]!.supportsArchive;

  @override
  void initState() {
    super.initState();
    _toolName = widget.agents.length == 1
        ? widget.agents.keys.single
        : widget.initialToolName;
    for (final agent in widget.agents.entries) {
      if (agent.value.querySessionStatus case final query?) {
        _statusLookups[agent.key] = AcpSessionStatusLookup(query);
      }
    }
    _maxSessions = widget.initialMaxSessions;
    _scrollController.addListener(_maybeLoadMoreForScrollPosition);
    unawaited(_loadSessions());
  }

  @override
  void dispose() {
    _loadGeneration++;
    _shiftGuardTimer?.cancel();
    _scrollController.dispose();
    _filterController.dispose();
    for (final lookup in _statusLookups.values) {
      lookup.dispose();
    }
    final previous = _subscription;
    _subscription = null;
    unawaited(previous?.cancel());
    super.dispose();
  }

  Future<void> _loadSessions({bool switchingAgent = false}) async {
    final loadGeneration = ++_loadGeneration;
    final previous = _subscription;
    _subscription = null;
    if (switchingAgent) {
      // Switching agents should not wait for an unrelated remote list RPC.
      unawaited(previous?.cancel());
    } else {
      await previous?.cancel();
      if (!mounted || loadGeneration != _loadGeneration) return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
      _incomplete = false;
      _canLoadMore = false;
      _latest = null;
    });

    final stream = loadAgentSessions(
      widget.agents,
      toolName: _toolName,
      maxPerTool: _maxSessions,
      archiveFilter: _archiveFilter,
    );
    _subscription = stream.listen(
      (result) {
        if (!mounted || loadGeneration != _loadGeneration) return;
        setState(() {
          _latest = result;
          _error = result.failureMessage;
          _incomplete = result.isIncomplete;
          _applyRows(result.sessions, prune: false);
        });
      },
      onError: (Object _) {
        if (!mounted || loadGeneration != _loadGeneration) return;
        setState(() {
          _pendingArchiveRefreshGenerations.removeWhere(
            (_, gen) => gen <= loadGeneration,
          );
          _error = 'Couldn’t load sessions. Check the connection.';
          _isLoading = false;
          _canLoadMore = false;
        });
        _subscription = null;
      },
      onDone: () {
        if (!mounted || loadGeneration != _loadGeneration) return;
        final latest = _latest;
        setState(() {
          // A failed refresh keeps what was already listed, and so does
          // one the host cut short: neither shows a session is gone.
          if (latest != null) {
            final retain = {...latest.failedTools, ...latest.incompleteTools};
            _applyRows(latest.sessions, prune: true, retain: retain);
          }
          _pendingArchiveRefreshGenerations.removeWhere(
            (_, gen) => gen <= loadGeneration,
          );
          _isLoading = false;
          _canLoadMore = latest != null && _hasFullPage(latest);
        });
        _subscription = null;
        // Until the new rows are laid out the scroll extent still
        // describes the shorter list, and a drag in that gap would read
        // as reaching the end again.
        _rowsAwaitLayout = true;
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _rowsAwaitLayout = false,
        );
      },
      cancelOnError: true,
    );
  }

  // Limits apply per agent. Two short histories do not make a full page.
  bool _hasFullPage(DiscoveredSessionsResult result) {
    final counts = <String, int>{};
    for (final session in result.sessions) {
      if (result.failedTools.contains(session.toolName)) continue;
      final count = (counts[session.toolName] ?? 0) + 1;
      if (count >= _maxSessions) return true;
      counts[session.toolName] = count;
    }
    return false;
  }

  void _applyRows(
    List<ToolSessionInfo> incoming, {
    required bool prune,
    Set<String> retain = const {},
  }) {
    final merged = mergeAiSessionRows(
      _rows,
      incoming,
      prune: prune,
      retain: retain,
    );
    final hadRows = _rows.isNotEmpty;
    final shownBefore = [
      for (final session in _filteredRows()) _aiSessionRowKey(session),
    ];
    _rows = merged.rows;
    // The filter appearing above rows already on screen pushes them down.
    var filterAppeared = false;
    if (!_showFilter && _rows.length >= _filterThreshold) {
      _showFilter = true;
      filterAppeared = hadRows;
    }
    // With a filter typed, a title arriving late can make a row match and
    // slot in above the matches already listed, though no row changed place
    // in the full list.
    var filteredShifted = false;
    if (_query.isNotEmpty && shownBefore.isNotEmpty) {
      final shownNow = [
        for (final session in _filteredRows()) _aiSessionRowKey(session),
      ];
      for (var index = 0; index < shownBefore.length; index++) {
        if (index >= shownNow.length || shownNow[index] != shownBefore[index]) {
          filteredShifted = true;
          break;
        }
      }
    }
    if (merged.shifted || filterAppeared || filteredShifted) {
      _shiftGuardTimer?.cancel();
      _shiftGuardTimer = Timer(_shiftTapGuard, () => _shiftGuardTimer = null);
    }
  }

  void _loadMore() {
    if (_isLoading) return;
    // Marked as loading here, not when the load starts a microtask later: two
    // scroll updates in one frame would otherwise each ask for more.
    setState(() {
      _maxSessions += widget.sessionFetchStep;
      _isLoading = true;
      _canLoadMore = false;
    });
    unawaited(_loadSessions());
  }

  void _maybeLoadMoreForScrollPosition() {
    if (_isLoading || _rowsAwaitLayout || !_canLoadMore) return;
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.extentAfter <= _loadMoreScrollThreshold) {
      _loadMore();
    }
  }

  void _setQuery(String value) {
    if (value == _query) return;
    setState(() => _query = value);
    // Start the matches right under the filter, not wherever the longer list
    // had been scrolled to.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final headerHeight = _headerKey.currentContext?.size?.height ?? 0;
      final position = _scrollController.position;
      if (position.pixels > headerHeight) {
        position.jumpTo(math.min(headerHeight, position.maxScrollExtent));
      }
    });
  }

  void _clearFilter() {
    _filterController.clear();
    _setQuery('');
  }

  bool _isArchiveMutationBusy(ToolSessionInfo session) =>
      _busyArchiveRows.contains(_aiSessionRowKey(session)) ||
      _pendingArchiveRefreshGenerations.containsKey(_aiSessionRowKey(session));

  void _setAgent(String? toolName) {
    if (toolName == _toolName) return;
    _toolName = toolName;
    if (!_supportsArchive) _archiveFilter = AcpSessionArchiveFilter.exclude;
    _reloadFilter(switchingAgent: true);
  }

  void _setArchiveFilter(AcpSessionArchiveFilter filter) {
    if (filter == _archiveFilter) return;
    _archiveFilter = filter;
    _reloadFilter();
  }

  void _reloadFilter({bool switchingAgent = false}) {
    _shiftGuardTimer?.cancel();
    _shiftGuardTimer = null;
    setState(() {
      _maxSessions = widget.initialMaxSessions;
      _rows = const <ToolSessionInfo>[];
      _latest = null;
      _error = null;
      _actionError = null;
      _incomplete = false;
      _canLoadMore = false;
      _pendingArchiveRefreshGenerations.clear();
    });
    unawaited(_loadSessions(switchingAgent: switchingAgent));
  }

  Future<void> _toggleArchive(ToolSessionInfo session) async {
    if (_shiftGuardTimer != null) return;
    if (_isArchiveMutationBusy(session)) return;
    final agent = widget.agents[session.toolName]!;
    final action = session.archived
        ? agent.onUnarchiveSession
        : agent.onArchiveSession;
    final targetKey = _aiSessionRowKey(session);
    if (action == null) return;
    setState(() {
      _busyArchiveRows.add(targetKey);
      _actionError = null;
    });
    AcpSessionError? error;
    try {
      error = await action(session);
    } on Object {
      error = AcpSessionError(
        kind: AcpSessionErrorKind.unknown,
        message: session.archived
            ? 'Couldn’t unarchive this session.'
            : 'Couldn’t archive this session.',
      );
    }
    if (!mounted) return;
    if (error == null) {
      final nextArchived = !session.archived;
      _statusLookups[session.toolName]?.invalidate(session.sessionId);
      if (_toolName != null && _toolName != session.toolName) {
        setState(() => _busyArchiveRows.remove(targetKey));
        return;
      }
      final removedByFilter =
          (_archiveFilter == AcpSessionArchiveFilter.exclude && nextArchived) ||
          (_archiveFilter == AcpSessionArchiveFilter.only && !nextArchived);
      // Apply the confirmed mutation locally right away so even a failed
      // follow-up refresh cannot re-enable a row with stale archive state.
      var removedIndex = -1;
      final nextRows = <ToolSessionInfo>[];
      for (var i = 0; i < _rows.length; i++) {
        final row = _rows[i];
        if (_aiSessionRowKey(row) == targetKey) {
          if (removedByFilter) {
            removedIndex = i;
          } else {
            nextRows.add(row.copyWith(archived: nextArchived));
          }
        } else {
          nextRows.add(row);
        }
      }
      if (removedIndex >= 0) {
        _shiftGuardTimer?.cancel();
        _shiftGuardTimer = Timer(_shiftTapGuard, () => _shiftGuardTimer = null);
      }
      // Keep the row non-interactive until the refresh started after this
      // mutation finishes reconciling the list.
      unawaited(_loadSessions());
      setState(() {
        _rows = nextRows;
        _busyArchiveRows.remove(targetKey);
        if (!removedByFilter) {
          _pendingArchiveRefreshGenerations[targetKey] = _loadGeneration;
        }
        _actionError = null;
      });
    } else {
      setState(() {
        _busyArchiveRows.remove(targetKey);
        _actionError = error!.message;
      });
    }
  }

  bool _isCurrent(ToolSessionInfo session) =>
      session.toolName == widget.currentToolName &&
      session.sessionId == widget.currentSessionId;

  void _pick(ToolSessionInfo session) {
    if (_shiftGuardTimer != null || _isArchiveMutationBusy(session)) {
      return;
    }
    Navigator.of(context).pop(session);
  }

  void _hold(ToolSessionInfo session) {
    if (_shiftGuardTimer != null || _isArchiveMutationBusy(session)) {
      return;
    }
    widget.onSessionLongPress!(session);
    Navigator.of(context).pop();
  }

  List<ToolSessionInfo> _filteredRows() {
    final tokens = _query
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) return _rows;
    return [
      for (final session in _rows)
        if (_matches(session, tokens)) session,
    ];
  }

  static bool _matches(ToolSessionInfo session, List<String> tokens) {
    final haystack =
        '${session.summary ?? ''}\n${session.workingDirectory ?? ''}\n'
                '${session.sessionId}'
            .toLowerCase();
    return tokens.every(haystack.contains);
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);
    final keyboardInset = mediaQuery.viewInsets.bottom;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // A fixed height: a sheet that grew with each emission would move
          // every row while the list is still filling in.
          final preferred = math.max(mediaQuery.size.height * 0.68, 360);
          final available = constraints.hasBoundedHeight
              ? constraints.maxHeight
              : preferred.toDouble();
          return SizedBox(
            height: math.min(preferred.toDouble(), available),
            child: _buildContent(context, mediaQuery),
          );
        },
      ),
    );
  }

  Widget _buildContent(BuildContext context, MediaQueryData mediaQuery) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    // Shown while loading too, so it is already in place when rows arrive.
    final hint =
        widget.onSessionLongPress == null || (_rows.isEmpty && !_isLoading)
        ? null
        : widget.longPressHint;
    final rows = _filteredRows();
    final refreshFailed = _error != null && _rows.isNotEmpty;
    // The host stopped answering part-way: the rows are real, but a session
    // the user is looking for may not be among them.
    final listCutShort =
        !refreshFailed && !_isLoading && _incomplete && _rows.isNotEmpty;
    final showsNotice = refreshFailed || listCutShort;
    final showsActionError = _actionError != null;
    final showsBottomBar = showsNotice || showsActionError;
    final safeBottom = mediaQuery.padding.bottom;
    final sheetColor =
        theme.bottomSheetTheme.backgroundColor ??
        colorScheme.surfaceContainerLow;

    // Everything above the rows scrolls with them, so large text or an open
    // keyboard costs rows instead of overflowing; only the filter stays put.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Scrollbar(
            controller: _scrollController,
            child: CustomScrollView(
              controller: _scrollController,
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    key: _headerKey,
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          FluttyTheme.spacingMd,
                          0,
                          FluttyTheme.spacingMd,
                          FluttyTheme.spacingSm,
                        ),
                        child: _buildHeader(theme),
                      ),
                      if (widget.agents.length > 1) _buildAgentFilter(),
                      if (_supportsArchive)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            FluttyTheme.spacingMd,
                            0,
                            FluttyTheme.spacingMd,
                            FluttyTheme.spacingSm,
                          ),
                          child: _buildArchiveFilter(theme),
                        ),
                      if (hint != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            FluttyTheme.spacingMd,
                            0,
                            FluttyTheme.spacingMd,
                            FluttyTheme.spacingSm,
                          ),
                          child: Text(
                            hint,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (_showFilter || _query.isNotEmpty)
                  PinnedHeaderSliver(
                    child: ColoredBox(
                      color: sheetColor,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          FluttyTheme.spacingMd,
                          FluttyTheme.spacingXs,
                          FluttyTheme.spacingMd,
                          FluttyTheme.spacingSm,
                        ),
                        child: _buildFilterField(theme),
                      ),
                    ),
                  ),
                _buildBody(theme, rows, showsBottomBar ? 0 : safeBottom),
              ],
            ),
          ),
        ),
        if (_actionError case final actionError?)
          _buildActionErrorNotice(
            theme,
            showsNotice ? 0 : safeBottom,
            actionError,
          ),
        if (showsNotice)
          _buildRefreshNotice(
            theme,
            safeBottom,
            refreshFailed
                ? _toolName == null
                      ? _error!
                      : 'Couldn’t refresh. This list may be out of date.'
                : 'The host answered slowly. Some sessions may be missing.',
            failed: refreshFailed,
          ),
      ],
    );
  }

  Widget _buildBody(
    ThemeData theme,
    List<ToolSessionInfo> rows,
    double bottomInset,
  ) {
    if (rows.isNotEmpty) return _buildRows(rows, bottomInset);
    if (_rows.isNotEmpty) {
      return _buildFilling(
        bottomInset,
        BrandEmptyState(
          title: 'no matches',
          message: 'No session here matches “${_query.trim()}”.',
          secondaryActions: [
            BrandEmptyAction(
              icon: Icons.filter_list_off,
              label: 'Clear filter',
              onTap: _clearFilter,
            ),
          ],
        ),
      );
    }
    if (_isLoading) {
      // Outlines of rows, so the sheet never opens blank.
      return SliverToBoxAdapter(
        child: Semantics(
          label: 'Loading sessions',
          child: ExcludeSemantics(
            child: Column(
              key: const ValueKey<String>('ai-session-picker-placeholders'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var index = 0; index < _placeholderRowCount; index++)
                  _AiSessionPlaceholderRow(index: index),
              ],
            ),
          ),
        ),
      );
    }
    final colorScheme = theme.colorScheme;
    if (_error case final error?) {
      return _buildFilling(
        bottomInset,
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, color: colorScheme.error, size: 28),
            const SizedBox(height: FluttyTheme.spacingMd),
            Text(
              error,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: FluttyTheme.spacingMd),
            OutlinedButton(
              onPressed: () => unawaited(_loadSessions()),
              child: const Text('Retry'),
            ),
          ],
        ),
      );
    }
    final archivedOnly =
        _supportsArchive && _archiveFilter == AcpSessionArchiveFilter.only;
    return _buildFilling(
      bottomInset,
      BrandEmptyState(
        title: archivedOnly ? 'no archived sessions' : 'no sessions yet',
        message: switch ((_toolName, archivedOnly)) {
          (null, true) => 'No agents have archived sessions here.',
          (null, false) => 'No agents have sessions here yet.',
          (final name?, true) => '$name has no archived sessions here.',
          (final name?, false) => '$name has nothing to pick up here.',
        },
        secondaryActions: [
          BrandEmptyAction(
            icon: Icons.refresh,
            label: 'Refresh',
            onTap: () => unawaited(_loadSessions()),
          ),
        ],
      ),
    );
  }

  /// Centers [child] in the space the rows would take.
  Widget _buildFilling(double bottomInset, Widget child) => SliverFillRemaining(
    hasScrollBody: false,
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        FluttyTheme.spacingLg,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingLg,
        FluttyTheme.spacingMd + bottomInset,
      ),
      child: Center(child: child),
    ),
  );

  Widget _buildRows(List<ToolSessionInfo> rows, double bottomInset) {
    final loadingMore = _isLoading && _maxSessions > widget.initialMaxSessions;
    final hasFooter = loadingMore || _canLoadMore;
    final indexByKey = <String, int>{
      for (var index = 0; index < rows.length; index++)
        _aiSessionRowKey(rows[index]): index,
    };
    final hold = widget.onSessionLongPress == null ? null : _hold;
    return SliverPadding(
      padding: EdgeInsets.only(bottom: bottomInset),
      sliver: SliverList.builder(
        itemCount: rows.length + (hasFooter ? 1 : 0),
        findChildIndexCallback: (key) =>
            key is ValueKey<String> ? indexByKey[key.value] : null,
        itemBuilder: (context, index) {
          if (index >= rows.length) {
            return loadingMore
                ? const ExcludeSemantics(
                    child: _AiSessionPlaceholderRow(index: 0),
                  )
                : Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: FluttyTheme.spacingXs,
                      ),
                      child: TextButton(
                        onPressed: _loadMore,
                        child: const Text('Show older sessions'),
                      ),
                    ),
                  );
          }
          final session = rows[index];
          final isCurrent = _isCurrent(session);
          final rowKey = ValueKey<String>(_aiSessionRowKey(session));
          final agent = widget.agents[session.toolName]!;
          final canToggleArchive =
              agent.supportsArchive &&
              !isCurrent &&
              (session.archived
                  ? agent.onUnarchiveSession != null
                  : agent.onArchiveSession != null &&
                        (agent.canArchiveSession?.call(session) ?? true));
          final archiveBusy = _isArchiveMutationBusy(session);
          Widget row({required bool open, Key? key}) => _AiSessionRow(
            key: key,
            session: session,
            isCurrent: isCurrent,
            isOpen: open,
            showTool: _toolName == null,
            showArchiveBadge: agent.supportsArchive && session.archived,
            archiveActionBusy: archiveBusy,
            onToggleArchive: canToggleArchive
                ? () => unawaited(_toggleArchive(session))
                : null,
            titleLines: _titleLines,
            longPressHint: widget.longPressHint,
            onTap: isCurrent || archiveBusy ? null : () => _pick(session),
            onLongPress: isCurrent || archiveBusy || hold == null
                ? null
                : () => hold(session),
          );
          final lookup = _statusLookups[session.toolName];
          // The open session is the current one; archived sessions are closed
          // by spec (`session/archive`) and must never display an open marker.
          if (lookup == null || isCurrent || session.archived) {
            return row(open: false, key: rowKey);
          }
          return AcpSessionStatusRequest(
            key: rowKey,
            lookup: lookup,
            sessionId: session.sessionId,
            builder: (context, open) => row(open: open),
          );
        },
      ),
    );
  }

  Widget _buildAgentFilter() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: FluttyTheme.spacingMd),
    child: Row(
      spacing: FluttyTheme.spacingSm,
      children: [
        for (final name in <String?>[null, ...widget.agents.keys])
          ChoiceChip(
            label: Text(name ?? 'All agents'),
            labelPadding: const EdgeInsets.symmetric(horizontal: 4),
            selected: name == _toolName,
            onSelected: (_) => _setAgent(name),
          ),
      ],
    ),
  );

  Widget _buildArchiveFilter(ThemeData theme) =>
      SegmentedButton<AcpSessionArchiveFilter>(
        key: const ValueKey<String>('ai-session-picker-archive-filter'),
        segments: const [
          ButtonSegment<AcpSessionArchiveFilter>(
            value: AcpSessionArchiveFilter.exclude,
            label: Text('Active'),
          ),
          ButtonSegment<AcpSessionArchiveFilter>(
            value: AcpSessionArchiveFilter.include,
            label: Text('All'),
          ),
          ButtonSegment<AcpSessionArchiveFilter>(
            value: AcpSessionArchiveFilter.only,
            label: Text('Archived'),
          ),
        ],
        selected: <AcpSessionArchiveFilter>{_archiveFilter},
        showSelectedIcon: false,
        onSelectionChanged: (selection) => _setArchiveFilter(selection.single),
      );

  Widget _buildActionErrorNotice(
    ThemeData theme,
    double bottomInset,
    String message,
  ) {
    final colorScheme = theme.colorScheme;
    return DecoratedBox(
      key: const ValueKey<String>('ai-session-picker-action-error'),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: colorScheme.outline.withValues(alpha: 0.4)),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs + bottomInset,
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline, color: colorScheme.error, size: 18),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Dismiss error',
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => setState(() => _actionError = null),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final colorScheme = theme.colorScheme;
    return Row(
      children: [
        if (widget.agents.length == 1) ...[
          AgentToolIcon(
            tool: widget.tool,
            toolName: _toolName,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
        ],
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              widget.title ??
                  (widget.agents.length == 1
                      ? 'Resume $_toolName session'
                      : 'Resume session'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: FluttyTheme.displayMono(
                fontSize: 18,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ),
        if (_isLoading) ...[
          const SizedBox(width: FluttyTheme.spacingSm),
          Semantics(
            key: const ValueKey<String>('ai-session-picker-loading'),
            liveRegion: true,
            label: 'Loading sessions',
            child: const CursorBlock(size: 16),
          ),
        ],
      ],
    );
  }

  Widget _buildFilterField(ThemeData theme) {
    final colorScheme = theme.colorScheme;
    return TextField(
      key: const ValueKey<String>('ai-session-picker-filter'),
      controller: _filterController,
      onChanged: _setQuery,
      textInputAction: TextInputAction.search,
      style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurface),
      decoration: InputDecoration(
        isDense: true,
        hintText: 'Filter sessions',
        hintStyle: theme.textTheme.bodyMedium?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
        contentPadding: const EdgeInsets.symmetric(vertical: 12),
        prefixIcon: Icon(
          Icons.search,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
        prefixIconConstraints: const BoxConstraints(
          minWidth: 44,
          minHeight: 44,
        ),
        // Always laid out, so the field keeps its height when it appears.
        suffixIcon: Visibility(
          visible: _query.isNotEmpty,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: IconButton(
            tooltip: 'Clear filter',
            icon: const Icon(Icons.close, size: 18),
            color: colorScheme.onSurfaceVariant,
            style: IconButton.styleFrom(
              minimumSize: const Size.square(44),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: _clearFilter,
          ),
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 44,
          minHeight: 44,
        ),
      ),
    );
  }

  Widget _buildRefreshNotice(
    ThemeData theme,
    double bottomInset,
    String message, {
    required bool failed,
  }) {
    final colorScheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: colorScheme.outline.withValues(alpha: 0.4)),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs,
          FluttyTheme.spacingXs + bottomInset,
        ),
        child: Row(
          children: [
            Icon(
              failed ? Icons.error_outline : Icons.hourglass_bottom,
              color: failed ? colorScheme.error : colorScheme.onSurfaceVariant,
              size: 18,
            ),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
            ),
            TextButton(
              onPressed: _isLoading ? null : () => unawaited(_loadSessions()),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Remembers how many lines each row's title first took.
///
/// A row whose title is replaced by a later emission keeps the height it was
/// first laid out at; otherwise every row below it would move. A row is
/// measured again when its width or the text scale changes.
class _TitleLineCache {
  final Map<String, (Object, int)> _lines = <String, (Object, int)>{};

  int resolve(String rowKey, Object layout, int Function() measure) {
    final cached = _lines[rowKey];
    if (cached != null && cached.$1 == layout) return cached.$2;
    final lines = measure();
    _lines[rowKey] = (layout, lines);
    return lines;
  }
}

class _AiSessionRow extends StatelessWidget {
  const _AiSessionRow({
    required this.session,
    required this.isCurrent,
    required this.titleLines,
    required this.onTap,
    required this.onLongPress,
    this.showTool = false,
    this.isOpen = false,
    this.showArchiveBadge = false,
    this.archiveActionBusy = false,
    this.onToggleArchive,
    this.longPressHint,
    super.key,
  });

  static const _maxTitleLines = 2;

  final ToolSessionInfo session;
  final bool isCurrent;
  final bool showTool;

  /// Whether the agent holds this session open.
  final bool isOpen;

  /// Whether to show a subtle badge marking an archived session.
  final bool showArchiveBadge;

  /// Whether an archive/unarchive request for this row is in flight.
  final bool archiveActionBusy;

  /// Archives or unarchives this session without picking it.
  final VoidCallback? onToggleArchive;
  final _TitleLineCache titleLines;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final String? longPressHint;

  String _semanticLabel(String title) {
    final directory = session.workingDirectory?.trim() ?? '';
    final folder = directory
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .lastOrNull;
    final when = _aiSessionWhenLabel(session);
    return [
      title,
      if (showTool) session.toolName,
      // The short id is all that tells two untitled sessions apart.
      if (_aiSessionTitle(session) == null) _aiSessionShortId(session),
      if (folder != null) 'in $folder',
      if (when.isNotEmpty) when,
      if (showArchiveBadge) 'archived',
      if (isCurrent) 'current session',
      if (isOpen && !isCurrent) kAcpSessionOpenSemantics,
    ].join(', ');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final sessionTitle = _aiSessionTitle(session);
    final title = sessionTitle ?? 'Untitled session';
    final muted = colorScheme.onSurfaceVariant;
    final titleStyle = (theme.textTheme.bodyMedium ?? const TextStyle())
        .copyWith(
          fontSize: 15,
          height: 1.3,
          fontWeight: FontWeight.w500,
          color: sessionTitle == null || isCurrent
              ? muted
              : colorScheme.onSurface,
        );
    final metaStyle = FluttyTheme.monoStyle.copyWith(
      fontSize: 12,
      height: 1.3,
      color: muted,
    );
    final textScaler = MediaQuery.textScalerOf(context);
    // Large text leaves no room for a label beside the title.
    final trailingMarker = textScaler.scale(12) <= 16;
    final hasArchiveAction = onToggleArchive != null || archiveActionBusy;
    final subtitle = aiSessionSubtitle(session);
    final subtitleParts = <String>[
      if (showTool && subtitle != session.toolName) session.toolName,
      if (isCurrent && !trailingMarker) 'current',
      if (showArchiveBadge && !trailingMarker) 'archived',
      subtitle,
    ];

    final content = Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      selected: isCurrent,
      label: _semanticLabel(title),
      onTap: onTap,
      onLongPress: onLongPress,
      onLongPressHint: onLongPress == null ? null : longPressHint,
      child: ExcludeSemantics(
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                FluttyTheme.spacingMd,
                10,
                hasArchiveAction
                    ? FluttyTheme.spacingXs
                    : FluttyTheme.spacingMd,
                10,
              ),
              child: Row(
                children: [
                  if (showTool) ...[
                    AgentToolIcon(tool: session.tool, color: muted),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final painter = TextPainter(
                              text: TextSpan(text: title, style: titleStyle),
                              textDirection: Directionality.of(context),
                              textScaler: textScaler,
                              maxLines: _maxTitleLines,
                            )..layout(maxWidth: constraints.maxWidth);
                            final lineHeight = painter.preferredLineHeight;
                            final lines = titleLines.resolve(
                              _aiSessionRowKey(session),
                              (constraints.maxWidth, textScaler),
                              () => painter.computeLineMetrics().length.clamp(
                                1,
                                _maxTitleLines,
                              ),
                            );
                            painter.dispose();
                            return SizedBox(
                              height: lineHeight * lines,
                              child: Align(
                                alignment: AlignmentDirectional.topStart,
                                child: Text(
                                  title,
                                  maxLines: lines,
                                  overflow: TextOverflow.ellipsis,
                                  style: titleStyle,
                                ),
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 3),
                        // The open marker leads this one line, so it never
                        // changes the row's height when it arrives.
                        AcpSessionOpenPrefixed(
                          open: isOpen && !isCurrent,
                          style: metaStyle,
                          child: Text(
                            subtitleParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: metaStyle,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (showArchiveBadge && trailingMarker) ...[
                    const SizedBox(width: FluttyTheme.spacingSm),
                    DecoratedBox(
                      key: ValueKey<String>(
                        'ai-session-archived-badge-${session.sessionId}',
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: colorScheme.outlineVariant),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          'Archived',
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 11,
                            color: muted,
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (isCurrent && trailingMarker) ...[
                    const SizedBox(width: FluttyTheme.spacingMd),
                    Text('current', style: metaStyle),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (!hasArchiveAction) return content;

    return Row(
      children: [
        Expanded(child: content),
        Padding(
          padding: const EdgeInsets.only(right: FluttyTheme.spacingXs),
          child: IconButton(
            key: ValueKey<String>(
              'ai-session-archive-action-${session.sessionId}',
            ),
            tooltip: session.archived ? 'Unarchive session' : 'Archive session',
            color: muted,
            style: IconButton.styleFrom(
              minimumSize: const Size.square(44),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: archiveActionBusy ? null : onToggleArchive,
            icon: archiveActionBusy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                  )
                : Icon(
                    session.archived
                        ? Icons.unarchive_outlined
                        : Icons.archive_outlined,
                    size: 20,
                  ),
          ),
        ),
      ],
    );
  }
}

/// A still outline of a row, shown before any session is known.
class _AiSessionPlaceholderRow extends StatelessWidget {
  const _AiSessionPlaceholderRow({required this.index});

  static const _titleWidths = <double>[0.72, 0.5, 0.84, 0.6, 0.78, 0.44];

  final int index;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurface
        .withValues(alpha: 0.08);
    Widget bar(double widthFactor, double height) => FractionallySizedBox(
      widthFactor: widthFactor,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(4),
        ),
        child: SizedBox(height: height),
      ),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: FluttyTheme.spacingMd,
          vertical: 13,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            bar(_titleWidths[index % _titleWidths.length], 13),
            const SizedBox(height: 8),
            bar(0.3, 9),
          ],
        ),
      ),
    );
  }
}
