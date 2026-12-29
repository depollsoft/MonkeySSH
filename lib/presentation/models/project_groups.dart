import 'package:flutter/foundation.dart' show immutable;

import '../../data/database/database.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/tmux_state.dart';

/// A live connection and the project it has open, when that is known.
///
/// [detached] is whether it left its workspace for a plain shell. Without a
/// project, any other connection has yet to attach.
typedef ProjectConnection = ({
  int id,
  int hostId,
  String? project,
  bool detached,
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

  /// Names match without case, so each group has one stable key.
  String get key => _key(name);

  /// Whether any host has the project open.
  bool get isOpen => hosts.any((entry) => entry.connectionIds.isNotEmpty);
}

/// Home's saved hosts and live connections, arranged by project.
typedef ProjectOverview = ({
  /// Projects with a live connection, by name.
  List<ProjectGroup> open,

  /// The other projects, by name.
  List<ProjectGroup> saved,

  /// Hosts without a project, in the user's order.
  List<Host> hosts,

  /// Connections without a project, on hosts not in [hosts].
  List<ProjectConnection> connections,
});

String _key(String name) => name.trim().toLowerCase();

/// Projects a host offers, including a lone workspace that [HostProjects]
/// leaves out because the host itself opens it.
List<HostProject> _projectsOf(Host host) {
  final projects = host.projects;
  if (projects.isNotEmpty) return projects;
  final name = _defaultWorkspace(host);
  return [
    if (name != null)
      HostProject(
        name: name,
        directory: host.tmuxWorkingDirectory?.trim() ?? '',
      ),
  ];
}

String? _defaultWorkspace(Host host) => resolvePreferredTmuxSessionName(
  structuredSessionName: host.tmuxSessionName,
  autoConnectCommand: host.autoConnectCommand,
);

/// Groups [hosts] and [connections] by project name.
///
/// Open projects come first. A connection that has yet to attach counts
/// towards its host's default workspace. One that has left its workspace has no
/// project.
ProjectOverview groupByProject({
  required List<Host> hosts,
  required List<ProjectConnection> connections,
}) {
  final hostById = {for (final host in hosts) host.id: host};
  final live = <(int, String), List<int>>{};
  final names = <(int, String), String>{};
  final loose = <ProjectConnection>[];
  for (final connection in connections) {
    final host = hostById[connection.hostId];
    final name =
        connection.project ??
        (host == null || connection.detached ? null : _defaultWorkspace(host));
    if (name == null) {
      loose.add(connection);
      continue;
    }
    final key = (connection.hostId, name);
    (live[key] ??= []).add(connection.id);
    names[key] = name;
  }

  final groups = <String, List<ProjectHostEntry>>{};
  void add(ProjectHostEntry entry) =>
      (groups[_key(entry.project.name)] ??= []).add(entry);

  final withoutProject = <Host>[];
  for (final host in hosts) {
    final saved = _projectsOf(host);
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
    if (saved.isEmpty && unsaved.isEmpty) withoutProject.add(host);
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
  final listed = {for (final host in withoutProject) host.id};
  return (
    open: [...sorted.where((group) => group.isOpen)],
    saved: [...sorted.where((group) => !group.isOpen)],
    hosts: withoutProject,
    connections: [
      ...loose.where((connection) => !listed.contains(connection.hostId)),
    ],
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

/// Narrows [overview] of [hosts] to [query]. A matching project keeps all its
/// hosts, and a matching host or directory keeps only its own entries.
ProjectOverview filterProjects(
  ProjectOverview overview,
  String query, {
  required List<Host> hosts,
}) {
  if (query.isEmpty) return overview;
  List<ProjectGroup> filter(List<ProjectGroup> groups) => [
    for (final group in groups)
      if (group.key.contains(query))
        group
      else if (group.hosts.where((entry) {
            final host = entry.host;
            return entry.project.directory.toLowerCase().contains(query) ||
                host != null && hostMatchesQuery(host, query);
          }).toList()
          case final hosts when hosts.isNotEmpty)
        ProjectGroup(name: group.name, hosts: hosts),
  ];
  return (
    open: filter(overview.open),
    saved: filter(overview.saved),
    hosts: [...overview.hosts.where((host) => hostMatchesQuery(host, query))],
    connections: [
      ...overview.connections.where(
        (connection) => hosts.any(
          (host) =>
              host.id == connection.hostId && hostMatchesQuery(host, query),
        ),
      ),
    ],
  );
}
