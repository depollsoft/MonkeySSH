import 'dart:convert';

import '../../data/database/database.dart';
import 'remote_multiplexer.dart';

/// A named remote workspace and the directory to use when creating it.
typedef MonkeyMuxProject = ({String name, String directory});

final _controlCharacter = RegExp(r'[\x00-\x1f\x7f]');

/// Matches the workspace name limits enforced by the remote helper.
String? validateProjectName(String name, Iterable<String> taken) {
  if (name.isEmpty) return 'Enter a workspace name';
  if (_controlCharacter.hasMatch(name) || utf8.encode(name).length > 128) {
    return 'Use up to 128 bytes without control characters';
  }
  if (taken.contains(name)) return 'This workspace is already on this host';
  return null;
}

/// A project must specify a single remote directory.
String? validateProjectDirectory(String directory) =>
    directory.isEmpty || _controlCharacter.hasMatch(directory)
    ? 'Enter a project directory'
    : null;

/// Stores only additional projects. The original fields remain the default.
String? encodeMonkeyMuxProjects(List<MonkeyMuxProject> projects) =>
    projects.isEmpty
    ? null
    : jsonEncode([
        for (final project in projects)
          {'name': project.name, 'directory': project.directory},
      ]);

/// Reads saved projects, ignoring malformed or duplicate entries.
List<MonkeyMuxProject> decodeMonkeyMuxProjects(String? data) {
  if (data == null) return const [];
  final projects = <MonkeyMuxProject>[];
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
extension MonkeyMuxProjects on Host {
  /// Includes the default only when the host has multiple projects enabled.
  List<MonkeyMuxProject> get projects {
    final primary = tmuxSessionName?.trim();
    if (monkeyMuxProjects == null ||
        primary == null ||
        primary.isEmpty ||
        RemoteMuxBackendPresentation.fromStorageValue(remoteMuxBackend) !=
            RemoteMuxBackend.monkeyMux) {
      return const [];
    }
    final additional = decodeMonkeyMuxProjects(monkeyMuxProjects)
        .where((entry) => entry.name != primary);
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
