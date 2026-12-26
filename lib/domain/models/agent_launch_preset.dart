import '../services/shell_quoting.dart';
import '../services/windows_remote_powershell.dart';
import 'agent_catalog.dart';
import 'agent_worktree.dart';
import 'command_names.dart';
import 'remote_multiplexer.dart';
import 'tmux_flags.dart';
import 'tmux_state.dart';

export 'agent_catalog.dart'
    show
        AgentLaunchTool,
        AgentLaunchToolPresentation,
        agentLaunchToolForCommandName,
        agentLaunchToolForCommandText,
        agentLaunchToolFromStorageName;

/// Host-scoped preset for launching a coding agent after connect.
class AgentLaunchPreset {
  /// Creates a new [AgentLaunchPreset].
  const AgentLaunchPreset({
    required this.tool,
    this.workingDirectory,
    this.tmuxSessionName,
    this.remoteMuxBackend,
    this.tmuxExtraFlags,
    this.tmuxDisableStatusBar = false,
    this.additionalArguments,
    this.worktree,
    this.initialPrompt,
  });

  /// Decodes an [AgentLaunchPreset] from JSON, or `null` when invalid.
  static AgentLaunchPreset? tryFromJson(Map<String, dynamic> json) {
    final tool = agentLaunchToolFromStorageName(
      _readTrimmedString(json['tool']),
    );
    if (tool == null) {
      return null;
    }
    // A worktree setting that is present but unreadable must not decode as
    // "no worktree": that would launch in the shared checkout the preset
    // asked to stay out of. The whole preset is unsupported instead.
    final worktreeJson = json['worktree'];
    final worktree = AgentWorktreeLaunchOptions.tryFromJson(worktreeJson);
    if (worktreeJson != null && worktree == null) {
      return null;
    }
    return AgentLaunchPreset(
      tool: tool,
      workingDirectory: _readTrimmedString(json['workingDirectory']),
      tmuxSessionName: _readTrimmedString(json['tmuxSessionName']),
      remoteMuxBackend: RemoteMuxBackendPresentation.fromStorageValue(
        _readTrimmedString(json['remoteMuxBackend']),
      ),
      tmuxExtraFlags: _readTrimmedString(json['tmuxExtraFlags']),
      tmuxDisableStatusBar: json['tmuxDisableStatusBar'] == true,
      additionalArguments: _readTrimmedString(json['additionalArguments']),
      worktree: worktree,
      initialPrompt: _readTrimmedString(json['initialPrompt']),
    );
  }

  /// Selected coding-agent CLI.
  final AgentLaunchTool tool;

  /// Optional directory to `cd` into before launching the agent.
  final String? workingDirectory;

  /// Optional tmux session to create or attach before launching the agent.
  final String? tmuxSessionName;

  /// Optional remote window backend for [tmuxSessionName].
  ///
  /// A null value preserves legacy presets: a configured session means tmux.
  final RemoteMuxBackend? remoteMuxBackend;

  /// Optional `tmux new-session` flags passed before the agent command.
  final String? tmuxExtraFlags;

  /// Whether tmux's built-in status bar should be disabled for this session.
  final bool tmuxDisableStatusBar;

  /// Optional extra arguments passed to the CLI.
  final String? additionalArguments;

  /// Git worktree settings; when set, each launch starts the agent in a new
  /// worktree on a new branch instead of in [workingDirectory].
  final AgentWorktreeLaunchOptions? worktree;

  /// Prompt sent once when a native session started from this preset begins.
  ///
  /// Terminal launches ignore it, and resuming or reconnecting a session never
  /// sends it again.
  final String? initialPrompt;

  /// Whether each launch creates a new git worktree first.
  bool get launchesInNewWorktree => worktree != null;

  /// Whether a native session started from this preset sends a prompt.
  bool get hasInitialPrompt =>
      initialPrompt != null && initialPrompt!.trim().isNotEmpty;

  /// This preset launching in [directory] without creating a worktree, used
  /// once the worktree for a launch exists.
  AgentLaunchPreset launchingIn(String directory) => AgentLaunchPreset(
    tool: tool,
    workingDirectory: directory,
    tmuxSessionName: tmuxSessionName,
    remoteMuxBackend: remoteMuxBackend,
    tmuxExtraFlags: tmuxExtraFlags,
    tmuxDisableStatusBar: tmuxDisableStatusBar,
    additionalArguments: additionalArguments,
    initialPrompt: initialPrompt,
  );

  /// Whether this preset uses a remote window session.
  bool get usesMuxSession =>
      tmuxSessionName != null && tmuxSessionName!.trim().isNotEmpty;

  /// Backend used for the remote window session, if one is configured.
  RemoteMuxBackend get effectiveRemoteMuxBackend =>
      remoteMuxBackend ??
      (usesMuxSession ? RemoteMuxBackend.tmux : RemoteMuxBackend.monkeyMux);

  /// Whether this preset uses a MonkeyMux session.
  bool get usesMonkeyMuxSession =>
      usesMuxSession && effectiveRemoteMuxBackend == RemoteMuxBackend.monkeyMux;

