part of '../home_screen.dart';

// Project icons, host dots and the window guide share one column, and every
// name starts at the same edge.
const _projectIconSize = 20.0;
const _projectInset = 18.0;
const _projectSpine = _projectInset + _projectIconSize / 2;
const _projectTextGap = 12.0;
const _projectsFooter = 24.0;

/// Hosts and connections arranged by project, then host, then window.
///
/// Pinned projects come first, then open ones. They hold their place while
/// agents work. Only pinning, opening or closing a project moves it.
class _ProjectsView extends ConsumerStatefulWidget {
  const _ProjectsView({
    required this.hosts,
    required this.query,
    required this.header,
  });

  final List<Host> hosts;
  final String query;

  /// Shown above the projects while no search narrows them.
  final Widget header;

  @override
  ConsumerState<_ProjectsView> createState() => _ProjectsViewState();
}

class _ProjectsViewState extends ConsumerState<_ProjectsView> {
  /// Most space that may stay below the list after a project collapses.
  double _heldSpace = 0;

  /// Collapses the project of [header] without moving that header.
  ///
  /// Rows that scrolled under it go away, so the list scrolls back to the
  /// start of the project. Near the end, space below stands in for the rows.
  void _holdPlace(BuildContext header) {
    _heldSpace = double.infinity;
    final sliver = header
        .findAncestorRenderObjectOfType<RenderSliverMainAxisGroup>();
    if (sliver == null) return;
    final position = Scrollable.of(header).position;
    final start = sliver.constraints.precedingScrollExtent;
    if (position.pixels > start) position.jumpTo(start);
  }

