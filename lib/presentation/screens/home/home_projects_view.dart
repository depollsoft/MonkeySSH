part of '../home_screen.dart';

// Project icons, host dots and the window guide share one column, and every
// name starts at the same edge.
const _projectIconSize = 20.0;
const _projectInset = 18.0;
const _projectSpine = _projectInset + _projectIconSize / 2;
const _projectTextGap = 12.0;

/// Hosts and connections arranged by project, then host, then window.
///
/// Open projects come first and hold their place while agents work. Only
/// opening or closing a project moves it between the groups.
class _ProjectsView extends ConsumerWidget {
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
  Widget build(BuildContext context, WidgetRef ref) {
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
              // Leaving a workspace also changes the provider above.
              detached: sessions.getSession(id)?.hasLeftMux ?? false,
            ),
      ],
    );
    final visible = filterProjects(overview, query, hosts: hosts);
    final hostById = {for (final host in hosts) host.id: host};
    final hasProjects = visible.open.isNotEmpty || visible.saved.isNotEmpty;
    final hasOthers =
        visible.hosts.isNotEmpty || visible.connections.isNotEmpty;
    if (query.isNotEmpty && !hasProjects && !hasOthers) {
      return const LibraryNoResults('projects');
    }
    return CustomScrollView(
      // Keeps its place when home changes layout or tab and builds it anew.
      key: PageStorageKey(
        query.isEmpty ? 'home-projects' : 'filtered-projects',
      ),
      slivers: [
        if (query.isEmpty) SliverToBoxAdapter(child: header),
        if (visible.open.isNotEmpty) ...[
          if (visible.saved.isNotEmpty || hasOthers)
            const _ProjectsHeading('open'),
          for (final group in visible.open)
            SliverMainAxisGroup(
              key: ValueKey('project-${group.key}'),
              slivers: [
                PinnedHeaderSliver(child: _ProjectHeader(group: group)),
                SliverList.list(
                  children: [
                    for (final entry in group.hosts)
                      _ProjectHostSection(
                        key: ValueKey((entry.hostId, entry.project.name)),
                        entry: entry,
                      ),
                  ],
                ),
                const SliverToBoxAdapter(child: _ProjectDivider()),
              ],
            ),
        ],
        if (visible.saved.isNotEmpty) ...[
          if (visible.open.isNotEmpty || hasOthers)
            const _ProjectsHeading('saved'),
          SliverList.builder(
            itemCount: visible.saved.length,
            itemBuilder: (context, index) {
              final group = visible.saved[index];
              return Column(
                key: ValueKey('project-${group.key}'),
                children: [
                  // One host needs no level of its own until windows open.
                  if (group.hosts.length == 1)
                    _ProjectHostRow(entry: group.hosts.single, compact: true)
                  else ...[
                    _ProjectHeader(group: group),
                    for (final entry in group.hosts)
                      _ProjectHostRow(entry: entry),
                  ],
                  const _ProjectDivider(),
                ],
              );
            },
          ),
        ],
        if (hasOthers) ...[
          if (hasProjects)
            const _ProjectsHeading('no project')
          else if (query.isEmpty)
            const SliverToBoxAdapter(child: _NoProjectsHint()),
          SliverList.list(
            children: [
              for (final connection in visible.connections)
                _ProjectHostRow(
                  key: ValueKey('project-connection-${connection.id}'),
                  entry: ProjectHostEntry(
                    hostId: connection.hostId,
                    host: hostById[connection.hostId],
                    project: const HostProject(name: '', directory: ''),
                    connectionIds: [connection.id],
                  ),
                ),
              for (final host in visible.hosts)
                _HostRow(
                  key: ValueKey('project-host-${host.id}'),
                  host: host,
                  reorderHandle: null,
                ),
            ],
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 24)),
      ],
    );
  }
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