  /// Whether this preset uses a tmux session.
  bool get usesTmuxSession =>
      usesMuxSession && effectiveRemoteMuxBackend == RemoteMuxBackend.tmux;

  /// Whether this preset changes to a working directory first.
  bool get hasWorkingDirectory =>
      workingDirectory != null && workingDirectory!.trim().isNotEmpty;

  /// Encodes this preset as JSON.
  Map<String, dynamic> toJson() => {
    'tool': tool.name,
    if (workingDirectory case final value? when value.trim().isNotEmpty)
      'workingDirectory': value.trim(),
    if (tmuxSessionName case final value? when value.trim().isNotEmpty)
      'tmuxSessionName': value.trim(),
    if (remoteMuxBackend case final value?)
      'remoteMuxBackend': value.storageValue,
    if (tmuxExtraFlags case final value? when value.trim().isNotEmpty)
      'tmuxExtraFlags': value.trim(),
    if (tmuxDisableStatusBar) 'tmuxDisableStatusBar': true,
    if (additionalArguments case final value? when value.trim().isNotEmpty)
      'additionalArguments': value.trim(),
    if (worktree case final value?) 'worktree': value.toJson(),
    if (initialPrompt case final value? when value.trim().isNotEmpty)
      'initialPrompt': value.trim(),
  };
}

enum _ShellQuoteMode { none, single, double }

const _backslashCodeUnit = 0x5C;

final _whitespacePattern = RegExp(r'\s+');
final _posixBlankPattern = RegExp(r'[ \t]+');
final _unsafeWindowsShellArgumentPattern = RegExp(r'["%!$`\r\n\u201c-\u201e]');
final _plainWindowsExecutableTokenPattern = RegExp(r'^[A-Za-z0-9_.-]+$');
final _unquotedTmuxFlagTokenPattern = RegExp(r'^[A-Za-z0-9_./~:=,+-]+$');
final _leadingCdCommandPattern = RegExp(
  r'''^cd\s+(?:"[^"]*"|'[^']*'|\S+)\s*&&\s*''',
);
final _leadingPosixCdCommandPattern = RegExp(
  r'''^cd[ \t]+(?:"[^"\r\n]*"|'[^'\r\n]*'|[^ \t\r\n]+)[ \t]*&&[ \t]*''',
);
final _leadingEnvironmentAssignmentPattern = RegExp(
  r'''^[A-Za-z_][A-Za-z0-9_]*=(?:"(?:[^"\\]|\\.)*"|'[^']*'|\S+)\s+''',
);
final _leadingPosixEnvironmentAssignmentPattern = RegExp(
  r'''^[A-Za-z_][A-Za-z0-9_]*=(?:"(?:[^"\\\r\n]|\\[^\r\n])*"|'[^'\r\n]*'|[^ \t\r\n]+)[ \t]+''',
);

String _trimPosixBlankLeft(String value) {
  var start = 0;
  while (start < value.length &&
      (value.codeUnitAt(start) == 0x20 || value.codeUnitAt(start) == 0x09)) {
    start++;
  }
  return start == 0 ? value : value.substring(start);
}

String _trimPosixBlank(String value) {
  var start = 0;
  var end = value.length;
  while (start < end &&
      (value.codeUnitAt(start) == 0x20 || value.codeUnitAt(start) == 0x09)) {
    start++;
  }
  while (end > start &&
      (value.codeUnitAt(end - 1) == 0x20 ||
          value.codeUnitAt(end - 1) == 0x09)) {
    end--;
  }
  return start == 0 && end == value.length
      ? value
      : value.substring(start, end);
}

final Map<AgentLaunchTool, List<RegExp>> _yoloConflictPatterns = {
  for (final descriptor in agentCatalog)
    if (descriptor.yolo.permissiveFlags.isNotEmpty ||
        descriptor.yolo.valuedOptions.isNotEmpty)
      descriptor.tool: [
        for (final pattern in descriptor.yolo.buildConflictPatterns())
          // Also match quoted text, so that no option inside it is found.
          RegExp(
            '(${pattern.pattern})\\s*|$_quotedShellTextPattern',
            dotAll: true,
          ),
      ],
};

const _quotedShellTextPattern = r"""\\.|"(?:[^"\\]|\\.)*"|'[^']*'""";

// A newline between options must not start another shell command. Consume
// quotes and escapes as whole tokens before matching bare separators.
final _shellArgumentSpacing = RegExp(
  '$_quotedShellTextPattern'
  r'|(\s+)',
  dotAll: true,
);

final Map<AgentLaunchTool, Set<String>> _yoloPermissiveFlags = {
  for (final descriptor in agentCatalog)
    descriptor.tool: descriptor.yolo.permissiveFlags.toSet(),
};