  @override
  Widget build(BuildContext context) {
    final _ProjectsView(:hosts, :query, :header) = widget;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final overview = groupByProject(
      hosts: hosts,
      connections: [
        // The provider lists the newest first, entries the oldest.
        for (final id in ref.watch(connectionIdsProvider).reversed)
          if (sessions.getActiveConnection(id)?.hostId case final hostId?)
            (
              id: id,
              hostId: hostId,
              project: ref.watch(connectionWorkspaceProvider(id)),
              backend: ref.watch(_connectionMuxBackendProvider(id)),
              agentWorkspace: ref
                  .watch(hostAgentBadgePreferencesProvider(hostId))
                  .asData
                  ?.value
                  .sessionName,
            ),
      ],
      pinned: ref.watch(homePinnedProjectsNotifierProvider),
      includeDefaultWorkspaces: query.isNotEmpty,
    );
    final collapsed = ref.watch(homeCollapsedProjectsNotifierProvider);
    // A search opens every project, so no match stays out of sight.
    bool isCollapsed(ProjectGroup group) =>
        query.isEmpty && collapsed.contains(group.key);
    // Each connection belongs to one entry. Its first ID also identifies
    // the entry when it is reconstructed for a default workspace.
    final hits = <int, _ProjectRows>{};
    final searched = <int>{};
    final failed = <_ProjectWindowList>[];
    final defaultOwners =
        <(int, String, RemoteMuxBackend, String, String?), int>{};
    var loading = false;
    bool matchesWindow(ProjectHostEntry entry) {
      if (entry.connectionIds.isEmpty) return false;
      final rows = _projectRows(ref, entry, searching: true);
      final lists = <_ProjectWindowList>[];
      for (final list in rows.lists) {
        final id = list.session.connectionId;
        if (list.backend == RemoteMuxBackend.monkeyMux) searched.add(id);
        // Only a change in membership needs to rebuild the projects list.
        final found = ref.watch(
          _searchableWindows(list).select((snapshot) {
            if (snapshot == null) return null;
            return (
              matches: _matchingWindows(snapshot.entries, query).isNotEmpty,
              failed: snapshot.failed,
              serverId: snapshot.serverId,
            );
          }),
        );
        if (found == null) {
          loading = true;
          continue;
        }
        if (found.failed) failed.add(list);
        if (!found.matches) continue;
        lists.add(list);
        // Default workspaces have one row per connection. Among the lists
        // that actually supply a match, show the newest attachment once.
        if (entry.project.name.isEmpty) {
          defaultOwners[(
                entry.hostId,
                list.endpoint,
                list.backend,
                list.workspace,
                list.backend == RemoteMuxBackend.monkeyMux
                    ? found.serverId
                    : list.extraFlags,
              )] =
              id;
        }
      }
      final shells = [
        for (final id in rows.shells)
          if ('shell #$id'.contains(query)) id,
      ];
      if (lists.isEmpty && shells.isEmpty) return false;
      hits[entry.connectionIds.first] = (lists: lists, shells: shells);
      return true;
    }

    final visible = filterProjects(
      overview,
      query,
      hosts: hosts,
      matchesWindow: matchesWindow,
    );
    final owners = defaultOwners.values.toSet();
    final hostById = {for (final host in hosts) host.id: host};
    final hasPinned = visible.pinned.isNotEmpty;
    final hasProjects =
        hasPinned || visible.open.isNotEmpty || visible.saved.isNotEmpty;
    final hasOthers =
        visible.hosts.isNotEmpty || visible.connections.isNotEmpty;
    Widget results(Widget child) =>
        _SearchTitleViewer(connectionIds: searched, child: child);
    if (query.isNotEmpty && !hasProjects && !hasOthers && failed.isEmpty) {
      return results(
        loading
            ? const BrandListSkeleton()
            : const LibraryNoResults('projects'),
      );
    }

    _ProjectHeader headerOf(ProjectGroup group) => _ProjectHeader(
      group: group,
      isCollapsed: isCollapsed(group),
      onCollapse: query.isEmpty ? _holdPlace : null,
    );
    Widget openProject(ProjectGroup group) => SliverMainAxisGroup(
      key: ValueKey('project-${group.key}'),
      slivers: [
        PinnedHeaderSliver(child: headerOf(group)),
        if (!isCollapsed(group))
          SliverList.list(
            children: [
              for (final entry in group.hosts)
                _ProjectHostSection(
                  key: ValueKey((entry.hostId, entry.project.name)),
                  entry: entry,
                  hits: hits[entry.connectionIds.firstOrNull],
                  query: query,
                ),
            ],
          ),
        const SliverToBoxAdapter(child: _ProjectDivider()),
      ],
    );
    Widget savedProject(ProjectGroup group) => Column(
      key: ValueKey('project-${group.key}'),
      children: [
        // One host needs no level of its own until windows open.
        if (group.hosts.length == 1)
          _ProjectHostRow(entry: group.hosts.single, compact: true)
        else ...[
          headerOf(group),
          if (!isCollapsed(group))
            for (final entry in group.hosts) _ProjectHostRow(entry: entry),
        ],
        const _ProjectDivider(),
      ],
    );
    final scrollView = CustomScrollView(
      // Keeps its place when home changes layout or tab and builds it anew.
      key: PageStorageKey(
        query.isEmpty ? 'home-projects' : 'filtered-projects',
      ),
      slivers: [
        if (query.isEmpty) SliverToBoxAdapter(child: header),
        if (failed.isNotEmpty)
          SliverToBoxAdapter(
            child: _WindowSearchRetry(
              onRetry: () {
                for (final list in failed) {
                  ref.invalidate(_projectWindows(list));
                }
              },
            ),
          ),
        if (hasPinned) ...[
          const _ProjectsHeading('pinned'),
          for (final group in visible.pinned)
            if (group.isOpen)
              openProject(group)
            else
              SliverToBoxAdapter(child: savedProject(group)),
        ],
        if (visible.open.isNotEmpty) ...[
          if (hasPinned || visible.saved.isNotEmpty || hasOthers)
            const _ProjectsHeading('open'),
          for (final group in visible.open) openProject(group),
        ],
        if (visible.saved.isNotEmpty) ...[
          if (hasPinned || visible.open.isNotEmpty || hasOthers)
            const _ProjectsHeading('saved'),
          SliverList.builder(
            itemCount: visible.saved.length,
            itemBuilder: (context, index) => savedProject(visible.saved[index]),
          ),
        ],
        if (hasOthers) ...[
          if (hasProjects) const _ProjectsHeading('no project'),
          SliverList.list(
            children: [
              for (final connection in visible.connections)
                if (!hits.containsKey(connection.id) ||
                    owners.contains(connection.id))
                  _ProjectHostSection(
                    key: ValueKey('project-connection-${connection.id}'),
                    entry: unassignedEntry(
                      connection,
                      hostById[connection.hostId],
                    ),
                    hits: hits[connection.id],
                    query: query,
                  ),
              for (final host in visible.hosts)
                _HostRow(
                  key: ValueKey('project-host-${host.id}'),
                  host: host,
                  reorderHandle: null,
                  showProjects: false,
                ),
            ],
          ),
        ],
        SliverLayoutBuilder(
          builder: (context, constraints) {
            // Only what is on screen is needed, and scrolling back uses it up.
            _heldSpace = min(
              _heldSpace,
              constraints.scrollOffset + constraints.remainingPaintExtent,
            );
            return SliverToBoxAdapter(
              child: SizedBox(height: max(_projectsFooter, _heldSpace)),
            );
          },
        ),
      ],
    );
    return results(scrollView);
  }
}

