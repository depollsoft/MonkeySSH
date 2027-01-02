import 'package:flutter/foundation.dart' show immutable;

import '../../data/database/database.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/tmux_state.dart';

/// Projects of the same name match without case, so this names the group.
String projectKey(String name) => name.trim().toLowerCase();

/// A live connection and the project or workspace it has open, when known.
///
/// [backend] is the multiplexer backend that can resume [project], or null
/// when the connection is a plain shell or attached to another backend.
/// [agentWorkspace] is the one its host's coding agent starts in, if any.
typedef ProjectConnection = ({
  int id,
  int hostId,
  String? project,
  RemoteMuxBackend? backend,
  String? agentWorkspace,
});

/// One host's copy of a project.
@immutable
final class ProjectHostEntry {
  /// Creates an entry.
  const ProjectHostEntry({
    required this.hostId,
    required this.host,
    required this.project,
    this.connectionIds = const [],
  });

  /// Host that owns the project.
  final int hostId;

  /// Saved host, or null once it is deleted while still connected.
  final Host? host;

  /// Project name and directory on this host. An open workspace that was
  /// never saved has an empty directory.
  final HostProject project;

  /// Connections with the project open, oldest first.
  final List<int> connectionIds;

  /// Whether the project can be opened without a connection that has it open.
  bool get isSaved =>
      host?.projects.any((saved) => saved.name == project.name) ?? false;
}

/// Every host that has a project of the same name.
@immutable
final class ProjectGroup {
  /// Creates a group.
  const ProjectGroup({required this.name, required this.hosts});

  /// Name as the first host spells it.
  final String name;

  /// Hosts in the user's own order.
  final List<ProjectHostEntry> hosts;

  /// Stable key for the group's row, its pin and whether it is collapsed.
  String get key => projectKey(name);

  /// Whether any host has the project open.
  bool get isOpen => hosts.any((entry) => entry.connectionIds.isNotEmpty);
}

/// Home's saved hosts and live connections, arranged by project.
typedef ProjectOverview = ({
  /// Projects the user pinned, open or not, by name.
  List<ProjectGroup> pinned,

  /// Projects with a live connection, by name.
  List<ProjectGroup> open,

  /// The other projects, by name.
  List<ProjectGroup> saved,

  /// Default host shortcuts in the user's order, unless already shown live.
  List<Host> hosts,

  /// Connections without a project. Hosts without saved projects show their
  /// own connections unless a search needs individual windows.
  List<ProjectConnection> connections,
});