/// The switches in [arguments], read as shell words, that put [tool] in
/// YOLO mode, written as they appear (`--sandbox danger-full-access`).
List<String> agentYoloSwitchesInArguments(
  AgentLaunchTool tool,
  String? arguments,
) {
  final yolo = agentDescriptorFor(tool).yolo;
  final flags = _yoloPermissiveFlags[tool]!;
  if ((flags.isEmpty && yolo.valuedOptions.isEmpty) ||
      arguments == null ||
      arguments.trim().isEmpty) {
    return const [];
  }
  final found = <String>[];
  final words = _splitShellWords(arguments);
  for (var index = 0; index < words.length; index++) {
    final word = words[index];
    if (flags.contains(word)) {
      found.add(word);
      continue;
    }
    final equals = word.indexOf('=');
    if (equals > 0) {
      final allowed = yolo.valuedOptions[word.substring(0, equals)];
      if (allowed != null && allowed.contains(word.substring(equals + 1))) {
        found.add(word);
      }
      continue;
    }
    final allowed = yolo.valuedOptions[word];
    if (allowed != null &&
        index + 1 < words.length &&
        allowed.contains(words[index + 1])) {
      found.add('$word ${words[++index]}');
    }
  }
  return found;
}

/// The switches that put [tool] in YOLO mode in the command
/// [buildAgentToolCommand] builds from the same inputs, written as that
/// command spells them: the tool's own YOLO environment and flags when
/// [startInYoloMode] is on, then any permissive switch still left in
/// [additionalArguments]. YOLO mode strips the extra arguments that conflict
/// with its own flags, so those are not listed.
List<String> agentLaunchYoloSwitches(
  AgentLaunchTool tool, {
  required String? additionalArguments,
  required bool startInYoloMode,
}) => <String>{
  ..._buildAgentToolEnvironmentAssignments(
    tool,
    startInYoloMode: startInYoloMode,
  ),
  if (startInYoloMode) ...tool.yoloArguments,
  ...agentYoloSwitchesInArguments(
    tool,
    _normalizeAgentToolArguments(
      tool: tool,
      additionalArguments: additionalArguments,
      startInYoloMode: startInYoloMode,
    ),
  ),
}.toList(growable: false);

/// Splits [value] into words the way a POSIX shell would for plain
/// arguments: quotes group and are removed, and backslashes escape. It never
/// throws; an unterminated quote runs to the end.
List<String> _splitShellWords(String value) {
  final words = <String>[];
  final current = StringBuffer();
  var started = false;
  var quote = _ShellQuoteMode.none;
  for (var index = 0; index < value.length; index++) {
    final character = value[index];
    switch (quote) {
      case _ShellQuoteMode.single:
        if (character == "'") {
          quote = _ShellQuoteMode.none;
        } else {
          current.write(character);
        }
      case _ShellQuoteMode.double:
        if (character == '"') {
          quote = _ShellQuoteMode.none;
        } else if (character.codeUnitAt(0) == _backslashCodeUnit &&
            index + 1 < value.length &&
            r'"\$`'.contains(value[index + 1])) {
          current.write(value[++index]);
        } else {
          current.write(character);
        }
      case _ShellQuoteMode.none:
        if (character.trim().isEmpty) {
          if (started) {
            words.add(current.toString());
            current.clear();
            started = false;
          }
          continue;
        }
        started = true;
        if (character == "'") {
          quote = _ShellQuoteMode.single;
        } else if (character == '"') {
          quote = _ShellQuoteMode.double;
        } else if (character.codeUnitAt(0) == _backslashCodeUnit &&
            index + 1 < value.length) {
          current.write(value[++index]);
        } else {
          current.write(character);
        }
    }
  }
  if (started) words.add(current.toString());
  return words;
}

/// Builds the shell command for a saved agent launch preset.
String buildAgentLaunchCommand(
  AgentLaunchPreset preset, {
  bool startInYoloMode = false,
  String? executable,
  bool windows = false,
}) {
  final baseCommand = buildAgentToolCommand(
    preset.tool,
    additionalArguments: preset.additionalArguments,
    startInYoloMode: startInYoloMode,
    executable: executable,
    windows: windows,
  );

  final tmuxSessionName = preset.tmuxSessionName?.trim();
  final workingDirectory = preset.workingDirectory?.trim();
  if (preset.usesTmuxSession &&
      tmuxSessionName != null &&
      tmuxSessionName.isNotEmpty) {
    final tmuxExtraFlags = tokenizeTmuxFlags(
      preset.tmuxExtraFlags,
      allowCommandSeparators: false,
    );
    final commandParts = <String>[
      'tmux new-session -A -s ${_quoteShellArgument(tmuxSessionName)}',
      if (workingDirectory != null && workingDirectory.isNotEmpty)
        '-c ${_quoteShellPath(workingDirectory)}',
      ...tmuxExtraFlags.map(_quoteTmuxFlagToken),
      _quoteShellArgument(baseCommand),
      if (preset.tmuxDisableStatusBar) tmuxDisableStatusBarCommand,
      tmuxEnableFocusEventsCommand,
      tmuxEnableAllowPassthroughCommand,
    ];
    return commandParts.join(' ');
  }

  if (workingDirectory != null && workingDirectory.isNotEmpty) {
    if (windows) {
      final directory = workingDirectory == '~'
          ? r'$env:USERPROFILE'
          : workingDirectory.startsWith('~/')
          ? '(Join-Path \$env:USERPROFILE ${powerShellSingleQuote(workingDirectory.substring(2))})'
          : powerShellSingleQuote(workingDirectory);
      return buildWindowsPowerShellCommand(
        'Set-Location -LiteralPath $directory -ErrorAction Stop; $baseCommand',
      );
    }
    return 'cd ${_quoteShellPath(workingDirectory)} && $baseCommand';
  }

  return baseCommand;
}

