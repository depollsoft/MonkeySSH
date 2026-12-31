import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable;

import '../../data/database/database.dart';
import 'remote_multiplexer.dart';

/// A removed or renamed project must never silently open the default shell.
const missingProjectMessage =
    'This project is no longer available. Choose a project in Hosts.';

/// A null entry inherits the host theme for that brightness.
typedef ProjectThemes = ({String? light, String? dark});

/// Both appearances follow the host until the user picks a theme.
const ProjectThemes inheritHostThemes = (light: null, dark: null);

/// A named shell or workspace and its initial directory.
@immutable
final class HostProject {
  /// Creates a saved project.
  const HostProject({
    required this.name,
    required this.directory,
    this.themes = inheritHostThemes,
  });

  /// Shell, session or workspace name.
  final String name;

  /// Remote starting directory.
  final String directory;

  /// Per-appearance terminal theme overrides.
  final ProjectThemes themes;

  /// Plain shells keep their assigned project even if the user starts tmux
  /// inside them. Mux projects follow the workspace actually attached.
  String? resumeName({
    required RemoteMuxBackend? hostBackend,
    required RemoteMuxBackend? projectBackend,
    required RemoteMuxBackend? attachedBackend,
    required String? workspace,
  }) {
    if (hostBackend != projectBackend) return null;
    if (projectBackend == null) return name;
    if (attachedBackend != null && attachedBackend != projectBackend) {
      return null;
    }
    return workspace ?? name;
  }

  @override
  bool operator ==(Object other) =>
      other is HostProject &&
      name == other.name &&
      directory == other.directory &&
      themes == other.themes;

  @override
  int get hashCode => Object.hash(name, directory, themes);
}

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

/// The original mux workspace has separate name and directory columns.
/// Store its themes separately so renaming it doesn't lose the overrides.
typedef HostProjectSettings = ({
  List<HostProject> entries,
  ProjectThemes primary,
});

Map<String, String> _themeJson(ProjectThemes themes) => {
  'light': ?themes.light,
  'dark': ?themes.dark,
};

ProjectThemes _readThemes(Object? data) {
  String? read(Object? id) =>
      id is String && id.trim().isNotEmpty && !_controlCharacter.hasMatch(id)
      ? id
      : null;
  if (data is! Map) return inheritHostThemes;
  return (light: read(data['light']), dark: read(data['dark']));
}

/// Preserve the original ordered list format unless the primary session
/// also has a project-specific theme.
String? encodeHostProjects(
  List<HostProject> projects, {
  ProjectThemes primary = inheritHostThemes,
}) {
  if (projects.isEmpty && primary == inheritHostThemes) return null;
  final entries = [
    for (final project in projects)
      {
        'name': project.name,
        'directory': project.directory,
        if (project.themes != inheritHostThemes)
          'themes': _themeJson(project.themes),
      },
  ];
  return jsonEncode(
    primary == inheritHostThemes
        ? entries
        : {'primaryThemes': _themeJson(primary), 'projects': entries},
  );
}

/// Normalizes imported and locally stored lists to the same portable form.
String? canonicalHostProjects(String? data) {
  final settings = decodeHostProjectSettings(data);
  return encodeHostProjects(settings.entries, primary: settings.primary);
}

/// Additional projects, excluding the primary mux session.
List<HostProject> decodeHostProjects(String? data) =>
    decodeHostProjectSettings(data).entries;

/// Reads saved projects, ignoring malformed or duplicate entries.
HostProjectSettings decodeHostProjectSettings(String? data) {
  const empty = (entries: <HostProject>[], primary: inheritHostThemes);
  if (data == null) return empty;
  final projects = <HostProject>[];
  final names = <String>{};
  try {
    final decoded = jsonDecode(data);
    final primary = decoded is Map
        ? _readThemes(decoded['primaryThemes'])
        : inheritHostThemes;
    final entries = decoded is Map ? decoded['projects'] : decoded;
    if (entries is! List) return empty;
    for (final value in entries) {
      if (value case {
        'name': final String name,
        'directory': final String directory,
      }) {
        if (validateProjectName(name.trim(), names) != null ||
            validateProjectDirectory(directory.trim()) != null) {
          continue;
        }
        names.add(name.trim());
        projects.add(
          HostProject(
            name: name.trim(),
            directory: directory.trim(),
            themes: _readThemes(value['themes']),
          ),
        );
      }
    }
    return (entries: projects, primary: primary);
  } on FormatException {
    return empty;
  }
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
    final settings = decodeHostProjectSettings(projectDirectories);
    final entries = settings.entries;
    if (primary == null || primary.isEmpty) return entries;
    final additional = entries.where(
      (entry) =>
          entry.name != primary &&
          validateProjectName(entry.name, const [], backend: backend) == null,
    );
    if (additional.isEmpty && settings.primary == inheritHostThemes) {
      return const [];
    }
    return [
      HostProject(
        name: primary,
        directory: tmuxWorkingDirectory?.trim() ?? '',
        themes: settings.primary,
      ),
      ...additional,
    ];
  }

  /// Projects besides the default workspace, which the host itself opens. A
  /// plain host has no such workspace, so all its projects count.
  List<HostProject> get additionalProjects =>
      projectBackend == null ? projects : [...projects.skip(1)];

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
