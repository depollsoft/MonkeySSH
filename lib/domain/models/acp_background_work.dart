import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_timeline.dart' show AcpToolCallEntry;
import 'acp_updates.dart';

/// Characters of tool result text kept for recognizing background work.
const _maxResultTextChars = 4096;

/// Characters retained for one input field that background work reads.
const _maxInputFieldChars = 1024;

/// Input fields that say how a tool call runs in the background.
const _inputKeys = <String>[
  'run_in_background',
  'runInBackground',
  'description',
  'command',
  'timeout_ms',
  'timeoutMs',
  'persistent',
  'task_id',
  'taskId',
  'shell_id',
];

// Result texts that announce background work. They must open a result, so
// a command that merely prints such a line does not count.
final _backgroundIdPattern = RegExp(
  r'\s*(?:command )?running in (?:the )?background with id:\s*'
  '([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
const _outputFileMarker = 'output is being written to:';
final _watchStartedPattern = RegExp(
  r'\s*monitor started \(task ([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _taskReferencePattern = RegExp(r'\btask ([A-Za-z0-9_-]+)');
final _expiresInPattern = RegExp(
  r'expires in (\d+)\s*(ms|s|m|h)\b',
  caseSensitive: false,
);

/// A command an agent moved to the background, read from its tool call.
///
/// Agents such as Claude Code return the call as soon as the command detaches,
/// so the call completes while the command still runs. The call is backgrounded
/// when its input sets `run_in_background`, or its result names a background
/// id. It ends with `_meta.terminal_exit`, which may carry no exit code.
@immutable
final class AcpBackgroundCommandFacts {
  /// Creates background command facts.
  const AcpBackgroundCommandFacts({
    this.taskId,
    this.outputPath,
    this.description,
    this.command,
    this.exited = false,
  });

  /// Agent task id that stop requests name, when reported.
  final String? taskId;

  /// Remote file the command writes its output to, when reported (never
  /// logged).
  final String? outputPath;

  /// Human-readable intent the agent gave for the command (never logged).
  final String? description;

  /// Command line (never logged).
  final String? command;

  /// Whether the agent reported that the command's terminal exited.
  final bool exited;
}

/// A watch an agent keeps running after its tool call returns, such as Claude
/// Code's Monitor. Its events go only to the model, so nothing on the wire
/// says when it stops: it ends at [timeout], on a stop request naming
/// [taskId], or when the session closes.
@immutable
final class AcpBackgroundWatchFacts {
  /// Creates watch facts.
  const AcpBackgroundWatchFacts({
    required this.taskId,
    this.description,
    this.timeout,
    this.persistent = false,
  });

  /// Agent task id that stop requests name.
  final String taskId;

  /// What the agent watches for (never logged).
  final String? description;

  /// Longest time the watch runs, when known.
  final Duration? timeout;

  /// Whether the watch runs until it is stopped.
  final bool persistent;
}

/// The parts of one tool call that background work is recognized from.
///
/// It is small enough to keep for every live call, and can be read either
/// from a merged [AcpToolCallEntry] or by merging raw updates as they arrive.
@immutable
final class AcpBackgroundToolView {
  /// Creates a view.
  const AcpBackgroundToolView({
    this.name,
    this.title,
    this.kind,
    this.status,
    this.input = const <String, Object?>{},
    this.hasTerminal = false,
    this.terminalOutput = '',
    this.contentText = '',
    this.rawOutputText = '',
    this.toolResponse,
    this.exited = false,
  });

  /// Reads a view from a merged timeline entry.
  factory AcpBackgroundToolView.fromEntry(AcpToolCallEntry entry) =>
      AcpBackgroundToolView(
        name: entry.name ?? _toolNameOf(entry.meta),
        title: entry.title,
        kind: entry.toolKind,
        status: entry.status,
        input: _slimInput(entry.rawInput) ?? const <String, Object?>{},
        hasTerminal:
            entry.content.any((item) => item is AcpToolTerminal) ||
            entry.streamedTerminalId != null,
        terminalOutput: _head(entry.streamedTerminalOutput ?? ''),
        contentText: _contentText(entry.content),
        rawOutputText: _rawOutputText(entry.rawOutput),
        toolResponse: _toolResponseOf(entry.meta),
        exited: acpToolTerminalExited(entry),
      );

  /// Machine-readable tool name, such as `Bash` or `Monitor`.
  final String? name;

  /// Latest tool title.
  final String? title;

  /// Latest tool kind.
  final AcpToolKind? kind;

  /// Latest tool status.
  final AcpToolStatus? status;

  /// Short input fields that describe background work.
  final AcpJsonMap input;

  /// Whether the call shows a terminal.
  final bool hasTerminal;

  /// Start of the output streamed to the call's terminal.
  final String terminalOutput;

  /// Start of the call's text content.
  final String contentText;

  /// Start of the call's raw text output.
  final String rawOutputText;

  /// Structured tool result an agent attached, such as
  /// `_meta.claudeCode.toolResponse`.
  final AcpJsonMap? toolResponse;

  /// Whether the call's terminal exited.
  final bool exited;

  /// Returns this view with [update] merged in, the way the timeline merges
  /// tool call updates: fields an update carries replace earlier ones, and
  /// terminal output accumulates.
  AcpBackgroundToolView merge(AcpToolCallUpdate update) {
    final meta = update.meta;
    final output =
        AcpJson.objectField(meta, 'terminal_output') ??
        AcpJson.objectField(meta, 'terminal_output_delta');
    final chunk = output == null ? null : AcpJson.string(output, 'data');
    final content = update.content;
    return AcpBackgroundToolView(
      name: update.name ?? _toolNameOf(meta) ?? name,
      title: update.title ?? title,
      kind: update.toolKind ?? kind,
      status: update.status ?? status,
      input: _slimInput(update.rawInput) ?? input,
      hasTerminal:
          hasTerminal ||
          meta['terminal_info'] is Map ||
          (content?.any((item) => item is AcpToolTerminal) ?? false),
      terminalOutput:
          chunk == null || terminalOutput.length >= _maxResultTextChars
          ? terminalOutput
          : _head('$terminalOutput$chunk'),
      contentText: content == null ? contentText : _contentText(content),
      rawOutputText: update.rawOutput == null
          ? rawOutputText
          : _rawOutputText(update.rawOutput),
      toolResponse: _toolResponseOf(meta) ?? toolResponse,
      exited: exited || meta['terminal_exit'] is Map,
    );
  }

  String get _resultText => [
    terminalOutput,
    contentText,
    rawOutputText,
  ].where((text) => text.isNotEmpty).join('\n');

  /// The first match of [pattern] at the start of one of the results.
  Match? _leading(RegExp pattern) {
    for (final text in [terminalOutput, contentText, rawOutputText]) {
      if (pattern.matchAsPrefix(text) case final match?) return match;
    }
    return null;
  }

  bool get _isCommand =>
      kind == AcpToolKind.execute ||
      hasTerminal ||
      AcpJson.string(input, 'command') != null;

  /// The background command this call started, or `null`.
  AcpBackgroundCommandFacts? get backgroundCommand {
    if (!_isCommand || watch != null) return null;
    final text = _resultText;
    final flagged =
        input['run_in_background'] == true || input['runInBackground'] == true;
    final structuredId = AcpJson.identifier(
      toolResponse ?? const {},
      'backgroundTaskId',
    );
    final match = _leading(_backgroundIdPattern);
    if (!flagged && structuredId == null && match == null) return null;
    return AcpBackgroundCommandFacts(
      taskId: structuredId ?? match?.group(1),
      outputPath:
          _outputPath(text) ??
          AcpJson.string(toolResponse ?? const {}, 'outputFile'),
      description: _nonBlank(AcpJson.string(input, 'description')),
      command: _nonBlank(AcpJson.string(input, 'command')),
      exited: exited,
    );
  }

  /// The watch this call started, or `null`.
  AcpBackgroundWatchFacts? get watch {
    final text = _resultText;
    final started = _leading(_watchStartedPattern);
    final isWatchTool = name?.trim().toLowerCase() == 'monitor';
    if (!isWatchTool && started == null) return null;
    final response = toolResponse ?? const <String, Object?>{};
    final taskId =
        AcpJson.identifier(response, 'taskId') ??
        started?.group(1) ??
        _taskReferencePattern.firstMatch(text)?.group(1);
    if (taskId == null) return null;
    final timeoutMs =
        _integer(input['timeout_ms']) ??
        _integer(input['timeoutMs']) ??
        _integer(response['timeoutMs']);
    return AcpBackgroundWatchFacts(
      taskId: taskId,
      description: _nonBlank(AcpJson.string(input, 'description')),
      timeout: timeoutMs != null && timeoutMs > 0
          ? Duration(milliseconds: timeoutMs)
          : _expiresIn(text),
      persistent: response['persistent'] == true || input['persistent'] == true,
    );
  }

  /// The task a completed stop request ended, or `null`.
  ///
  /// The result must name the task and either come from a stop tool or say
  /// that the task stopped, so a call that only reads a task's output never
  /// counts.
  String? get stoppedTaskId {
    if (status != AcpToolStatus.completed) return null;
    final response =
        toolResponse ??
        _jsonObject(rawOutputText) ??
        _jsonObject(contentText) ??
        const <String, Object?>{};
    final id =
        AcpJson.identifier(response, 'task_id') ??
        AcpJson.identifier(response, 'taskId') ??
        AcpJson.identifier(response, 'shell_id');
    if (id == null) return null;
    final tool = name?.trim().toLowerCase() ?? '';
    final message = AcpJson.string(response, 'message')?.toLowerCase() ?? '';
    final stopTool =
        tool == 'taskstop' || tool == 'killshell' || tool == 'killbash';
    final stopMessage = message.contains('stopped') || message.contains('kill');
    return stopTool || stopMessage ? id : null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBackgroundToolView &&
          name == other.name &&
          title == other.title &&
          kind == other.kind &&
          status == other.status &&
          hasTerminal == other.hasTerminal &&
          terminalOutput == other.terminalOutput &&
          contentText == other.contentText &&
          rawOutputText == other.rawOutputText &&
          exited == other.exited &&
          const DeepCollectionEquality().equals(input, other.input) &&
          const DeepCollectionEquality().equals(
            toolResponse,
            other.toolResponse,
          );

  @override
  int get hashCode => Object.hash(
    name,
    title,
    kind,
    status,
    hasTerminal,
    terminalOutput,
    contentText,
    rawOutputText,
    exited,
    const DeepCollectionEquality().hash(input),
    const DeepCollectionEquality().hash(toolResponse),
  );
}

/// Whether the agent reported that [entry]'s terminal exited, with or without
/// an exit code: `_meta.terminal_exit` can carry `null` for both the code and
/// the signal.
bool acpToolTerminalExited(AcpToolCallEntry entry) =>
    entry.meta['terminal_exit'] is Map ||
    entry.streamedTerminalExitCode != null ||
    entry.streamedTerminalSignal != null;

/// Background command facts of a merged timeline [entry], or `null`.
AcpBackgroundCommandFacts? acpBackgroundCommandFacts(AcpToolCallEntry entry) {
  final command =
      entry.toolKind == AcpToolKind.execute ||
      entry.streamedTerminalId != null ||
      entry.content.any((item) => item is AcpToolTerminal) ||
      AcpJson.object(entry.rawInput)?['command'] is String;
  return command
      ? AcpBackgroundToolView.fromEntry(entry).backgroundCommand
      : null;
}

/// A background command confirmed running on the current connection.
@immutable
final class AcpLiveBackgroundCommand {
  /// Creates a live background command.
  const AcpLiveBackgroundCommand({
    required this.sessionId,
    required this.title,
    this.description,
    this.command,
    this.taskId,
    this.outputPath,
  });

  /// ACP session that owns the command.
  final String sessionId;

  /// Tool title, used when the transcript row was trimmed.
  final String title;

  /// Human-readable intent (never logged).
  final String? description;

  /// Command line (never logged).
  final String? command;

  /// Agent task id.
  final String? taskId;

  /// Remote output file (never logged).
  final String? outputPath;

  @override
  bool operator ==(Object other) =>
      other is AcpLiveBackgroundCommand &&
      sessionId == other.sessionId &&
      title == other.title &&
      description == other.description &&
      command == other.command &&
      taskId == other.taskId &&
      outputPath == other.outputPath;

  @override
  int get hashCode =>
      Object.hash(sessionId, title, description, command, taskId, outputPath);
}

/// A watch started on the current connection that may still be running.
///
/// Its end is approximate: the agent reports no end, so it is assumed to run
/// until [expiresAt] unless a stop request names it first.
@immutable
final class AcpLiveBackgroundWatch {
  /// Creates a live watch.
  const AcpLiveBackgroundWatch({
    required this.sessionId,
    required this.taskId,
    required this.startedAt,
    this.description,
    this.expiresAt,
  });

  /// ACP session that owns the watch.
  final String sessionId;

  /// Agent task id.
  final String taskId;

  /// What the agent watches for (never logged).
  final String? description;

  /// When the watch was confirmed started.
  final DateTime startedAt;

  /// Latest time the watch can still run, or `null` until it is stopped.
  final DateTime? expiresAt;

  @override
  bool operator ==(Object other) =>
      other is AcpLiveBackgroundWatch &&
      sessionId == other.sessionId &&
      taskId == other.taskId &&
      description == other.description &&
      startedAt == other.startedAt &&
      expiresAt == other.expiresAt;

  @override
  int get hashCode =>
      Object.hash(sessionId, taskId, description, startedAt, expiresAt);
}

/// Work the agent does outside a prompt turn, confirmed on this connection.
@immutable
final class AcpBackgroundWork {
  /// Creates a snapshot.
  AcpBackgroundWork({
    Map<String, AcpLiveBackgroundCommand> commands = const {},
    Map<String, AcpLiveBackgroundWatch> watches = const {},
    this.agentTurn = false,
  }) : commands = Map.unmodifiable(commands),
       watches = Map.unmodifiable(watches);

  const AcpBackgroundWork._none()
    : commands = const {},
      watches = const {},
      agentTurn = false;

  /// No background work.
  static const none = AcpBackgroundWork._none();

  /// Running background commands, keyed by scoped tool call id.
  final Map<String, AcpLiveBackgroundCommand> commands;

  /// Watches that may still run, keyed by scoped tool call id.
  final Map<String, AcpLiveBackgroundWatch> watches;

  /// Whether the root agent is producing output with no prompt open, as when
  /// it answers an event from background work on its own.
  final bool agentTurn;

  /// Whether there is nothing to show.
  bool get isEmpty => commands.isEmpty && watches.isEmpty && !agentTurn;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBackgroundWork &&
          agentTurn == other.agentTurn &&
          const MapEquality<String, AcpLiveBackgroundCommand>().equals(
            commands,
            other.commands,
          ) &&
          const MapEquality<String, AcpLiveBackgroundWatch>().equals(
            watches,
            other.watches,
          );

  @override
  int get hashCode => Object.hash(
    agentTurn,
    const MapEquality<String, AcpLiveBackgroundCommand>().hash(commands),
    const MapEquality<String, AcpLiveBackgroundWatch>().hash(watches),
  );
}

String? _toolNameOf(AcpJsonMap meta) {
  final claude = AcpJson.objectField(meta, 'claudeCode');
  return claude == null ? null : AcpJson.string(claude, 'toolName');
}

AcpJsonMap? _toolResponseOf(AcpJsonMap meta) {
  final claude = AcpJson.objectField(meta, 'claudeCode');
  final response = claude == null
      ? null
      : AcpJson.objectField(claude, 'toolResponse');
  if (response == null) return null;
  return {
    for (final key in const [
      'backgroundTaskId',
      'outputFile',
      'taskId',
      'timeoutMs',
      'persistent',
      'task_id',
      'shell_id',
      'message',
    ])
      key: ?_slimValue(response[key]),
  };
}

AcpJsonMap? _slimInput(Object? rawInput) {
  final input = AcpJson.object(rawInput);
  if (input == null) return null;
  return {for (final key in _inputKeys) key: ?_slimValue(input[key])};
}

Object? _slimValue(Object? value) => switch (value) {
  final String text => text.length <= _maxInputFieldChars ? text : null,
  final bool flag => flag,
  final num number => number,
  _ => null,
};

String _head(String text) => text.length <= _maxResultTextChars
    ? text
    : text.substring(0, _maxResultTextChars);

String _contentText(List<AcpToolContent> content) => _head(
  [
    for (final item in content)
      if (item case AcpToolContentBlock(content: AcpTextContent(:final text)))
        text,
  ].join('\n'),
);

String _rawOutputText(Object? rawOutput) => switch (rawOutput) {
  final String text => _head(text),
  final List<Object?> items => _head(
    [
      for (final item in items)
        if (item case {'type': 'text', 'text': final String text}) text,
    ].join('\n'),
  ),
  _ => '',
};

String? _outputPath(String text) {
  final start = text.toLowerCase().indexOf(_outputFileMarker);
  if (start < 0) return null;
  var rest = text.substring(start + _outputFileMarker.length).trimLeft();
  final lineEnd = rest.indexOf('\n');
  if (lineEnd >= 0) rest = rest.substring(0, lineEnd);
  // The sentence goes on after the path: ".../task.output. You will be...".
  final sentenceEnd = rest.indexOf('. ');
  if (sentenceEnd >= 0) rest = rest.substring(0, sentenceEnd);
  rest = rest.trim();
  if (rest.endsWith('.')) rest = rest.substring(0, rest.length - 1);
  return rest.isEmpty ? null : rest;
}

Duration? _expiresIn(String text) {
  final match = _expiresInPattern.firstMatch(text);
  if (match == null) return null;
  final value = int.tryParse(match.group(1)!);
  if (value == null || value <= 0) return null;
  return switch (match.group(2)!.toLowerCase()) {
    'ms' => Duration(milliseconds: value),
    's' => Duration(seconds: value),
    'm' => Duration(minutes: value),
    _ => Duration(hours: value),
  };
}

int? _integer(Object? value) => switch (value) {
  final int number => number,
  final double number when number.isFinite => number.round(),
  _ => null,
};

String? _nonBlank(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

AcpJsonMap? _jsonObject(String text) {
  final trimmed = text.trim();
  if (!trimmed.startsWith('{') || trimmed.length > _maxResultTextChars) {
    return null;
  }
  try {
    return AcpJson.object(jsonDecode(trimmed));
  } on FormatException {
    return null;
  }
}