/// Builds global agent arguments shared by terminal and native ACP launches.
///
/// These arguments always precede the mode-specific TUI/ACP entrypoint.
List<String> buildAgentGlobalLaunchArguments(
  AgentLaunchTool tool, {
  bool startInYoloMode = false,
  String? launchProfile,
  bool quoteProfileForShell = true,
  bool windows = false,
  bool acpEntrypoint = false,
}) {
  final descriptor = agentDescriptorFor(tool);
  final profileConfig = descriptor.launchProfile;
  final profile = launchProfile?.trim();
  if (profile != null && profile.isNotEmpty && profileConfig == null) {
    throw FormatException('${tool.label} does not support launch profiles.');
  }
  final profileArgument = profile == null || !quoteProfileForShell
      ? profile
      : windows
      ? _quoteWindowsShellArgument(profile)
      : _quoteShellArgument(profile);
  return <String>[
    if (profileArgument != null &&
        profileArgument.isNotEmpty &&
        profileConfig != null) ...[
      profileConfig.profileOption,
      profileArgument,
    ],
    if (startInYoloMode)
      ...(acpEntrypoint ? tool.acpYoloArguments : tool.yoloArguments),
  ];
}

/// Builds the base shell command for launching [tool].
String buildAgentToolCommand(
  AgentLaunchTool tool, {
  String? additionalArguments,
  bool startInYoloMode = false,
  String? launchProfile,
  bool windows = false,
  String? executable,
}) {
  final normalizedExecutable =
      executable == null || executable == tool.commandName ? null : executable;
  final effectiveExecutable = normalizedExecutable == null
      ? null
      : windows
      ? _normalizeWindowsExecutablePath(normalizedExecutable)
      : normalizedExecutable;
  final usesWindowsPowerShellWrapper =
      windows &&
      (tool.yoloEnvironment.isNotEmpty ||
          (effectiveExecutable != null &&
              !_plainWindowsExecutableTokenPattern.hasMatch(
                effectiveExecutable,
              )));
  final commandParts = <String>[
    if (!usesWindowsPowerShellWrapper)
      ..._buildAgentToolEnvironmentAssignments(
        tool,
        startInYoloMode: startInYoloMode,
      ),
    if (usesWindowsPowerShellWrapper)
      '& ${powerShellSingleQuote(effectiveExecutable ?? tool.commandName)}'
    else if (effectiveExecutable == null)
      tool.commandName
    else if (windows)
      _formatWindowsExecutableToken(effectiveExecutable)
    else
      _quoteShellArgument(effectiveExecutable),
    ...buildAgentGlobalLaunchArguments(
      tool,
      startInYoloMode: startInYoloMode,
      launchProfile: launchProfile,
      windows: windows,
    ),
    ...tool.launchArguments,
  ];
  final normalizedArguments = _normalizeAgentToolArguments(
    tool: tool,
    additionalArguments: additionalArguments,
    startInYoloMode: startInYoloMode,
  );
  if (normalizedArguments != null && normalizedArguments.isNotEmpty) {
    commandParts.add(normalizedArguments);
  }
  final command = commandParts.join(' ');
  if (usesWindowsPowerShellWrapper) {
    return _wrapWindowsPowerShellCommand(
      tool,
      command,
      startInYoloMode: startInYoloMode,
    );
  }
  return command;
}

/// Returns whether [command] starts with the default [AgentLaunchTool.commandName]
/// token (after any leading `cd ... &&` or environment assignments).
bool hasDefaultAgentExecutable(String command, AgentLaunchTool tool) {
  final offset = _agentExecutableOffset(command);
  final name = RegExp.escape(tool.commandName);
  return RegExp('^(?:$name|\'$name\'|"$name")(?=\\s|\$)')
      .hasMatch(command.substring(offset));
}

int _agentExecutableOffset(String command) {
  var offset = 0;
  while (true) {
    final rest = command.substring(offset);
    final trimmed = rest.trimLeft();
    offset += rest.length - trimmed.length;
    final prefix =
        _leadingCdCommandPattern.firstMatch(trimmed) ??
        _leadingEnvironmentAssignmentPattern.firstMatch(trimmed);
    if (prefix == null) break;
    offset += prefix.end;
  }
  return offset;
}