class _WindowSearchRetry extends StatelessWidget {
  const _WindowSearchRetry({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => ListTile(
    title: const Text('Couldn’t search all windows'),
    trailing: TextButton(onPressed: onRetry, child: const Text('Retry')),
  );
}

// A rename can make a window match even when no result row exists yet.
class _SearchTitleViewer extends ConnectionViewer {
  const _SearchTitleViewer({required this.connectionIds, required super.child});

  @override
  final Set<int> connectionIds;

  @override
  Provider<ConnectionViewers> get viewers => windowTitleViewersProvider;
}

class _ProjectsHeading extends StatelessWidget {
  const _ProjectsHeading(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => SliverToBoxAdapter(
    child: Semantics(
      header: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(_projectInset, 20, 14, 6),
        child: Text(
          title,
          style: FluttyTheme.displayMono(
            fontSize: 13,
            letterSpacing: 0,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    ),
  );
}

class _ProjectDivider extends StatelessWidget {
  const _ProjectDivider();

  @override
  Widget build(BuildContext context) =>
      Divider(height: 1, color: Theme.of(context).colorScheme.outlineVariant);
}

/// A project's name, which collapses its hosts and windows and stays on screen
/// while they scroll under it.
class _ProjectHeader extends ConsumerWidget {
  const _ProjectHeader({
    required this.group,
    required this.isCollapsed,
    required this.onCollapse,
  });

  final ProjectGroup group;
  final bool isCollapsed;

  /// Called with the header's context just before it collapses. Null while
  /// the project has to stay open.
  final void Function(BuildContext header)? onCollapse;

  void _toggle(BuildContext context, WidgetRef ref) {
    if (!isCollapsed) onCollapse?.call(context);
    unawaited(
      ref
          .read(homeCollapsedProjectsNotifierProvider.notifier)
          .toggle(group.key),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canCollapse = onCollapse != null;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    // One host can save names that differ only by case.
    final hostCount = {for (final entry in group.hosts) entry.hostId}.length;
    final label = hostCount > 1
        ? '$hostCount hosts'
        : isCollapsed
        ? _projectHostName(ref, group.hosts.first)
        : null;
    Widget buildRow(BuildContext context, BoxConstraints constraints) => Row(
      children: [
        Icon(
          group.isOpen ? Icons.folder_open_rounded : Icons.folder_outlined,
          size: _projectIconSize,
          color: group.isOpen
              ? colors.onPrimaryContainer
              : colors.onSurfaceVariant,
        ),
        const SizedBox(width: _projectTextGap),
        Expanded(
          child: Text(
            group.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: FluttyTheme.itemTitle(theme, fontSize: 16, selected: true),
          ),
        ),
        if (isCollapsed && group.isOpen) _ProjectAttention(group: group),
        if (label != null) ...[
          const SizedBox(width: 8),
          ConstrainedBox(
            // The project's own name keeps most of the line.
            constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.35),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        ],
        if (canCollapse) ...[
          const SizedBox(width: 8),
          Icon(
            isCollapsed ? Icons.expand_more : Icons.expand_less,
            size: 22,
            color: colors.onSurfaceVariant,
          ),
        ],
      ],
    );
    return Material(
      color: theme.scaffoldBackgroundColor,
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              button: canCollapse,
              expanded: canCollapse ? !isCollapsed : null,
              child: InkWell(
                onTap: canCollapse ? () => _toggle(context, ref) : null,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: _projectInset,
                    ),
                    child: LayoutBuilder(builder: buildRow),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 8),
            child: _ProjectPinButton(group: group),
          ),
        ],
      ),
    );
  }
}

/// Windows in a collapsed project whose agents wait for the user.
class _ProjectAttention extends ConsumerStatefulWidget {
  const _ProjectAttention({required this.group});

  final ProjectGroup group;

  @override
  ConsumerState<_ProjectAttention> createState() => _ProjectAttentionState();
}

class _ProjectAttentionState extends ConsumerState<_ProjectAttention> {
  List<AttentionReason> _alerts = const [];

  @override
  Widget build(BuildContext context) {
    // Under a menu or another screen, keep the last count without polling.
    if (attentionSurfaceVisible(context)) {
      _alerts = watchWaitingWindows(ref, [
        for (final entry in widget.group.hosts) ...entry.connectionIds,
      ], includeTaskRequests: ref.watch(muxInboxViewProvider));
    }
    final alerts = _alerts;
    if (alerts.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 8),
      child: _AttentionCount(alerts),
    );
  }
}

({IconData icon, String label}) _projectPinAction({required bool pinned}) =>
    pinned
    ? (icon: Icons.push_pin, label: 'Unpin')
    : (icon: Icons.push_pin_outlined, label: 'Pin to top');

class _ProjectPinButton extends ConsumerWidget {
  const _ProjectPinButton({required this.group});