class _NoProjectsHint extends StatelessWidget {
  const _NoProjectsHint();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(_projectInset, 16, _projectInset, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('No projects yet', style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            'Edit a host to add its project folders. Projects with the same '
            'name are listed together across hosts.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// A project's name, pinned while its hosts and windows scroll under it.
class _ProjectHeader extends StatelessWidget {
  const _ProjectHeader({required this.group});

  final ProjectGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final hostCount = group.hosts.length;
    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          _projectInset,
          12,
          _projectInset,
          4,
        ),
        child: Row(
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
              child: Semantics(
                header: true,
                child: Text(
                  group.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.itemTitle(
                    theme,
                    fontSize: 16,
                    selected: true,
                  ),
                ),
              ),
            ),
            if (hostCount > 1) ...[
              const SizedBox(width: 8),
              Text(
                '$hostCount hosts',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The connection that speaks for [ids]: the newest one that is connected.
int? _leadConnection(Iterable<int> ids, Map<int, SshConnectionState> states) =>
    ids.where((id) => states[id] == SshConnectionState.connected).lastOrNull ??
    ids.lastOrNull;

/// A host inside an open project, with the project's windows below it.
class _ProjectHostSection extends ConsumerWidget {
  const _ProjectHostSection({required this.entry, super.key});

  final ProjectHostEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ids = entry.connectionIds;
    // Plain shells have no window list, so each connection is a window, even
    // once the user starts tmux inside one of them.
    final shells = <int>[];
    // Attachments of one login and multiplexer show the same windows. An
    // edited host can still have its old ones open, with their own windows.
    // The newest attachment listed here wins. One shown as a shell, or under
    // another project, must not take the windows away from this project.
    final lists =
        <
          (String, RemoteMuxBackend?),
          ({int id, RemoteMuxBackend? backend, String workspace})
        >{};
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
        lists[(live.endpoint, backend)] = (
          id: id,
          backend: backend,
          // A plain shell keeps its project while the multiplexer inside it
          // moves between workspaces.
          workspace: live.backend == null || live.workspace.isEmpty
              ? entry.project.name
              : live.workspace,
        );
      }
    }
    final row = _ProjectHostRow(entry: entry);
    if (shells.isEmpty && lists.isEmpty) return row;
    final sessions = ref.read(activeSessionsProvider.notifier);
    final backends = {for (final list in lists.values) list.backend};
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
                for (final (:id, :backend, :workspace) in lists.values) ...[
                  if (lists.length > 1)
                    if (sessions.getActiveConnection(id)?.config
                        case final config?)
                      Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          20,
                          8,
                          16,
                          4,
                        ),
                        child: _HomeEndpoint(
                          user: config.username,
                          address: [
                            '${config.hostname}:${config.port}',
                            if (backends.length > 1) ?backend?.label,
                          ].join(' · '),
                          compact: true,
                        ),
                      ),
                  _RestsWhileCovered(
                    key: ValueKey('project-windows-$id'),
                    child: _TmuxConnectionBadge(
                      windowsOnly: true,
                      initiallyExpanded: false,
                      secondaryAttachments: const {},
                      connectionId: id,
                      preferredSessionName: workspace,
                      configuredMuxBackend:
                          backend ??
                          RemoteMuxBackendPresentation.fromStorageValue(
                            entry.host?.remoteMuxBackend,
                          ) ??
                          RemoteMuxBackend.tmux,
                      tmuxExtraFlags: entry.host?.tmuxExtraFlags,
                      onTap: () =>
                          _openProjectConnection(context, entry.hostId, id),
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

/// Opens a project where it is live, or connects to its host.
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
  final host = entry.host;
  if (host == null) return;
  if (host.projects.any((project) => project.name == entry.project.name)) {
    _openProject(context, host.id, entry.project.name);
  } else {
    // Only a host's default workspace gets here. Its connections may have
    // moved on to other workspaces, so run the host's own startup again.
    unawaited(_HostRow._openNewConnection(context, ref, host));
  }
}

/// One host's copy of a project.
///
/// The [compact] row stands for the whole project, so it leads with the
/// project's name and puts the host beside the directory.
class _ProjectHostRow extends ConsumerWidget {
  const _ProjectHostRow({required this.entry, this.compact = false, super.key});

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
    final sessions = ref.read(activeSessionsProvider.notifier);
    final config = ids.isEmpty
        ? null
        : sessions.getActiveConnection(ids.last)?.config;
    final hostName =
        entry.host?.label ?? config?.hostLabel ?? 'Host ${entry.hostId}';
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
        _showProjectEntryMenu(context, ref, position, entry, hostName);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openProjectEntry(context, ref, entry),
        onLongPress: () => unawaited(
          _showContextMenuAtCenter(
            context,
            (position) => showActions(context, position),
          ),
        ),
        onSecondaryTapUp: (details) =>
            unawaited(showActions(context, details.globalPosition)),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(_projectInset, 4, 8, 4),
          child: Row(
            children: [
              SizedBox(
                width: _projectIconSize,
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
              const SizedBox(width: _projectTextGap),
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
                        fontSize: compact ? 15 : 14,
                      ),
                    ),
                    const SizedBox(height: 2),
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
                            text: unprojected
                                ? 'Connection #${ids.last}'
                                : directory,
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
          ),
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
  String hostName,
) async {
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
      if (live.isNotEmpty || entry.host != null)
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