/// Substitutes a detected executable in a generated agent command.
///
/// An explicitly chosen executable or path is left intact.
String replaceDefaultAgentExecutable(
  String command,
  AgentLaunchTool tool,
  String executable,
) {
  final offset = _agentExecutableOffset(command);
  final name = RegExp.escape(tool.commandName);
  final token = RegExp('^(?:$name|\'$name\'|"$name")(?=\\s|\$)')
      .firstMatch(command.substring(offset));
  if (token == null || executable == tool.commandName) return command;
  return command.substring(0, offset) +
      _quoteShellArgument(executable) +
      command.substring(offset + token.end);
}

/// Builds the command MonkeyMux runs to start the agent [command] launches
/// again when an update restores its window: the same command, continuing
/// the agent's most recent session in the window's directory. A command that
/// already resumes or continues a session is kept as it is. Returns null when
/// [command] does not plainly launch an agent that can continue a session,
/// including when it chains other commands after the agent's arguments.
String? buildAgentRestoreCommand(String? command) {
  final trimmed = command?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final tool = agentLaunchToolForCommandText(trimmed);
  if (tool == null) return null;
  final resume = agentDescriptorFor(tool).resume;
  final continueArguments = resume.continueArguments;
  if (continueArguments == null) return null;
  var agentCommand = trimmed;
  while (true) {
    final prefix =
        _leadingCdCommandPattern.firstMatch(agentCommand) ??
        _leadingEnvironmentAssignmentPattern.firstMatch(agentCommand);
    if (prefix == null) break;
    agentCommand = agentCommand.substring(prefix.end);
  }
  if (_chainsOutsideQuotes(agentCommand)) return null;
  final sessionFlags = {...continueArguments, resume.resumeFlag};
  final resumes = agentCommand
      .split(RegExp(r'\s+'))
      .any(
        (token) => sessionFlags.any(
          (flag) => token == flag || token.startsWith('$flag='),
        ),
      );
  if (resumes || continueArguments.isEmpty) return trimmed;
  return '$trimmed ${continueArguments.join(' ')}';
}

/// Whether [command] chains, pipes or redirects outside its quoted
/// arguments, so arguments appended to its end would not reach its first
/// command. Quotes as the launch builders write them for POSIX shells,
/// PowerShell and cmd keep `work & review` inside a profile argument.
/// Unbalanced quotes count as chaining, since the command cannot be read.
bool _chainsOutsideQuotes(String command) {
  String? quote;
  for (var i = 0; i < command.length; i++) {
    final char = command[i];
    if (quote != null) {
      if (char == quote) {
        quote = null;
      } else if (quote == '"' && char == r'\') {
        i++;
      }
    } else if (char == "'" || char == '"') {
      quote = char;
    } else if (char == r'\') {
      i++;
    } else if (';&|<>`'.contains(char) ||
        (char == r'$' && command.startsWith('(', i + 1))) {
      return true;
    }
  }
  return quote != null;
}

typedef _ShellWordToken = ({String value, bool hasShellExpansion});

/// Splits [value] into POSIX shell words while tracking whether any unquoted
/// or double-quoted shell expansion syntax appears in a word.
///
/// Returns `null` when [value] has unbalanced quotes, a trailing unescaped
/// backslash, an unquoted shell comment, or an unquoted newline.
List<_ShellWordToken>? _tokenizeStrictShellWords(String value) {
  final words = <_ShellWordToken>[];
  final current = StringBuffer();
  var started = false;
  var hasShellExpansion = false;
  var quote = _ShellQuoteMode.none;
  for (var index = 0; index < value.length; index++) {
    final character = value[index];
    switch (quote) {
      case _ShellQuoteMode.single:
        if (character == "'") {
          quote = _ShellQuoteMode.none;
        } else {
          current.write(character);
        }
      case _ShellQuoteMode.double:
        if (character == '"') {
          quote = _ShellQuoteMode.none;
        } else if (character.codeUnitAt(0) == _backslashCodeUnit) {
          if (index + 1 >= value.length) {
            return null;
          }
          final next = value[index + 1];
          if (r'"\$`'.contains(next)) {
            current.write(value[++index]);
          } else if (next == '\n') {
            index++;
          } else {
            current.write(character);
          }
        } else {
          if (character == r'$' || character == '`') {
            hasShellExpansion = true;
          }
          current.write(character);
        }
      case _ShellQuoteMode.none:
        if (character == '\n' || character == '\r') {
          return null;
        }
        if (character == ' ' || character == '\t') {
          if (started) {
            words.add((
              value: current.toString(),
              hasShellExpansion: hasShellExpansion,
            ));
            current.clear();
            started = false;
            hasShellExpansion = false;
          }
          continue;
        }
        final isWordStart = !started;
        if (isWordStart && character == '#') {
          return null;
        }
        started = true;
        if (character == "'") {
          quote = _ShellQuoteMode.single;
        } else if (character == '"') {
          quote = _ShellQuoteMode.double;
        } else if (character.codeUnitAt(0) == _backslashCodeUnit) {
          if (index + 1 >= value.length) {
            return null;
          }
          final next = value[++index];
          if (next == '\n' || next == '\r') {
            return null;
          }
          current.write(next);
        } else {
          if (r'$`*?[]{}()'.contains(character) ||
              (character == '~' &&
                  (isWordStart ||
                      (index > 0 &&
                          (value[index - 1] == '=' ||
                              value[index - 1] == ':'))))) {
            hasShellExpansion = true;
          }
          current.write(character);
        }
    }
  }
  if (quote != _ShellQuoteMode.none) {
    return null;
  }
  if (started) {
    words.add((
      value: current.toString(),
      hasShellExpansion: hasShellExpansion,
    ));
  }
  return words;
}