  final ProjectGroup group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final action = _projectPinAction(
      pinned: ref.watch(
        homePinnedProjectsNotifierProvider.select(
          (pinned) => pinned.contains(group.key),
        ),
      ),
    );
    return IconButton(
      onPressed: () => unawaited(
        ref.read(homePinnedProjectsNotifierProvider.notifier).toggle(group.key),
      ),
      tooltip: '${action.label}: ${group.name}',
      icon: Icon(action.icon, size: 18),
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
  }
}

String _projectHostName(WidgetRef ref, ProjectHostEntry entry) =>
    entry.host?.label ??
    (entry.connectionIds.isEmpty
        ? null
        : ref
              .read(activeSessionsProvider.notifier)
              .getActiveConnection(entry.connectionIds.last)
              ?.config
              .hostLabel) ??
    'Host ${entry.hostId}';

/// The connection that speaks for [ids]: the newest one that is connected.
int? _leadConnection(Iterable<int> ids, Map<int, SshConnectionState> states) =>
    ids.where((id) => states[id] == SshConnectionState.connected).lastOrNull ??
    ids.lastOrNull;

typedef _ProjectWindowList = ({
  SshSession session,
  String endpoint,
  bool searchable,
  RemoteMuxBackend backend,
  String workspace,
  String? extraFlags,
});

typedef _ProjectRows = ({List<int> shells, List<_ProjectWindowList> lists});

/// Search and display must agree on which attachment owns each window list.
_ProjectRows _projectRows(
  WidgetRef ref,
  ProjectHostEntry entry, {
  required bool searching,
}) {
  final ids = entry.connectionIds;
  // Plain shells have no window list, so each connection is a window, even
  // once the user starts tmux inside one of them.
  final shells = <int>[];
  // Attachments of one login and multiplexer show the same windows. An
  // edited host can still have its old ones open, with their own windows.
  // The newest attachment listed here wins. One shown as a shell, or under
  // another project, must not take the windows away from this project.
  final lists = <(String, RemoteMuxBackend?), _ProjectWindowList>{};
  final sessions = ref.read(activeSessionsProvider.notifier);
  for (final id in ids) {
    final assignment = ref.watch(connectionProjectProvider(id));
    final live = ref.watch(
      activeConnectionProvider(id).select(
        (c) => c == null
            ? null
            : (
                connected: c.state == SshConnectionState.connected,
                backend: c.remoteMuxBackend,
                workspace: c.remoteMuxSessionName?.trim() ?? '',
                endpoint: c.endpointKey,
              ),
      ),
    );
    if (live == null) continue;
    if (ids.length > 1 && assignment != null && assignment.backend == null) {
      shells.add(id);
      continue;
    }
    final backend = live.backend ?? assignment?.backend;
    if (live.connected && (backend != null || assignment == null)) {
      final session = sessions.getSession(id);
      if (session == null) continue;
      final resolved =
          backend ??
          RemoteMuxBackendPresentation.fromStorageValue(
            entry.host?.remoteMuxBackend,
          ) ??
          RemoteMuxBackend.tmux;
      lists[(live.endpoint, backend)] = (
        session: session,
        endpoint: live.endpoint,
        backend: resolved,
        // Browsing tmux joins the terminal's normal lookup, which may use
        // cached titles during backoff. Confirm once when search starts.
        searchable: searching || resolved == RemoteMuxBackend.monkeyMux,
        extraFlags: entry.host?.tmuxExtraFlags,
        // A plain shell keeps its project while the multiplexer inside it
        // moves between workspaces.
        workspace: live.backend == null || live.workspace.isEmpty
            ? assignment?.project.name ?? entry.project.name
            : live.workspace,
      );
    }
  }
  return (shells: shells, lists: lists.values.toList());
}

/// Multiplexer backend that [id] can resume, or null when it is a plain shell
/// or attached to a different multiplexer than it was opened for.
final _connectionMuxBackendProvider = Provider.autoDispose
    .family<RemoteMuxBackend?, int>((ref, id) {
      final assignment = ref.watch(connectionProjectProvider(id));
      final attached = ref.watch(
        activeConnectionProvider(id).select((c) => c?.remoteMuxBackend),
      );
      if (assignment == null) return attached;
      if (attached != null && attached != assignment.backend) return null;
      return assignment.backend;
    });

// Search can see a workspace before its row ever scrolls into view. Keep a
// single subscription for the two readers, independent of the search text.
final _projectWindows = Provider.autoDispose
    .family<MuxBadgeController, _ProjectWindowList>((ref, list) {
      final (
        :session,
        :backend,
        :workspace,
        :extraFlags,
        :searchable,
        endpoint: _,
      ) = list;
      final controller = _createHomeBadge(
        sessions: ref.watch(activeSessionsProvider.notifier),
        tmux: ref.watch(tmuxServiceProvider),
        monkeyMux: ref.watch(monkeyMuxServiceProvider),
        holds: ref.watch(muxSessionEndHoldsProvider),
        connectionId: () => session.connectionId,
        searchable: searchable,
        resolveBackend: (_) =>
            backend == RemoteMuxBackend.auto ? RemoteMuxBackend.tmux : backend,
        resolveSessionName: (_, _) async => workspace,
        extraFlags: () => extraFlags,
      );
      ref.onDispose(controller.dispose);
      final known = knownMuxWorkspace(
        session,
        backend: backend,
        name: workspace,
      );
      if (known != null) controller.restore(session, known);
      unawaited(controller.queryTmux());
      return controller;
    });

typedef _SearchableWindows = ({
  bool failed,
  String? serverId,
  List<ConnectionWindowEntry> entries,
});

/// Bind native chats to the same windows as the rows before matching titles.
final _searchableWindows = Provider.autoDispose
    .family<_SearchableWindows?, _ProjectWindowList>((ref, list) {
      final controller = ref.watch(_projectWindows(list))
        ..addListener(ref.invalidateSelf);
      ref.onDispose(() => controller.removeListener(ref.invalidateSelf));
      final windows = controller.windows;
      // A recreated workspace can reuse a remembered window's ID.
      if (controller.windowLookupFailed) {
        return (
          failed: true,
          serverId: null,
          entries: const <ConnectionWindowEntry>[],
        );
      }
      if (windows == null || controller.isRestored) return null;
      final session = list.session;
      final native =
          controller.muxBackend == RemoteMuxBackend.monkeyMux &&
          windows.any((window) => window.isNativeAcp);
      final selectedChat = native
          ? ref.watch(
              activeSessionsProvider.select(
                (_) => session.activeNativeAcpSessionKey,
              ),
            )
          : null;
      final entries = buildConnectionWindowEntries(
        windows: windows,
        sessions: native
            ? acpSessionsInWorkspace(
                ref.watch(_hostMuxChats(session.hostId)),
                windows,
              )
            : const [],
        bridges: native
            ? ref.watch(
                connectionBridgeMetadataProvider.select(
                  (snapshot) => snapshot.forHost(session.hostId),
                ),
              )
            : const {},
        selectedChat: selectedChat,
      );
      return (failed: false, serverId: controller.serverId, entries: entries);
    });

// A fork can occupy the window row while the chat that owns its server
// title appears on a separate row. Match that title to the chat either way.
Iterable<ConnectionWindowEntry> _matchingWindows(
  List<ConnectionWindowEntry> entries,
  String query,
) {
  final titles = <(String?, String?, String?), String>{
    for (final entry in entries)
      if (entry.window case final window?
          when window.isNativeAcp &&
              window.nativeAcpSessionId?.isNotEmpty == true)
        (
          window.nativeAcpBridgeId,
          window.nativeAcpProviderId,
          window.nativeAcpSessionId,
        ): ?window.agentSessionDisplayTitle,
  };
  return entries.where((entry) {
    final window = entry.window;
    final key = entry.session?.key;
    final sessionId = key?.acpSessionId ?? window?.nativeAcpSessionId;
    return [
      ?window?.name,
      ?window?.paneTitle,
      if (key == null || window?.nativeAcpSessionId?.isNotEmpty != true)
        ?window?.listTitle,
      if (key != null)
        ?titles[(key.bridgeId, key.providerId, key.acpSessionId)],
      ?entry.session?.title,
      ?entry.session?.providerLabel,
      if (sessionId == null ||
          sessionId.isEmpty ||
          entry.bridge?.sessionId == sessionId)
        ?entry.bridge?.sessionTitle,
    ].any((title) => title.toLowerCase().contains(query));
  });
}

/// A host inside an open project, with the project's windows below it.
class _ProjectHostSection extends ConsumerWidget {
  const _ProjectHostSection({
    required this.entry,
    required this.hits,
    required this.query,
    super.key,
  });

