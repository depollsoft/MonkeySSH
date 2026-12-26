import 'dart:io';

/// The `SHELL` for a test that runs one of the app's POSIX host scripts.
///
/// The scripts start a zsh `SHELL` as a login shell to read its PATH. bash,
/// which is also macOS's /bin/sh, fills in an unset `SHELL` with the account's
/// login shell. On a Mac that is zsh, and its /etc/zprofile puts /usr/bin
/// ahead of the test's fake tools, so the script would run the machine's own
/// curl, npm or sqlite3, or even a real installer.
const hostScriptShell = {'SHELL': '/bin/sh'};

/// Runs [script] in [shell] with [home] as its HOME and only [bins] and the
/// system directories on its PATH.
Future<ProcessResult> runHostScript(
  File script, {
  required Directory home,
  required List<Directory> bins,
  String shell = 'bash',
  Map<String, String> environment = const {},
}) => Process.run(
  shell,
  [script.path],
  environment: {
    'HOME': home.path,
    'PATH': [for (final bin in bins) bin.path, '/usr/bin:/bin'].join(':'),
    ...hostScriptShell,
    ...environment,
  },
  includeParentEnvironment: false,
);

/// Writes a `zsh` into [directory] that skips the startup files in /etc, for a
/// test that has the script read a zsh login PATH, and returns its path.
Future<String> createIsolatedZsh(Directory directory) async {
  final zsh = File('${directory.path}/zsh')
    ..writeAsStringSync('#!/bin/sh\nexec /bin/zsh -d "\$@"\n');
  await Process.run('chmod', ['+x', zsh.path]);
  return zsh.path;
}