/// POSIX shell bootstrap executed under `/bin/sh -c` when restarting a
/// plain-tmux agent pane so non-POSIX `default-shell` settings (such as fish)
/// still exec into the user's login shell cleanly.
const tmuxRestartLoginShellBootstrap =
    r's="${SHELL:-/bin/sh}"; [ -x "$s" ] || s=/bin/sh; exec "$s" -l';

/// Returns whether [paneStartCommand] is the login-shell bootstrap that
/// `TmuxService.restartAgentWindow` passes to `tmux respawn-pane`.
bool isTmuxRestartLoginShellCommand(String? paneStartCommand) {
  final trimmed = paneStartCommand?.trim();
  if (trimmed == null || trimmed.isEmpty) return false;
  var remaining = trimmed;
  if (remaining.length >= 2 &&
      ((remaining.startsWith('"') && remaining.endsWith('"')) ||
          (remaining.startsWith("'") && remaining.endsWith("'")))) {
    final outerWords = _splitShellWords(remaining);
    if (outerWords.length == 1 &&
        _whitespacePattern.hasMatch(outerWords.single)) {
      remaining = outerWords.single.trim();
    }
  }
  final words = _splitShellWords(remaining);
  return words.length == 3 &&
      words[0] == '/bin/sh' &&
      words[1] == '-c' &&
      words[2] == tmuxRestartLoginShellBootstrap;
}

bool _isPlainShellStartCommand(String command) {
  if (_leadingPosixEnvironmentAssignmentPattern.hasMatch(command) ||
      _chainsOutsideQuotes(command)) {
    return false;
  }
  final words = _tokenizeStrictShellWords(command);
  if (words == null || words.isEmpty) return false;
  if (words.first.hasShellExpansion ||
      !isShellCommandBasename(words.first.value)) {
    return false;
  }
  for (final token in words.skip(1)) {
    if (token.hasShellExpansion) return false;
    final word = token.value;
    if (word != '-l' &&
        word != '-i' &&
        word != '-il' &&
        word != '-li' &&
        word != '--login' &&
        word != '--interactive') {
      return false;
    }
  }
  return true;
}