  final ProjectHostEntry entry;
  final _ProjectRows? hits;
  final String query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = _ProjectHostRow(entry: entry);
    if (entry.project.name.isEmpty && hits == null) return row;
    final (:shells, :lists) =
        hits ?? _projectRows(ref, entry, searching: query.isNotEmpty);
    if (shells.isEmpty && lists.isEmpty) return row;
    final backends = {for (final list in lists) list.backend};
    final filter = hits == null ? '' : query;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        row,
        Padding(
          padding: const EdgeInsetsDirectional.only(
            start: _projectSpine,
            bottom: 8,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: BorderDirectional(
                start: BorderSide(color: Theme.of(context).colorScheme.outline),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final id in shells)
                  _ProjectShellRow(hostId: entry.hostId, connectionId: id),
                for (final list in lists) ...[
                  if (lists.length > 1)
                    Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        20,
                        8,
                        16,
                        4,
                      ),
                      child: _HomeEndpoint(
                        user: list.session.config.username,
                        address: [
                          '${list.session.config.hostname}:${list.session.config.port}',
                          if (backends.length > 1) list.backend.label,
                        ].join(' · '),
                        compact: true,
                      ),
                    ),
                  _TmuxConnectionBadge(
                    key: ValueKey(
                      'project-windows-${list.session.connectionId}',
                    ),
                    projectWindows: ref.watch(_projectWindows(list)),
                    windowQuery: query.isEmpty ? null : filter,
                    initiallyExpanded: false,
                    secondaryAttachments: const {},
                    connectionId: list.session.connectionId,
                    preferredSessionName: list.workspace,
                    configuredMuxBackend: list.backend,
                    tmuxExtraFlags: list.extraFlags,
                    onTap: () => _openProjectConnection(
                      context,
                      entry.hostId,
                      list.session.connectionId,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

void _openProjectConnection(BuildContext context, int hostId, int id) =>
    _openTerminalRoute(context, '/terminal/$hostId?connectionId=$id');

/// Opens a project where it is live, or connects to its host if it is saved.
void _openProjectEntry(
  BuildContext context,
  WidgetRef ref,
  ProjectHostEntry entry,
) {
  final lead = _leadConnection(
    entry.connectionIds,
    ref.read(activeSessionsProvider),
  );
  if (lead != null) {
    _openProjectConnection(context, entry.hostId, lead);
    return;
  }
  if (entry.isSaved) _openProject(context, entry.hostId, entry.project.name);
}

/// One host's copy of a project.
///
/// The [compact] row stands for the whole project, so it leads with the
/// project's name and puts the host beside the directory.
class _ProjectHostRow extends ConsumerWidget {
  const _ProjectHostRow({required this.entry, this.compact = false});

  final ProjectHostEntry entry;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ids = entry.connectionIds;
    final states = ref.watch(
      activeSessionsProvider.select(
        (states) => (
          connected: ids.any(
            (id) => states[id] == SshConnectionState.connected,
          ),
          connecting: ids.any(
            (id) =>
                states[id] == SshConnectionState.connecting ||
                states[id] == SshConnectionState.authenticating ||
                states[id] == SshConnectionState.reconnecting,
          ),
        ),
      ),
    );
    final hostName = _projectHostName(ref, entry);
    final unprojected = entry.project.name.isEmpty;
    final directory = entry.project.directory.isEmpty
        ? '~'
        : entry.project.directory;
    final mono = FluttyTheme.monoStyle.copyWith(
      fontSize: 12,
      color: colors.onSurfaceVariant,
    );
    final status = states.connected
        ? 'Resume'
        : states.connecting
        ? 'Connecting'
        : ids.isEmpty
        ? null
        : 'Disconnected';
    Future<void> showActions(BuildContext context, Offset position) =>
        _showProjectEntryMenu(
          context,
          ref,
          position,
          entry,
          hostName,
          canPin: compact,
        );

    void open() => _openProjectEntry(context, ref, entry);
    void showActionsHere() => unawaited(
      _showContextMenuAtCenter(
        context,
        (position) => showActions(context, position),
      ),
    );
    void showActionsAt(TapUpDetails details) =>
        unawaited(showActions(context, details.globalPosition));
    // Without a project, the row sits among the host rows and lines up there.
    final row = Row(
      children: [
        SizedBox(
          width: unprojected ? 10 : _projectIconSize,
          child: Center(
            child: compact
                ? Icon(
                    Icons.folder_outlined,
                    size: _projectIconSize,
                    color: colors.onSurfaceVariant,
                  )
                : ConnectionStatusDot(
                    isConnected: states.connected,
                    isConnecting: states.connecting,
                    size: 10,
                  ),
          ),
        ),
        SizedBox(width: unprojected ? 14 : _projectTextGap),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                compact ? entry.project.name : hostName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FluttyTheme.itemTitle(
                  theme,
                  fontSize: compact || unprojected ? 15 : 14,
                ),
              ),
              SizedBox(height: unprojected ? 4 : 2),
              Text.rich(
                TextSpan(
                  children: [
                    if (compact)
                      TextSpan(
                        text: '$hostName  ',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    TextSpan(
                      text: unprojected ? 'Connection #${ids.last}' : directory,
                    ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: mono,
              ),
            ],
          ),
        ),
        if (status != null) ...[
          const SizedBox(width: 8),
          Text(
            status,
            style: theme.textTheme.labelMedium?.copyWith(
              color: states.connected
                  ? colors.onPrimaryContainer
                  : colors.onSurfaceVariant,
            ),
          ),
        ],
        Builder(
          builder: (buttonContext) => _SmallIconButton(
            icon: Icons.more_horiz,
            tooltip: unprojected
                ? 'Actions for $hostName'
                : 'Actions for ${entry.project.name} on $hostName',
            onTap: () => unawaited(
              _showContextMenuAtCenter(
                buttonContext,
                (position) => showActions(context, position),
              ),
            ),
          ),
        ),
      ],
    );
    if (unprojected) {
      return _HomeListRow(
        onTap: open,
        onLongPress: showActionsHere,
        onSecondaryTapUp: showActionsAt,
        child: row,
      );
    }
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: open,
        onLongPress: showActionsHere,
        onSecondaryTapUp: showActionsAt,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(_projectInset, 4, 8, 4),
          child: row,
        ),
      ),
    );
  }
}

/// One of several plain shells open in the same project.
class _ProjectShellRow extends StatelessWidget {
  const _ProjectShellRow({required this.hostId, required this.connectionId});

