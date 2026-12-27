import 'dart:convert';

import '../../data/database/database.dart';
import 'remote_multiplexer.dart';

/// A named shell or workspace and its initial directory.
typedef HostProject = ({String name, String directory});

final _controlCharacter = RegExp(r'[\x00-\x1f\x7f]');

/// Matches the workspace name limits enforced by the remote helper.
String? validateProjectName(
  String name,
  Iterable<String> taken, {
  RemoteMuxBackend? backend,
}) {
  if (name.isEmpty) return 'Enter a project name';
  if (_controlCharacter.hasMatch(name) || utf8.encode(name).length > 128) {
    return 'Use up to 128 bytes without control characters';
  }
  if (backend == RemoteMuxBackend.tmux && name.contains(RegExp('[.:;]'))) {
    return 'Use a tmux name without dots, colons or semicolons';
  }
  if (taken.contains(name)) return 'This project is already on this host';
  return null;
}

/// A project must specify a single remote directory.
String? validateProjectDirectory(String directory) =>
    directory.isEmpty || _controlCharacter.hasMatch(directory)
    ? 'Enter a project directory'
    : null;

/// Mux hosts keep the primary session in the original startup fields.
String? encodeHostProjects(List<HostProject> projects) => projects.isEmpty
    ? null
    : jsonEncode([
        for (final project in projects)
          {'name': project.name, 'directory': project.directory},
      ]);

/// Normalizes imported and locally stored lists to the same portable form.
String? canonicalHostProjects(String? data) =>
    encodeHostProjects(decodeHostProjects(data));

/// Reads saved projects, ignoring malformed or duplicate entries.
List<HostProject> decodeHostProjects(String? data) {
  if (data == null) return const [];
  final projects = <HostProject>[];
  final names = <String>{};
  try {
    final decoded = jsonDecode(data);
    if (decoded is! List) return const [];
    for (final value in decoded) {
      if (value case {
        'name': final String name,
        'directory': final String directory,
      }) {
        if (validateProjectName(name.trim(), names) != null ||
            validateProjectDirectory(directory.trim()) != null) {
          continue;
        }
        names.add(name.trim());
        projects.add((name: name.trim(), directory: directory.trim()));
      }
    }
  } on FormatException {
    return const [];
  }
  return projects;
}

/// Resolves project settings without overwriting the host's default workspace.
extension HostProjects on Host {
  /// Null for a plain SSH shell.
  RemoteMuxBackend? get projectBackend =>
      RemoteMuxBackendPresentation.fromStorageValue(remoteMuxBackend);

  /// Projects are available on plain hosts and explicit mux sessions.
  /// Adding one must never replace a command, snippet or legacy auto mode.
  bool get supportsProjects {
    if (autoConnectSnippetId != null ||
        (autoConnectCommand?.trim().isNotEmpty ?? false)) {
      return false;
    }
    if (tmuxSessionName?.trim().isNotEmpty != true) {
      return remoteMuxBackend == null;
    }
    return projectBackend == RemoteMuxBackend.monkeyMux ||
        projectBackend == RemoteMuxBackend.tmux;
  }

  /// Plain SSH opens the first saved project by default. Multiplexers retain
  /// their original primary workspace, even when its directory is unset.
  List<HostProject> get projects {
    if (projectDirectories == null || !supportsProjects) return const [];
    final primary = tmuxSessionName?.trim();
    final backend = projectBackend;
    final entries = decodeHostProjects(projectDirectories);
    if (primary == null || primary.isEmpty) return entries;
    final additional = entries.where(
      (entry) =>
          entry.name != primary &&
          validateProjectName(entry.name, const [], backend: backend) == null,
    );
    if (additional.isEmpty) return const [];
    return [
      (name: primary, directory: tmuxWorkingDirectory?.trim() ?? ''),
      ...additional,
    ];
  }

  /// Returns the selected project's directory, or the normal host default.
  String? directoryForWorkspace(String? name) {
    if (name != null && name != tmuxSessionName) {
      for (final project in projects) {
        if (project.name == name) return project.directory;
      }
    }
    return tmuxWorkingDirectory;
  }
}