/// Resolves the launch profile to preserve when restarting a plain-tmux
/// [tool] pane from its [paneStartCommand] or [liveLaunchProfile].
///
/// For tools without isolated launch profiles, returns `(determinable: true,
/// launchProfile: null)`. For profile-aware tools (such as Hermes and
/// OpenClaw), returns `determinable: true` only when:
/// - [paneStartCommand] directly invokes [tool] without shell chaining,
///   leading environment assignments, unresolved shell expansions, or
///   ambiguous/conflicting/invalid profile flags; or
/// - [paneStartCommand] is blank, a plain interactive/login shell, or the
///   restart login-shell bootstrap, AND [liveLaunchProfile] observed a valid
///   live profile for [tool] from the currently running process.
///
/// For tools whose omitted profile flag follows a mutable active-profile file
/// (such as Hermes's `active_profile`), an explicit profile (for example
/// `--profile work` or `--profile default`) is required; implicit `null`
/// profiles return `determinable: false` so callers withhold restart rather
/// than resuming into a different profile's session store.
({bool determinable, String? launchProfile}) resolveTerminalAgentLaunchProfile(
  AgentLaunchTool tool,
  String? paneStartCommand, {
  TmuxAgentLaunchProfile? liveLaunchProfile,
}) {
  final profileConfig = agentDescriptorFor(tool).launchProfile;
  if (profileConfig == null) {
    return (determinable: true, launchProfile: null);
  }
  final requiresExplicitProfile = profileConfig.activeProfileFile != null;
  final trimmed = paneStartCommand == null
      ? null
      : _trimPosixBlank(paneStartCommand);
  if (trimmed == null ||
      trimmed.isEmpty ||
      isTmuxRestartLoginShellCommand(trimmed) ||
      _isPlainShellStartCommand(trimmed)) {
    if (liveLaunchProfile != null && liveLaunchProfile.tool == tool) {
      final profile = liveLaunchProfile.profile;
      if (profile == null) {
        if (requiresExplicitProfile) {
          return (determinable: false, launchProfile: null);
        }
        return (determinable: true, launchProfile: null);
      }
      if (profile.trim() == profile &&
          !profile.startsWith('-') &&
          isValidAgentLaunchProfileName(profile)) {
        return (determinable: true, launchProfile: profile);
      }
    }
    return (determinable: false, launchProfile: null);
  }

  var remaining = trimmed;
  // tmux's `#{pane_start_command}` may wrap a single shell-command argument
  // containing spaces in outer quotes (e.g. `"hermes --profile work"`).
  if (remaining.length >= 2 &&
      ((remaining.startsWith('"') && remaining.endsWith('"')) ||
          (remaining.startsWith("'") && remaining.endsWith("'")))) {
    final outerWords = _tokenizeStrictShellWords(remaining);
    if (outerWords == null) {
      return (determinable: false, launchProfile: null);
    }
    if (outerWords.length == 1 &&
        _posixBlankPattern.hasMatch(outerWords.single.value) &&
        !_isSingleToolExecutablePath(outerWords.single.value, tool)) {
      remaining = _trimPosixBlank(outerWords.single.value);
    }
  }

  while (true) {
    final cdMatch = _leadingPosixCdCommandPattern.firstMatch(remaining);
    if (cdMatch == null) break;
    remaining = _trimPosixBlankLeft(remaining.substring(cdMatch.end));
  }
  if (remaining.isEmpty ||
      _leadingPosixEnvironmentAssignmentPattern.hasMatch(remaining) ||
      _chainsOutsideQuotes(remaining)) {
    return (determinable: false, launchProfile: null);
  }

  final words = _tokenizeStrictShellWords(remaining);
  if (words == null ||
      words.isEmpty ||
      words.first.hasShellExpansion ||
      !_matchesSingleToolExecutableToken(words.first.value, tool)) {
    return (determinable: false, launchProfile: null);
  }

  final longOption = profileConfig.profileOption;
  final shortOption = profileConfig.shortProfileOption;
  final longPrefix = '$longOption=';
  String? profile;
  var seenProfile = false;
  for (var index = 1; index < words.length; index++) {
    final token = words[index];
    final word = token.value;
    if (word == '--' && !token.hasShellExpansion) break;
    if (token.hasShellExpansion) {
      return (determinable: false, launchProfile: null);
    }
    if (tool == AgentLaunchTool.openclaw && word == '--dev') {
      return (determinable: false, launchProfile: null);
    }
    if (word == longOption || (shortOption != null && word == shortOption)) {
      if (index + 1 >= words.length) {
        return (determinable: false, launchProfile: null);
      }
      final valueToken = words[++index];
      if (valueToken.hasShellExpansion) {
        return (determinable: false, launchProfile: null);
      }
      final rawValue = valueToken.value;
      final value = rawValue.trim();
      if (value.isEmpty ||
          value != rawValue ||
          value.startsWith('-') ||
          !isValidAgentLaunchProfileName(value)) {
        return (determinable: false, launchProfile: null);
      }
      if (seenProfile && profile != value) {
        return (determinable: false, launchProfile: null);
      }
      seenProfile = true;
      profile = value;
      continue;
    }
    if (word.startsWith(longPrefix)) {
      final rawValue = word.substring(longPrefix.length);
      final value = rawValue.trim();
      if (value.isEmpty ||
          value != rawValue ||
          value.startsWith('-') ||
          !isValidAgentLaunchProfileName(value)) {
        return (determinable: false, launchProfile: null);
      }
      if (seenProfile && profile != value) {
        return (determinable: false, launchProfile: null);
      }
      seenProfile = true;
      profile = value;
      continue;
    }
    if (shortOption != null &&
        word.startsWith(shortOption) &&
        word.length > shortOption.length &&
        !word.startsWith('--')) {
      return (determinable: false, launchProfile: null);
    }
  }
  if (profile == null && requiresExplicitProfile) {
    return (determinable: false, launchProfile: null);
  }
  return (determinable: true, launchProfile: profile);
}

bool _isSingleToolExecutablePath(String token, AgentLaunchTool tool) {
  final slashIndex = token.lastIndexOf(RegExp(r'[\\/]'));
  if (slashIndex < 0) return false;
  final basename = token.substring(slashIndex + 1);
  if (basename.isEmpty || _whitespacePattern.hasMatch(basename)) return false;
  return agentLaunchToolForCommandName(basename) == tool;
}

bool _matchesSingleToolExecutableToken(String token, AgentLaunchTool tool) {
  if (!_whitespacePattern.hasMatch(token)) {
    return agentLaunchToolForCommandName(token) == tool;
  }
  return _isSingleToolExecutablePath(token, tool);
}