  final int hostId;
  final int connectionId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return InkWell(
      onTap: () => _openProjectConnection(context, hostId, connectionId),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(start: 20, end: 16),
          child: Row(
            children: [
              Icon(Icons.terminal, size: 16, color: muted),
              const SizedBox(width: _projectTextGap),
              Expanded(
                child: Text(
                  'Shell #$connectionId',
                  style: FluttyTheme.itemTitle(theme),
                ),
              ),
              Icon(Icons.chevron_right_rounded, size: 20, color: muted),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _showProjectEntryMenu(
  BuildContext context,
  WidgetRef ref,
  Offset position,
  ProjectHostEntry entry,
  String hostName, {
  required bool canPin,
}) async {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final theme = Theme.of(context);
  final sessions = ref.read(activeSessionsProvider.notifier);
  final live = [for (final id in entry.connectionIds) ?sessions.getSession(id)];
  // A terminal can switch or leave its project while the menu is open or
  // during cache cleanup. Only act on what the menu was opened for.
  final container = ProviderScope.containerOf(context, listen: false);
  final opened = {
    for (final session in live)
      session: container.read(
        connectionWorkspaceProvider(session.connectionId),
      ),
  };
  bool stillOpen(SshSession session) =>
      identical(sessions.getSession(session.connectionId), session) &&
      container.read(connectionWorkspaceProvider(session.connectionId)) ==
          opened[session];
  final name = entry.project.name;
  final key = projectKey(name);
  final pin = _projectPinAction(
    pinned: ref.read(homePinnedProjectsNotifierProvider).contains(key),
  );
  final title = name.isEmpty ? hostName : '$name · $hostName';
  Widget item(IconData icon, String label) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon),
    title: Text(label),
  );
  final selection = await showMenu<Object>(
    context: context,
    semanticLabel: title,
    position: RelativeRect.fromSize(
      overlay.globalToLocal(position) & Size.zero,
      overlay.size,
    ),
    items: [
      PopupMenuItem(
        enabled: false,
        height: 32,
        child: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      const PopupMenuDivider(height: 8),
      if (live.isNotEmpty || entry.isSaved)
        PopupMenuItem(
          value: 'open',
          child: item(Icons.link, live.isEmpty ? 'Connect' : 'Resume'),
        ),
      for (final session in live)
        PopupMenuItem(
          value: session,
          child: item(
            Icons.link_off_rounded,
            live.length == 1
                ? name.isEmpty
                      ? 'Disconnect'
                      : 'Disconnect project'
                : 'Disconnect #${session.connectionId}',
          ),
        ),
      if (canPin) PopupMenuItem(value: 'pin', child: item(pin.icon, pin.label)),
      if (entry.host != null)
        PopupMenuItem(
          value: 'edit',
          child: item(Icons.edit_outlined, 'Edit host'),
        ),
    ],
  );
  if (!context.mounted) return;
  switch (selection) {
    case 'open':
      final current = [
        for (final session in live)
          if (stillOpen(session)) session.connectionId,
      ];
      if (live.isNotEmpty && current.isEmpty) return;
      _openProjectEntry(
        context,
        ref,
        ProjectHostEntry(
          hostId: entry.hostId,
          host: entry.host,
          project: entry.project,
          connectionIds: current,
        ),
      );
    case 'pin':
      unawaited(
        ref.read(homePinnedProjectsNotifierProvider.notifier).toggle(key),
      );
    case 'edit':
      unawaited(context.push('/hosts/edit/${entry.hostId}'));
    case final SshSession session:
      final id = session.connectionId;
      await disconnectConnectionAndClearMuxCaches(
        ref,
        id,
        stillOwnsConnection: () => stillOpen(session),
      );
  }
}