/// Groups [hosts] and [connections] by project name.
///
/// Pinned projects come first, then open ones. A host's default workspace
/// belongs under no project, where the host itself opens it.
ProjectOverview groupByProject({
  required List<Host> hosts,
  required List<ProjectConnection> connections,
  Set<String> pinned = const {},
  bool includeDefaultWorkspaces = false,
}) {
  final hostById = {for (final host in hosts) host.id: host};
  final savedByHost = {
    for (final host in hosts) host.id: host.additionalProjects,
  };
  final live = <(int, String), List<int>>{};
  final loose = <ProjectConnection>[];
  final openDefaults = <int>{};
  for (final connection in connections) {
    final (:hostId, :project, :backend, id: _, agentWorkspace: _) = connection;
    final host = hostById[hostId];
    final saved = savedByHost[hostId];
    final isSaved = saved?.any((entry) => entry.name == project) ?? false;
    final workspace = resolvePreferredTmuxSessionName(
      structuredSessionName: host?.tmuxSessionName,
      autoConnectCommand: host?.autoConnectCommand,
    );
    final hostBackend = host?.projectBackend;
    if (project == null ||
        !isSaved &&
            (project == workspace || project == connection.agentWorkspace)) {
      // A host without projects already shows its own connections, except
      // when a search needs to look inside their windows.
      if (saved == null || saved.isNotEmpty) {
        loose.add(connection);
        if (project != null &&
            project == workspace &&
            hostBackend != null &&
            backend == hostBackend) {
          openDefaults.add(hostId);
        }
      } else if (includeDefaultWorkspaces && project != null) {
        loose.add(connection);
      }
    } else {
      (live[(hostId, project)] ??= []).add(connection.id);
    }
  }

  final groups = <String, List<ProjectHostEntry>>{};
  void add(ProjectHostEntry entry) =>
      (groups[projectKey(entry.project.name)] ??= []).add(entry);

  final shortcuts = <Host>[];
  for (final host in hosts) {
    final saved = savedByHost[host.id]!;
    for (final project in saved) {
      add(
        ProjectHostEntry(
          hostId: host.id,
          host: host,
          project: project,
          connectionIds: live.remove((host.id, project.name)) ?? const [],
        ),
      );
    }
    // A terminal can switch to a workspace that is not saved on its host.
    final unsaved = live.keys.where((key) => key.$1 == host.id).toList();
    for (final key in unsaved) {
      add(
        ProjectHostEntry(
          hostId: host.id,
          host: host,
          project: HostProject(name: key.$2, directory: ''),
          connectionIds: live.remove(key)!,
        ),
      );
    }
    // Hosts with projects have separate rows for live default connections.
    // A detached shell, incompatible backend or agent workspace cannot open
    // the configured default.
    if (!openDefaults.contains(host.id)) shortcuts.add(host);
  }
  for (final MapEntry(:key, :value) in live.entries) {
    add(
      ProjectHostEntry(
        hostId: key.$1,
        host: null,
        project: HostProject(name: key.$2, directory: ''),
        connectionIds: value,
      ),
    );
  }

  final sorted = [
    for (final name in groups.keys.toList()..sort())
      ProjectGroup(
        name: groups[name]!.first.project.name,
        hosts: groups[name]!,
      ),
  ];
  return (
    pinned: [...sorted.where((group) => pinned.contains(group.key))],
    open: [
      ...sorted.where((group) => group.isOpen && !pinned.contains(group.key)),
    ],
    saved: [
      ...sorted.where((group) => !group.isOpen && !pinned.contains(group.key)),
    ],
    hosts: shortcuts,
    connections: loose,
  );
}

/// Whether a search for [query], already lowercase, finds [host] itself.
bool hostMatchesQuery(Host host, String query) => [
  host.label,
  host.hostname,
  host.username,
  '${host.username}@${host.hostname}:${host.port}',
  ?host.tags,
].any((text) => text.toLowerCase().contains(query));

/// The host row for a connection without a project.
ProjectHostEntry unassignedEntry(ProjectConnection connection, Host? host) =>
    ProjectHostEntry(
      hostId: connection.hostId,
      host: host,
      project: const HostProject(name: '', directory: ''),
      connectionIds: [connection.id],
    );

/// Narrows [overview] of [hosts] to [query]. A matching project keeps all its
/// hosts. Otherwise look for a host or directory before checking its windows.
ProjectOverview filterProjects(
  ProjectOverview overview,
  String query, {
  required List<Host> hosts,
  bool Function(ProjectHostEntry)? matchesWindow,
}) {
  if (query.isEmpty) return overview;
  List<ProjectGroup> filter(List<ProjectGroup> groups) => [
    for (final group in groups)
      if (group.key.contains(query))
        group
      else if (group.hosts.where((entry) {
            final host = entry.host;
            return entry.project.directory.toLowerCase().contains(query) ||
                host != null && hostMatchesQuery(host, query) ||
                (matchesWindow?.call(entry) ?? false);
          }).toList()
          case final hosts when hosts.isNotEmpty)
        ProjectGroup(name: group.name, hosts: hosts),
  ];
  final hostById = {for (final host in hosts) host.id: host};
  bool matchesConnection(ProjectConnection connection) {
    final host = hostById[connection.hostId];
    if (host != null && hostMatchesQuery(host, query)) {
      return host.additionalProjects.isNotEmpty;
    }
    return connection.project != null &&
        matchesWindow != null &&
        matchesWindow(unassignedEntry(connection, host));
  }

  return (
    pinned: filter(overview.pinned),
    open: filter(overview.open),
    saved: filter(overview.saved),
    hosts: [...overview.hosts.where((host) => hostMatchesQuery(host, query))],
    connections: [...overview.connections.where(matchesConnection)],
  );
}