/// Builds the base shell command for resuming a saved [tool] session.
String buildAgentResumeCommand(
  AgentLaunchTool tool,
  String sessionId, {
  bool startInYoloMode = false,
  String? launchProfile,
  bool windows = false,
  String? executable,
}) {
  final descriptor = agentDescriptorFor(tool);
  final normalizedExecutable =
      executable == null || executable == tool.commandName ? null : executable;
  final effectiveExecutable = normalizedExecutable == null
      ? null
      : windows
      ? _normalizeWindowsExecutablePath(normalizedExecutable)
      : normalizedExecutable;
  final usesWindowsPowerShellWrapper =
      windows &&
      (tool.yoloEnvironment.isNotEmpty ||
          (effectiveExecutable != null &&
              !_plainWindowsExecutableTokenPattern.hasMatch(
                effectiveExecutable,
              )));
  final quoteArg = usesWindowsPowerShellWrapper
      ? powerShellSingleQuote
      : windows
      ? _quoteWindowsShellArgument
      : _quoteShellArgument;
  final commandParts = <String>[
    if (!usesWindowsPowerShellWrapper)
      ..._buildAgentToolEnvironmentAssignments(
        tool,
        startInYoloMode: startInYoloMode,
      ),
    if (usesWindowsPowerShellWrapper)
      '& ${powerShellSingleQuote(effectiveExecutable ?? tool.commandName)}'
    else if (effectiveExecutable == null)
      tool.commandName
    else if (windows)
      _formatWindowsExecutableToken(effectiveExecutable)
    else
      _quoteShellArgument(effectiveExecutable),
    ...buildAgentGlobalLaunchArguments(
      tool,
      startInYoloMode: startInYoloMode,
      launchProfile: launchProfile,
      windows: windows,
    ),
    ...tool.launchArguments,
    ...descriptor.resume.buildArguments(sessionId, quoteArg: quoteArg),
  ];
  final command = commandParts.join(' ');
  if (usesWindowsPowerShellWrapper) {
    return _wrapWindowsPowerShellCommand(
      tool,
      command,
      startInYoloMode: startInYoloMode,
    );
  }
  return command;
}

String _wrapWindowsPowerShellCommand(
  AgentLaunchTool tool,
  String command, {
  required bool startInYoloMode,
}) {
  final environment = startInYoloMode
      ? tool.yoloEnvironment.entries
            .map(
              (entry) =>
                  '\$env:${entry.key}=${powerShellSingleQuote(entry.value)}; ',
            )
            .join()
      : '';
  return buildWindowsPowerShellCommand('$environment$command');
}

String? _normalizeAgentToolArguments({
  required AgentLaunchTool tool,
  required String? additionalArguments,
  required bool startInYoloMode,
}) {
  final trimmedAdditionalArguments = additionalArguments?.trim();
  if (!startInYoloMode) {
    return trimmedAdditionalArguments;
  }

  final patterns = _yoloConflictPatterns[tool];
  if (patterns == null) {
    return trimmedAdditionalArguments;
  }
  return _stripArgumentPatterns(trimmedAdditionalArguments, patterns);
}

List<String> _buildAgentToolEnvironmentAssignments(
  AgentLaunchTool tool, {
  required bool startInYoloMode,
}) => !startInYoloMode
    ? const []
    : tool.yoloEnvironment.entries
          .map(
            (entry) => _quoteShellEnvironmentAssignment(entry.key, entry.value),
          )
          .toList(growable: false);

String? _stripArgumentPatterns(
  String? additionalArguments,
  List<RegExp> patterns,
) {
  final trimmedAdditionalArguments = additionalArguments?.trim();
  if (trimmedAdditionalArguments == null ||
      trimmedAdditionalArguments.isEmpty) {
    return null;
  }

  final normalizedArguments = patterns
      .fold<String>(
        trimmedAdditionalArguments,
        (value, pattern) => value.replaceAllMapped(
          pattern,
          (match) => match[1] == null ? match[0]! : '',
        ),
      )
      .replaceAllMapped(
        _shellArgumentSpacing,
        (match) => match[1] == null ? match[0]! : ' ',
      )
      .trim();
  return normalizedArguments.isEmpty ? null : normalizedArguments;
}

String _quoteTmuxFlagToken(String value) =>
    _unquotedTmuxFlagTokenPattern.hasMatch(value)
    ? value
    : _quoteShellArgument(value);

String _quoteShellPath(String value) {
  if (value == '~') {
    return r'$HOME';
  }
  if (value.startsWith('~/')) {
    final relativePath = value.substring(2);
    if (relativePath.isEmpty) {
      return r'$HOME';
    }
    return '"\$HOME/${_escapeForDoubleQuotedShellContent(relativePath)}"';
  }
  return _quoteShellArgument(value);
}

String _quoteShellArgument(String value) => shellEscapePosixArg(value);

String _normalizeWindowsExecutablePath(String value) =>
    RegExp('^[A-Za-z]:/').hasMatch(value) || value.startsWith('//')
    ? value.replaceAll('/', r'\')
    : value;

String _formatWindowsExecutableToken(String value) =>
    _plainWindowsExecutableTokenPattern.hasMatch(value)
    ? value
    : _quoteWindowsShellArgument(value);

String _quoteWindowsShellArgument(String value) {
  if (value.contains(_unsafeWindowsShellArgumentPattern)) {
    throw const FormatException(
      'Profile name is unsafe for the Windows shell.',
    );
  }
  return '"$value"';
}

String _quoteShellEnvironmentAssignment(String key, String value) =>
    '$key="${_escapeForDoubleQuotedShellContent(value)}"';

String _escapeForDoubleQuotedShellContent(String value) => value
    .replaceAll(r'\', r'\\')
    .replaceAll('"', r'\"')
    .replaceAll(r'$', r'\$')
    .replaceAll('`', r'\`');

String? _readTrimmedString(Object? value) {
  if (value is! String) {
    return null;
  }
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}
