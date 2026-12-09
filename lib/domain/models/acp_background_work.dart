import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_timeline.dart' show AcpToolCallEntry;
import 'acp_tool_meta.dart';
import 'acp_updates.dart';

/// Bridge-originated notification carrying live background commands and watches
/// confirmed on a running MonkeyMux bridge when a client attaches.
const kAcpBackgroundWorkSnapshotMethod = 'monkeyssh/background_work/snapshot';

/// MonkeyMux bridge attach capability for receiving
/// [kAcpBackgroundWorkSnapshotMethod] snapshots.
const kAcpBackgroundWorkBridgeCapability = 'background_work';

/// Characters of tool result text kept for recognizing background work.
const _maxResultTextChars = 4096;

/// Trailing characters of tool result text kept for end-of-output exit markers.
const _maxTailTextChars = 512;

/// Characters retained for one input field that background work reads.
const _maxInputFieldChars = 1024;

/// Maximum commands or watches accepted from a bridge snapshot.
const _maxSnapshotItems = 64;

/// Maximum members expanded for a single grouped swarm spawn call.
const _maxSwarmGroupMembers = 16;

/// Maximum shell exit identifiers kept per tool call.
const _maxExitedShellIds = 16;

/// Maximum display terminal identifiers kept per tool call.
const _maxTerminalIds = 8;

/// Input fields that say how a tool call runs or waits in the background.
const _inputKeys = <String>[
  'run_in_background',
  'runInBackground',
  'mode',
  'detach',
  'description',
  'command',
  'timeout_ms',
  'timeoutMs',
  'persistent',
  'task_id',
  'taskId',
  'TaskId',
  'shell_id',
  'shellId',
  'id',
  'job_id',
  'jobId',
  'delaySeconds',
  'delay_seconds',
  'DurationSeconds',
  'durationSeconds',
  'reason',
  'prompt',
  'Prompt',
  'cron',
  'CronExpression',
  'cronExpression',
  'recurring',
  'durable',
  'IsDaemon',
  'isDaemon',
  'TimerCondition',
  'timerCondition',
  'workflow_name',
  'workflowName',
  'Description',
  'ScriptPath',
  'Action',
  'action',
  'name',
  'n',
  'mentions_only',
  'mentionsOnly',
];

// Result texts that announce background work. They must open a result, so
// a command that merely prints such a line does not count.
final _backgroundIdPattern = RegExp(
  r'\s*(?:command )?running in (?:the )?background with id:\s*'
  '([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _copilotBackgroundStartPattern = RegExp(
  r'\s*<command started in background with shellId:\s*'
  '([A-Za-z0-9_-]+)>',
  caseSensitive: false,
);
final _copilotDetachedBackgroundStartPattern = RegExp(
  r'\s*<command started in detached background with shellId:\s*'
  '([A-Za-z0-9_-]+)>',
  caseSensitive: false,
);
final _copilotShellStoppedPattern = RegExp(
  r'\s*<(?:command|shell|powershell) with (?:id|shellId):\s*'
  r'([A-Za-z0-9_-]+)\s+stopped>',
  caseSensitive: false,
);
final _copilotShellExitTailPattern = RegExp(
  r'<(?:detached command with )?shellId:\s*([A-Za-z0-9_-]+)\s+'
  '(?:completed|exited|finished) with '
  r'(?:(?:exit )?code\s+-?\d+|signal\s+[A-Za-z0-9_-]+)>\s*$',
  caseSensitive: false,
);
final _copilotListExitedShellPattern = RegExp(
  r'\bshellId:[ \t]*([A-Za-z0-9_-]+)[,\t ][^\n]*\bstatus:[ \t]*'
  r'(?:completed|exited|stopped|failed|killed)\b',
  caseSensitive: false,
);
const _outputFileMarker = 'output is being written to:';
final _watchStartedPattern = RegExp(
  r'\s*monitor started \(task ([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _taskReferencePattern = RegExp(
  r'\b(?:task|job|shell|timer|schedule)(?:\s+(?:id\s*)?[:#]?\s*|\s*[:#]\s*)([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _strictTaskReferencePattern = RegExp(
  r'\b(?:task|job|shell|timer|schedule)(?:\s+id\s*[:#=]?\s*|\s*[:#]\s*)([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _idParenPattern = RegExp(
  r'\((?:id|task|job)\s*[:=]?\s*([A-Za-z0-9_-]+)',
  caseSensitive: false,
);
final _expiresInPattern = RegExp(
  r'(?:expires|fires|wake\s*up|wakes?\s*up)\s+in\s+(\d+)\s*(ms|s|sec|secs|seconds?|m|min|mins|minutes?|h|hr|hrs|hours?)\b',
  caseSensitive: false,
);

/// Kind of passive watch, schedule, or workflow waiting in the background.
enum AcpBackgroundWatchKind {
  /// Event watcher such as Claude Code's `Monitor`.
  monitor('monitor'),

  /// Background multi-agent workflow such as Claude Code's `Workflow`.
  workflow('workflow'),

  /// One-shot scheduled wakeup or timer (`ScheduleWakeup`, `schedule`).
  schedule('schedule'),

  /// Recurring or session-scoped cron job (`CronCreate`, `schedule` cron).
  cron('cron'),

  /// Live swarm worker spawned by an orchestrator such as Antigravity's `swarm`.
  swarm('swarm');

  const AcpBackgroundWatchKind(this.wireName);

  /// Stable wire name used in MonkeyMux bridge snapshots.
  final String wireName;

  /// Parses [value], defaulting to [monitor] for unknown values.
  static AcpBackgroundWatchKind fromWireName(String? value) => switch (value) {
    'workflow' => workflow,
    'schedule' => schedule,
    'cron' => cron,
    'swarm' => swarm,
    _ => monitor,
  };
}

/// A command an agent moved to the background, read from its tool call.
///
/// Agents such as Claude Code return the call as soon as the command detaches,
/// so the call completes while the command still runs. The call is backgrounded
/// when its input sets `run_in_background` (or `mode: "async"`), or its result
/// names a background id. Detached long-lived commands (`detach: true`) are
/// excluded because they outlive the turn and report no exit while idle. It
/// ends with `_meta.terminal_exit`, a shell exit report, or an explicit stop
/// tool call.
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

/// How a background watch or worker relates to the status of its originating
/// tool call.
enum AcpWatchLifecycle {
  /// Starts on running/completed and outlives the tool call until stopped or
  /// expired (for example `Monitor`, `ScheduleWakeup`, `CronCreate`, or a
  /// detached `Workflow` / `schedule`).
  detached('detached'),

  /// Active only while the tool call stays `in_progress` or `paused`, and ends
  /// as soon as the tool call completes (for example `run_workflow`,
  /// `swarm_wait`, or an inline `schedule`).
  whileRunning('while_running'),

  /// Becomes active only once the spawn tool call completes successfully and
  /// stays live until explicitly stopped (for example `swarm(action: "add")`).
  afterCompletion('after_completion');

  const AcpWatchLifecycle(this.wireName);

  /// Stable wire name used in MonkeyMux bridge snapshots.
  final String wireName;

  /// Parses [value], defaulting to [detached] for omitted or unknown values.
  static AcpWatchLifecycle fromWireName(String? value) => switch (value) {
    'while_running' => whileRunning,
    'after_completion' => afterCompletion,
    _ => detached,
  };
}

/// Encodes a unique map key for a watch belonging to [scopedToolCallId],
/// optionally qualified by a 1-based [memberIndex] for grouped spawns.
///
/// Uses a length-prefixed NUL-delimited encoding so grouped member keys can
/// never collide with opaque wire tool call IDs containing punctuation.
String acpBackgroundWatchKey(String scopedToolCallId, {int? memberIndex}) =>
    memberIndex == null || memberIndex <= 0
    ? scopedToolCallId
    : 'member\u0000${scopedToolCallId.length}:$scopedToolCallId$memberIndex';

/// Recovers the originating scoped tool call identifier from [watchKey].
String acpBackgroundWatchToolCallId(String watchKey) {
  const prefix = 'member\u0000';
  if (!watchKey.startsWith(prefix)) return watchKey;
  final colon = watchKey.indexOf(':', prefix.length);
  if (colon <= prefix.length) return watchKey;
  final len = int.tryParse(watchKey.substring(prefix.length, colon));
  if (len == null || len < 0) return watchKey;
  final start = colon + 1;
  if (start + len > watchKey.length) return watchKey;
  return watchKey.substring(start, start + len);
}

/// A watch, workflow, swarm worker, or scheduled wakeup an agent tracks on a
/// tool call.
@immutable
final class AcpBackgroundWatchFacts {
  /// Creates watch facts.
  const AcpBackgroundWatchFacts({
    required this.taskId,
    this.kind = AcpBackgroundWatchKind.monitor,
    this.description,
    this.scheduleExpression,
    this.timeout,
    this.scheduledFor,
    this.persistent = false,
    this.recurring = false,
    this.hasExplicitTaskId = true,
    this.hasExplicitPersistence = false,
    this.hasExplicitRecurring = false,
    this.lifecycle = AcpWatchLifecycle.detached,
    this.memberIndex,
  });

  /// Agent task id that stop requests name (falls back to the tool call id
  /// when the tool does not return a separate id).
  final String taskId;

  /// Category of background wait.
  final AcpBackgroundWatchKind kind;

  /// What the agent watches or waits for (never logged).
  final String? description;

  /// Cron expression for recurring or cron-scheduled jobs (never logged).
  final String? scheduleExpression;

  /// Longest time the watch or timer runs, when known.
  final Duration? timeout;

  /// Exact target fire time when the agent reported one.
  final DateTime? scheduledFor;

  /// Whether the watch runs until it is stopped.
  final bool persistent;

  /// Whether a scheduled job repeats until deleted or session close.
  final bool recurring;

  /// Whether [taskId] came from structured metadata or output text rather than
  /// falling back to the tool call id.
  final bool hasExplicitTaskId;

  /// Whether [persistent] was explicitly stated by the tool's metadata or kind
  /// rather than inferred from absent fields.
  final bool hasExplicitPersistence;

  /// Whether [recurring] was explicitly stated by the tool's metadata or kind
  /// rather than defaulted.
  final bool hasExplicitRecurring;

  /// Lifecycle relation between this watch and its originating tool call.
  final AcpWatchLifecycle lifecycle;

  /// 1-based member index when one tool call spawns multiple independent
  /// workers, or `null` for a single watch.
  final int? memberIndex;
}

/// The parts of one tool call that background work is recognized from.
///
/// It is small enough to keep for every live call, and can be read either
/// from a merged [AcpToolCallEntry] or by merging raw updates as they arrive.
@immutable
final class AcpBackgroundToolView {
  /// Creates a view.
  const AcpBackgroundToolView({
    this.toolCallId,
    this.name,
    this.title,
    this.kind,
    this.status,
    this.input = const <String, Object?>{},
    this.hasTerminal = false,
    this.terminalIds = const <String>[],
    this.terminalOutput = '',
    this.contentText = '',
    this.contentTail = '',
    this.rawOutputText = '',
    this.rawOutputTail = '',
    this.rawOutputMap,
    this.toolResponse,
    this.exited = false,
    this.hasShellExit = false,
    this.exitedShellIds = const <String>[],
    this.listedExitedShellIds = const <String>[],
  });

  /// Reads a view from a merged timeline entry.
  factory AcpBackgroundToolView.fromEntry(AcpToolCallEntry entry) {
    final name = entry.name ?? _toolNameOf(entry.meta);
    final input = _slimInput(entry.rawInput) ?? const <String, Object?>{};
    final contentFull = _joinedContentText(entry.content);
    final rawOutputFull = _joinedRawOutputText(entry.rawOutput);
    final shellExit = _shellExitInfoOf(entry.rawOutput);
    final listedExitedShellIds =
        _isListShellTool(name: name, title: entry.title, input: input)
        ? _extractListedExitedShellIds([contentFull, rawOutputFull])
        : const <String>[];
    return AcpBackgroundToolView(
      toolCallId: entry.toolCallId,
      name: name,
      title: entry.title,
      kind: entry.toolKind,
      status: entry.status,
      input: input,
      hasTerminal:
          entry.content.any((item) => item is AcpToolTerminal) ||
          entry.streamedTerminalId != null,
      terminalIds: _terminalIdsOf(entry.content, const <String>[]),
      terminalOutput: _head(entry.streamedTerminalOutput ?? ''),
      contentText: _head(contentFull),
      contentTail: _tail(contentFull),
      rawOutputText: _head(rawOutputFull),
      rawOutputTail: _tail(rawOutputFull),
      rawOutputMap: _rawOutputMap(entry.rawOutput),
      toolResponse: _toolResponseOf(entry.meta),
      exited:
          entry.meta['terminal_exit'] is Map ||
          entry.streamedTerminalExitCode != null ||
          entry.streamedTerminalSignal != null ||
          shellExit.hasShellExit,
      hasShellExit: shellExit.hasShellExit,
      exitedShellIds: shellExit.shellIds,
      listedExitedShellIds: listedExitedShellIds,
    );
  }

  /// Tool call identifier, used as a fallback task id for tools that do not
  /// report a separate id.
  final String? toolCallId;

  /// Machine-readable tool name, such as `Bash`, `Monitor`, or `ScheduleWakeup`.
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

  /// Display terminals the call's content names.
  final List<String> terminalIds;

  /// Start of the output streamed to the call's terminal.
  final String terminalOutput;

  /// Start of the call's text content.
  final String contentText;

  /// End of the call's text content, kept for end-of-output exit markers.
  final String contentTail;

  /// Start of the call's raw text output.
  final String rawOutputText;

  /// End of the call's raw text output, kept for end-of-output exit markers.
  final String rawOutputTail;

  /// Slimmed object-valued `rawOutput` when the provider sends structured JSON.
  final AcpJsonMap? rawOutputMap;

  /// Structured tool result an agent attached, such as
  /// `_meta.claudeCode.toolResponse`.
  final AcpJsonMap? toolResponse;

  /// Whether the call's terminal or shell exited.
  final bool exited;

  /// Whether structured `rawOutput.contents` reported a `shell_exit` entry.
  final bool hasShellExit;

  /// Shell identifiers reported in structured `rawOutput.contents` `shell_exit`
  /// entries.
  final List<String> exitedShellIds;

  /// Completed shell identifiers extracted from untruncated `list_bash` /
  /// `list_powershell` listings before head truncation.
  final List<String> listedExitedShellIds;

  /// Returns this view with [update] merged in, the way the timeline merges
  /// tool call updates: fields an update carries replace earlier ones, and
  /// terminal output accumulates.
  AcpBackgroundToolView merge(AcpToolCallUpdate update) {
    final meta = update.meta;
    final output =
        AcpJson.objectField(meta, 'terminal_output') ??
        AcpJson.objectField(meta, 'terminal_output_delta');
    final chunk = output == null ? null : AcpJson.string(output, 'data');
    final mergedName = update.name ?? _toolNameOf(meta) ?? name;
    final mergedTitle = update.title ?? title;
    final mergedInput = _slimInput(update.rawInput) ?? input;
    final content = update.content;
    final contentFull = content == null ? null : _joinedContentText(content);
    final rawOutputFull = update.rawOutput == null
        ? null
        : _joinedRawOutputText(update.rawOutput);
    final shellExit = update.rawOutput == null
        ? null
        : _shellExitInfoOf(update.rawOutput);
    final mergedExitedShellIds = shellExit == null
        ? exitedShellIds
        : _mergeUniqueIds(exitedShellIds, shellExit.shellIds);
    final mergedHasShellExit =
        hasShellExit || (shellExit?.hasShellExit ?? false);
    final isListShell = _isListShellTool(
      name: mergedName,
      title: mergedTitle,
      input: mergedInput,
    );
    final mergedListedExitedShellIds = !isListShell
        ? const <String>[]
        : _mergeUniqueUnboundedIds(
            listedExitedShellIds,
            _extractListedExitedShellIds([?contentFull, ?rawOutputFull]),
          );
    return AcpBackgroundToolView(
      toolCallId: update.toolCallId.isNotEmpty ? update.toolCallId : toolCallId,
      name: mergedName,
      title: mergedTitle,
      kind: update.toolKind ?? kind,
      status: update.status ?? status,
      input: mergedInput,
      hasTerminal:
          hasTerminal ||
          meta['terminal_info'] is Map ||
          (content?.any((item) => item is AcpToolTerminal) ?? false),
      terminalIds: content == null
          ? terminalIds
          : _terminalIdsOf(content, terminalIds),
      terminalOutput:
          chunk == null || terminalOutput.length >= _maxResultTextChars
          ? terminalOutput
          : _head('$terminalOutput$chunk'),
      contentText: contentFull == null ? contentText : _head(contentFull),
      contentTail: contentFull == null ? contentTail : _tail(contentFull),
      rawOutputText: rawOutputFull == null
          ? rawOutputText
          : _head(rawOutputFull),
      rawOutputTail: rawOutputFull == null
          ? rawOutputTail
          : _tail(rawOutputFull),
      rawOutputMap: update.rawOutput == null
          ? rawOutputMap
          : _rawOutputMap(update.rawOutput),
      toolResponse: _toolResponseOf(meta) ?? toolResponse,
      exited: exited || meta['terminal_exit'] is Map || mergedHasShellExit,
      hasShellExit: mergedHasShellExit,
      exitedShellIds: mergedExitedShellIds,
      listedExitedShellIds: mergedListedExitedShellIds,
    );
  }

  /// Whether the call shows the display terminal [terminalId]: its content
  /// names that terminal, or, when it names none, the terminal carries the
  /// call's own id, as Claude Agent ACP names them.
  bool showsTerminal(String terminalId) => terminalIds.isEmpty
      ? toolCallId == terminalId
      : terminalIds.contains(terminalId);

  /// Returns this view with its terminal exited.
  ///
  /// An agent that streams a command through an ACP v2 display terminal
  /// reports the command's end only on the terminal (`terminal_update` with an
  /// `exitStatus`), not on the call.
  AcpBackgroundToolView withTerminalExit() =>
      exited ? this : _copy(exited: true);

  /// Returns this view showing the display terminal [terminalId], which an
  /// ACP v2 agent can attach after the call with a `tool_call_content_chunk`.
  AcpBackgroundToolView withTerminal(String terminalId) {
    final ids = _terminalIdsOf([
      AcpToolTerminal(terminalId: terminalId),
    ], terminalIds);
    return hasTerminal && ids == terminalIds
        ? this
        : _copy(hasTerminal: true, terminalIds: ids);
  }

  AcpBackgroundToolView _copy({
    bool? hasTerminal,
    List<String>? terminalIds,
    bool? exited,
  }) => AcpBackgroundToolView(
    toolCallId: toolCallId,
    name: name,
    title: title,
    kind: kind,
    status: status,
    input: input,
    hasTerminal: hasTerminal ?? this.hasTerminal,
    terminalIds: terminalIds ?? this.terminalIds,
    terminalOutput: terminalOutput,
    contentText: contentText,
    contentTail: contentTail,
    rawOutputText: rawOutputText,
    rawOutputTail: rawOutputTail,
    rawOutputMap: rawOutputMap,
    toolResponse: toolResponse,
    exited: exited ?? this.exited,
    hasShellExit: hasShellExit,
    exitedShellIds: exitedShellIds,
    listedExitedShellIds: listedExitedShellIds,
  );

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

  String get _normalizedName => name?.trim().toLowerCase() ?? '';

  AcpJsonMap get _responseOrJson =>
      toolResponse ??
      rawOutputMap ??
      _jsonObject(rawOutputText) ??
      _jsonObject(contentText) ??
      const <String, Object?>{};

  bool get _isCommand =>
      kind == AcpToolKind.execute ||
      hasTerminal ||
      AcpJson.string(input, 'command') != null;

  /// Whether merged metadata explicitly disqualifies this call from being
  /// tracked as an active background command (for example Copilot CLI
  /// `detach: true` services, which outlive the turn and emit no idle exit).
  bool get isDisqualifiedCommand =>
      input['detach'] == true ||
      _leading(_copilotDetachedBackgroundStartPattern) != null;

  /// The background command this call started, or `null`.
  AcpBackgroundCommandFacts? get backgroundCommand {
    if (!_isCommand || watch != null || isDisqualifiedCommand) return null;
    final text = _resultText;
    final mode = AcpJson.string(input, 'mode')?.trim().toLowerCase();
    final flagged =
        input['run_in_background'] == true ||
        input['runInBackground'] == true ||
        mode == 'async';
    final response = _responseOrJson;
    final structuredId =
        AcpJson.identifier(response, 'backgroundTaskId') ??
        (flagged
            ? AcpJson.identifier(response, 'shellId') ??
                  AcpJson.identifier(response, 'shell_id') ??
                  AcpJson.identifier(response, 'taskId') ??
                  AcpJson.identifier(response, 'task_id')
            : null);
    final match =
        _leading(_backgroundIdPattern) ??
        (flagged ? _leading(_copilotBackgroundStartPattern) : null);
    if (!flagged && structuredId == null && match == null) return null;
    return AcpBackgroundCommandFacts(
      taskId:
          structuredId ??
          match?.group(1) ??
          (flagged
              ? AcpJson.identifier(input, 'shellId') ??
                    AcpJson.identifier(input, 'shell_id')
              : null),
      outputPath:
          _outputPath(text) ??
          AcpJson.string(toolResponse ?? const {}, 'outputFile'),
      description: _nonBlank(AcpJson.string(input, 'description')),
      command: _nonBlank(AcpJson.string(input, 'command')),
      exited: exited,
    );
  }

  /// Whether merged metadata explicitly disqualifies this call from being
  /// tracked as a session-scoped live watch (for example durable cron jobs or
  /// daemon schedules that outlive the session).
  bool get isDisqualifiedWatch {
    final response = _responseOrJson;
    return input['durable'] == true ||
        response['durable'] == true ||
        input['IsDaemon'] == true ||
        input['isDaemon'] == true;
  }

  /// All watches, workflows, swarm workers, or scheduled waits this call
  /// represents (multiple entries for grouped swarm spawns).
  List<AcpBackgroundWatchFacts> get watches {
    final swarmMembers = _swarmWatches;
    if (swarmMembers.isNotEmpty) return swarmMembers;
    final single =
        _monitorWatch ?? _scheduleWakeupWatch ?? _cronWatch ?? _workflowWatch;
    return single == null ? const [] : [single];
  }

  /// First watch, workflow, swarm worker, or scheduled wait this call started,
  /// or `null`.
  AcpBackgroundWatchFacts? get watch => watches.firstOrNull;

  AcpBackgroundWatchFacts? get _monitorWatch {
    if (_normalizedName == 'swarm_wait') {
      final id = _nonBlank(toolCallId);
      if (id == null) return null;
      final mentionsOnly =
          input['mentions_only'] != false && input['mentionsOnly'] != false;
      return AcpBackgroundWatchFacts(
        taskId: id,
        description: mentionsOnly ? 'Swarm board' : 'Swarm board updates',
        persistent: true,
        hasExplicitTaskId: false,
        hasExplicitPersistence: true,
        lifecycle: AcpWatchLifecycle.whileRunning,
      );
    }
    final text = _resultText;
    final started = _leading(_watchStartedPattern);
    final trimmedTitle = title?.trim().toLowerCase() ?? '';
    final isMonitorName = _normalizedName == 'monitor';
    final isMonitorTitle =
        _normalizedName.isEmpty &&
        (trimmedTitle == 'monitor' || trimmedTitle.startsWith('monitor:'));
    if (!isMonitorName && !isMonitorTitle && started == null) return null;
    final response = _responseOrJson;
    final explicitTaskId =
        AcpJson.identifier(response, 'taskId') ??
        AcpJson.identifier(response, 'task_id') ??
        started?.group(1) ??
        _taskReferencePattern.firstMatch(text)?.group(1);
    final taskId =
        explicitTaskId ??
        (isMonitorName || isMonitorTitle ? _nonBlank(toolCallId) : null);
    if (taskId == null) return null;
    final timeoutMs =
        _integer(input['timeout_ms']) ??
        _integer(input['timeoutMs']) ??
        _integer(response['timeoutMs']);
    return AcpBackgroundWatchFacts(
      taskId: taskId,
      description:
          _nonBlank(AcpJson.string(input, 'description')) ??
          _nonBlank(AcpJson.string(input, 'command')),
      timeout: timeoutMs != null && timeoutMs > 0
          ? Duration(milliseconds: timeoutMs)
          : _expiresIn(text),
      persistent: response['persistent'] == true || input['persistent'] == true,
      hasExplicitTaskId: explicitTaskId != null,
      hasExplicitPersistence:
          response['persistent'] is bool || input['persistent'] is bool,
    );
  }

  AcpBackgroundWatchFacts? get _scheduleWakeupWatch {
    final tool = _normalizedName;
    final isClaudeWakeup =
        tool == 'schedulewakeup' || tool == 'schedule_wakeup';
    final isGenericSchedule = tool == 'schedule';
    if (!isClaudeWakeup && !isGenericSchedule) return null;
    final response = _responseOrJson;
    if (isGenericSchedule &&
        (input['IsDaemon'] == true || input['isDaemon'] == true)) {
      return null;
    }
    final cronExpr = _nonBlank(
      AcpJson.string(input, 'CronExpression') ??
          AcpJson.string(input, 'cronExpression') ??
          AcpJson.string(input, 'cron') ??
          AcpJson.string(response, 'cron'),
    );
    if (isGenericSchedule && cronExpr != null) {
      // Handled by _cronWatch so recurring schedules display as Cron.
      return null;
    }
    final delaySec =
        _integer(input['delaySeconds']) ??
        _integer(input['delay_seconds']) ??
        _integer(input['DurationSeconds']) ??
        _integer(input['durationSeconds']) ??
        _integer(response['delaySeconds']) ??
        _integer(response['delay_seconds']);
    final scheduledFor = _epochDateTime(
      response['scheduledFor'] ?? response['scheduled_for'],
    );
    final timeout = delaySec != null && delaySec > 0
        ? Duration(seconds: delaySec)
        : _expiresIn(_resultText);
    if (isGenericSchedule && timeout == null && scheduledFor == null) {
      return null;
    }
    final structuredTaskId =
        AcpJson.identifier(response, 'taskId') ??
        AcpJson.identifier(response, 'task_id') ??
        AcpJson.identifier(response, 'TaskId') ??
        AcpJson.identifier(response, 'id');
    final explicitTaskId =
        structuredTaskId ??
        _idParenPattern.firstMatch(_resultText)?.group(1) ??
        (isGenericSchedule
            ? _strictTaskReferencePattern.firstMatch(_resultText)?.group(1)
            : _taskReferencePattern.firstMatch(_resultText)?.group(1));
    final taskId = explicitTaskId ?? _nonBlank(toolCallId);
    if (taskId == null) return null;
    final description =
        _nonBlank(AcpJson.string(input, 'reason')) ??
        _nonBlank(AcpJson.string(input, 'description')) ??
        _nonBlank(AcpJson.string(input, 'Prompt')) ??
        _nonBlank(AcpJson.string(input, 'prompt'));
    return AcpBackgroundWatchFacts(
      taskId: taskId,
      kind: AcpBackgroundWatchKind.schedule,
      description: description,
      timeout: timeout,
      scheduledFor: scheduledFor,
      hasExplicitTaskId: explicitTaskId != null,
      lifecycle:
          isGenericSchedule && explicitTaskId == null && scheduledFor == null
          ? AcpWatchLifecycle.whileRunning
          : AcpWatchLifecycle.detached,
    );
  }

  List<AcpBackgroundWatchFacts> get _swarmWatches {
    if (_normalizedName != 'swarm') return const [];
    final action =
        (AcpJson.string(input, 'action') ?? AcpJson.string(input, 'Action'))
            ?.trim()
            .toLowerCase();
    if (action != 'add') return const [];
    final workerName = _nonBlank(AcpJson.string(input, 'name'));
    if (workerName == null) return const [];
    final tasksCount = _integer(input['tasksCount']);
    final copies = _integer(input['n']);
    final groupCount = tasksCount != null && tasksCount > 1
        ? tasksCount
        : (copies != null && copies > 1 ? copies : 1);
    final normalizedName = workerName.toLowerCase();
    if (groupCount <= 1) {
      return [
        AcpBackgroundWatchFacts(
          taskId: 'swarm:$normalizedName',
          kind: AcpBackgroundWatchKind.swarm,
          description: workerName,
          persistent: true,
          hasExplicitPersistence: true,
          lifecycle: AcpWatchLifecycle.afterCompletion,
        ),
      ];
    }
    final bounded = groupCount > _maxSwarmGroupMembers
        ? _maxSwarmGroupMembers
        : groupCount;
    return [
      for (var i = 1; i <= bounded; i++)
        AcpBackgroundWatchFacts(
          taskId: 'swarm:$normalizedName-$i',
          kind: AcpBackgroundWatchKind.swarm,
          description: '$workerName-$i',
          persistent: true,
          hasExplicitPersistence: true,
          lifecycle: AcpWatchLifecycle.afterCompletion,
          memberIndex: i,
        ),
    ];
  }

  AcpBackgroundWatchFacts? get _cronWatch {
    final tool = _normalizedName;
    final isCronCreate = tool == 'croncreate' || tool == 'cron_create';
    final isScheduleCron =
        tool == 'schedule' &&
        _nonBlank(
              AcpJson.string(input, 'CronExpression') ??
                  AcpJson.string(input, 'cronExpression'),
            ) !=
            null;
    if (!isCronCreate && !isScheduleCron) return null;
    final response = _responseOrJson;
    if (input['durable'] == true ||
        response['durable'] == true ||
        input['IsDaemon'] == true ||
        input['isDaemon'] == true) {
      return null;
    }
    final cronExpr = _nonBlank(
      AcpJson.string(input, 'cron') ??
          AcpJson.string(input, 'CronExpression') ??
          AcpJson.string(input, 'cronExpression') ??
          AcpJson.string(response, 'cron'),
    );
    final structuredTaskId =
        AcpJson.identifier(response, 'id') ??
        AcpJson.identifier(response, 'jobId') ??
        AcpJson.identifier(response, 'job_id') ??
        AcpJson.identifier(response, 'taskId') ??
        AcpJson.identifier(response, 'task_id') ??
        AcpJson.identifier(response, 'TaskId');
    final explicitTaskId =
        structuredTaskId ??
        _idParenPattern.firstMatch(_resultText)?.group(1) ??
        (isScheduleCron
            ? _strictTaskReferencePattern.firstMatch(_resultText)?.group(1)
            : _taskReferencePattern.firstMatch(_resultText)?.group(1));
    final taskId = explicitTaskId ?? _nonBlank(toolCallId);
    if (taskId == null) return null;
    final explicitRecurring =
        isScheduleCron ||
        input['recurring'] is bool ||
        response['recurring'] is bool;
    final recurring =
        isScheduleCron ||
        (input['recurring'] != false && response['recurring'] != false);
    final description =
        _nonBlank(AcpJson.string(input, 'prompt')) ??
        _nonBlank(AcpJson.string(input, 'Prompt')) ??
        _nonBlank(AcpJson.string(input, 'description'));
    final timeout = recurring ? null : _expiresIn(_resultText);
    return AcpBackgroundWatchFacts(
      taskId: taskId,
      kind: AcpBackgroundWatchKind.cron,
      description: description,
      scheduleExpression: cronExpr,
      timeout: timeout,
      persistent: recurring || timeout == null,
      recurring: recurring,
      hasExplicitTaskId: explicitTaskId != null,
      hasExplicitPersistence: explicitRecurring,
      hasExplicitRecurring: explicitRecurring,
      lifecycle: isScheduleCron && explicitTaskId == null
          ? AcpWatchLifecycle.whileRunning
          : AcpWatchLifecycle.detached,
    );
  }

  AcpBackgroundWatchFacts? get _workflowWatch {
    final tool = _normalizedName;
    final isRunWorkflow = tool == 'run_workflow';
    final response = _responseOrJson;
    final workflowName = _nonBlank(
      AcpJson.string(input, 'workflow_name') ??
          AcpJson.string(input, 'workflowName') ??
          AcpJson.string(response, 'workflowName') ??
          AcpJson.string(response, 'workflow_name'),
    );
    if (tool != 'workflow' && !isRunWorkflow && workflowName == null) {
      return null;
    }
    final explicitTaskId = isRunWorkflow
        ? null
        : AcpJson.identifier(response, 'taskId') ??
              AcpJson.identifier(response, 'task_id') ??
              _taskReferencePattern.firstMatch(_resultText)?.group(1);
    final taskId = explicitTaskId ?? _nonBlank(toolCallId);
    if (taskId == null) return null;
    return AcpBackgroundWatchFacts(
      taskId: taskId,
      kind: AcpBackgroundWatchKind.workflow,
      description:
          _nonBlank(AcpJson.string(input, 'Description')) ??
          _nonBlank(AcpJson.string(input, 'description')) ??
          workflowName ??
          _pathBasename(AcpJson.string(input, 'ScriptPath')) ??
          _nonBlank(title),
      persistent: true,
      hasExplicitTaskId: explicitTaskId != null,
      hasExplicitPersistence: true,
      lifecycle: isRunWorkflow
          ? AcpWatchLifecycle.whileRunning
          : AcpWatchLifecycle.detached,
    );
  }

  /// The task a completed stop request ended, or `null`.
  ///
  /// The result must name the task and either come from a stop tool or say
  /// that the task stopped, so a call that only reads a task's output never
  /// counts.
  String? get stoppedTaskId {
    if (status != AcpToolStatus.completed) return null;
    final response = _responseOrJson;
    final tool = _normalizedName;
    final normalizedTitle = title?.trim().toLowerCase() ?? '';
    final hasCommand = AcpJson.string(input, 'command') != null;
    final action =
        (AcpJson.string(input, 'Action') ?? AcpJson.string(input, 'action'))
            ?.trim()
            .toLowerCase();
    if (tool == 'swarm' && action == 'kill') {
      final target = _nonBlank(AcpJson.string(input, 'name'));
      return target == null ? null : 'swarm:${target.toLowerCase()}';
    }
    if (tool == 'post_message' && input['postDone'] == true) {
      // A coordinator's bare `[done]` post signals the swarm stall monitor to
      // go dormant.
      return 'swarm:monitor';
    }
    final stopTool =
        tool == 'taskstop' ||
        tool == 'killshell' ||
        tool == 'killbash' ||
        tool == 'stop_bash' ||
        tool == 'stopbash' ||
        tool == 'stop_powershell' ||
        tool == 'stoppowershell' ||
        tool == 'crondelete' ||
        tool == 'cron_delete' ||
        (tool == 'manage_task' && action == 'kill') ||
        (tool.isEmpty &&
            !hasCommand &&
            (normalizedTitle == 'stopping shell session' ||
                normalizedTitle == 'stopping powershell session' ||
                normalizedTitle == 'stop_bash' ||
                normalizedTitle == 'stop_powershell'));
    final stoppedMatch = stopTool
        ? _leading(_copilotShellStoppedPattern)
        : null;
    final id =
        AcpJson.identifier(response, 'task_id') ??
        AcpJson.identifier(response, 'taskId') ??
        AcpJson.identifier(response, 'TaskId') ??
        AcpJson.identifier(response, 'shell_id') ??
        AcpJson.identifier(response, 'shellId') ??
        AcpJson.identifier(response, 'job_id') ??
        AcpJson.identifier(response, 'jobId') ??
        AcpJson.identifier(response, 'id') ??
        stoppedMatch?.group(1) ??
        (stopTool
            ? AcpJson.identifier(input, 'task_id') ??
                  AcpJson.identifier(input, 'taskId') ??
                  AcpJson.identifier(input, 'TaskId') ??
                  AcpJson.identifier(input, 'shell_id') ??
                  AcpJson.identifier(input, 'shellId') ??
                  AcpJson.identifier(input, 'job_id') ??
                  AcpJson.identifier(input, 'jobId') ??
                  AcpJson.identifier(input, 'id')
            : null);
    if (id == null) return null;
    final message = AcpJson.string(response, 'message')?.toLowerCase() ?? '';
    final stopMessage = message.contains('stopped') || message.contains('kill');
    return stopTool || stopMessage ? id : null;
  }

  /// Background command task ids this tool call confirmed have exited or no
  /// longer exist (for example Copilot CLI `read_bash` / `read_powershell`
  /// `shell_exit` entries, tail completion markers, or unknown-shell errors).
  List<String> get exitedCommandTaskIds {
    final ids = <String>{};
    void add(String? candidate) {
      final trimmed = candidate?.trim();
      if (trimmed == null || trimmed.isEmpty) return;
      ids.add(trimmed);
    }

    final response = _responseOrJson;
    if (status != AcpToolStatus.cancelled) {
      for (final shellId in exitedShellIds) {
        add(shellId);
      }
      if (hasShellExit && ids.isEmpty) {
        add(
          AcpJson.identifier(response, 'shellId') ??
              AcpJson.identifier(response, 'shell_id') ??
              AcpJson.identifier(input, 'shellId') ??
              AcpJson.identifier(input, 'shell_id'),
        );
      }
    }

    final tool = _normalizedName;
    final normalizedTitle = title?.trim().toLowerCase() ?? '';
    final hasCommand = AcpJson.string(input, 'command') != null;
    final isReadShellTool =
        tool == 'read_bash' ||
        tool == 'readbash' ||
        tool == 'read_powershell' ||
        tool == 'readpowershell' ||
        (tool.isEmpty &&
            !hasCommand &&
            (normalizedTitle == 'read_bash' ||
                normalizedTitle == 'read_powershell' ||
                normalizedTitle == 'reading shell output' ||
                normalizedTitle == 'reading powershell output'));
    if (isReadShellTool &&
        (status == AcpToolStatus.completed || status == AcpToolStatus.failed)) {
      final expectedShellId =
          AcpJson.identifier(input, 'shellId') ??
          AcpJson.identifier(input, 'shell_id') ??
          AcpJson.identifier(response, 'shellId') ??
          AcpJson.identifier(response, 'shell_id');
      for (final tail in [contentTail, rawOutputTail, _tail(terminalOutput)]) {
        if (tail.isEmpty) continue;
        if (_copilotShellExitTailPattern.firstMatch(tail) case final match?) {
          final matchedId = match.group(1);
          if (expectedShellId == null || matchedId == expectedShellId) {
            add(matchedId);
          }
        }
      }
    }

    if (!hasCommand && status == AcpToolStatus.failed) {
      final shellId =
          AcpJson.identifier(input, 'shellId') ??
          AcpJson.identifier(input, 'shell_id') ??
          AcpJson.identifier(response, 'shellId') ??
          AcpJson.identifier(response, 'shell_id');
      if (shellId != null) {
        final message = (AcpJson.string(response, 'message') ?? _resultText)
            .toLowerCase();
        if (message.contains('unknown shell id') ||
            message.contains('not found') ||
            message.contains('no active shell sessions') ||
            message.contains('already exited') ||
            message.contains('already stopped')) {
          add(shellId);
        }
      }
    }

    if (status == AcpToolStatus.completed &&
        _isListShellTool(name: name, title: title, input: input)) {
      for (final shellId in listedExitedShellIds) {
        add(shellId);
      }
      for (final match in _copilotListExitedShellPattern.allMatches(
        _resultText,
      )) {
        add(match.group(1));
      }
    }

    return ids.toList(growable: false);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBackgroundToolView &&
          toolCallId == other.toolCallId &&
          name == other.name &&
          title == other.title &&
          kind == other.kind &&
          status == other.status &&
          hasTerminal == other.hasTerminal &&
          const ListEquality<String>().equals(terminalIds, other.terminalIds) &&
          terminalOutput == other.terminalOutput &&
          contentText == other.contentText &&
          contentTail == other.contentTail &&
          rawOutputText == other.rawOutputText &&
          rawOutputTail == other.rawOutputTail &&
          exited == other.exited &&
          hasShellExit == other.hasShellExit &&
          const ListEquality<String>().equals(
            exitedShellIds,
            other.exitedShellIds,
          ) &&
          const ListEquality<String>().equals(
            listedExitedShellIds,
            other.listedExitedShellIds,
          ) &&
          const DeepCollectionEquality().equals(input, other.input) &&
          const DeepCollectionEquality().equals(
            rawOutputMap,
            other.rawOutputMap,
          ) &&
          const DeepCollectionEquality().equals(
            toolResponse,
            other.toolResponse,
          );

  @override
  int get hashCode => Object.hash(
    toolCallId,
    name,
    title,
    kind,
    status,
    hasTerminal,
    const ListEquality<String>().hash(terminalIds),
    terminalOutput,
    contentText,
    contentTail,
    rawOutputText,
    rawOutputTail,
    exited,
    hasShellExit,
    const ListEquality<String>().hash(exitedShellIds),
    const ListEquality<String>().hash(listedExitedShellIds),
    const DeepCollectionEquality().hash(input),
    const DeepCollectionEquality().hash(rawOutputMap),
    const DeepCollectionEquality().hash(toolResponse),
  );
}

/// Whether the agent reported that [entry]'s terminal exited, with or without
/// an exit code: `_meta.terminal_exit` can carry `null` for both the code and
/// the signal.
bool acpToolTerminalExited(AcpToolCallEntry entry) =>
    entry.meta['terminal_exit'] is Map ||
    entry.streamedTerminalExitCode != null ||
    entry.streamedTerminalSignal != null ||
    _shellExitInfoOf(entry.rawOutput).hasShellExit;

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

  /// Parses one command item from a bridge snapshot.
  static AcpLiveBackgroundCommand? tryFromJson(AcpJsonMap json) {
    final sessionId = AcpJson.identifier(json, 'sessionId');
    final title = _nonBlank(AcpJson.string(json, 'title'));
    if (sessionId == null || title == null) return null;
    return AcpLiveBackgroundCommand(
      sessionId: sessionId,
      title: _boundedField(title)!,
      description: _boundedField(AcpJson.string(json, 'description')),
      command: _boundedField(AcpJson.string(json, 'command')),
      taskId: AcpJson.identifier(json, 'taskId'),
      outputPath: _boundedField(AcpJson.string(json, 'outputPath')),
    );
  }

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

/// A watch, workflow, or scheduled timer started on the current connection
/// that may still be running or waiting.
///
/// Its end is approximate on ACP v1: the agent reports no end, so it is assumed
/// to run until [expiresAt] unless a stop request names it first.
@immutable
final class AcpLiveBackgroundWatch {
  /// Creates a live watch or scheduled wait.
  const AcpLiveBackgroundWatch({
    required this.sessionId,
    required this.taskId,
    required this.startedAt,
    this.kind = AcpBackgroundWatchKind.monitor,
    this.lifecycle = AcpWatchLifecycle.detached,
    this.memberIndex,
    this.description,
    this.scheduleExpression,
    this.expiresAt,
    this.recurring = false,
  });

  /// Parses one watch or schedule item from a bridge snapshot.
  static AcpLiveBackgroundWatch? tryFromJson(AcpJsonMap json) {
    final sessionId = AcpJson.identifier(json, 'sessionId');
    final taskId = AcpJson.identifier(json, 'taskId');
    final startedAt = _epochDateTime(json['startedAtMs']);
    if (sessionId == null || taskId == null || startedAt == null) return null;
    final rawMemberIndex = _integer(json['memberIndex']);
    return AcpLiveBackgroundWatch(
      sessionId: sessionId,
      taskId: taskId,
      startedAt: startedAt,
      kind: AcpBackgroundWatchKind.fromWireName(AcpJson.string(json, 'kind')),
      lifecycle: AcpWatchLifecycle.fromWireName(
        AcpJson.string(json, 'lifecycle'),
      ),
      memberIndex: rawMemberIndex != null && rawMemberIndex > 0
          ? rawMemberIndex
          : null,
      description: _boundedField(AcpJson.string(json, 'description')),
      scheduleExpression: _boundedField(
        AcpJson.string(json, 'scheduleExpression'),
      ),
      expiresAt: _epochDateTime(json['expiresAtMs']),
      recurring: json['recurring'] == true,
    );
  }

  /// ACP session that owns the watch.
  final String sessionId;

  /// Agent task id.
  final String taskId;

  /// Category of watch or scheduled wait.
  final AcpBackgroundWatchKind kind;

  /// Lifecycle relation between this watch and its originating tool call.
  final AcpWatchLifecycle lifecycle;

  /// 1-based member index when one tool call spawned multiple independent
  /// workers, or `null` for a single watch.
  final int? memberIndex;

  /// What the agent watches or waits for (never logged).
  final String? description;

  /// Cron expression when [kind] is [AcpBackgroundWatchKind.cron] (never
  /// logged).
  final String? scheduleExpression;

  /// When the watch was confirmed started.
  final DateTime startedAt;

  /// Latest time the watch can still run or when a one-shot timer fires, or
  /// `null` until it is stopped.
  final DateTime? expiresAt;

  /// Whether this scheduled job repeats until stopped.
  final bool recurring;

  @override
  bool operator ==(Object other) =>
      other is AcpLiveBackgroundWatch &&
      sessionId == other.sessionId &&
      taskId == other.taskId &&
      kind == other.kind &&
      lifecycle == other.lifecycle &&
      memberIndex == other.memberIndex &&
      description == other.description &&
      scheduleExpression == other.scheduleExpression &&
      startedAt == other.startedAt &&
      expiresAt == other.expiresAt &&
      recurring == other.recurring;

  @override
  int get hashCode => Object.hash(
    sessionId,
    taskId,
    kind,
    lifecycle,
    memberIndex,
    description,
    scheduleExpression,
    startedAt,
    expiresAt,
    recurring,
  );
}

/// One background command entry inside an [AcpBackgroundWorkSnapshot].
@immutable
final class AcpBackgroundCommandSnapshotEntry {
  /// Creates a snapshot entry for [toolCallId].
  const AcpBackgroundCommandSnapshotEntry({
    required this.toolCallId,
    required this.command,
  });

  /// Unscoped wire `toolCallId` within [command.sessionId].
  final String toolCallId;

  /// Command metadata.
  final AcpLiveBackgroundCommand command;

  @override
  bool operator ==(Object other) =>
      other is AcpBackgroundCommandSnapshotEntry &&
      toolCallId == other.toolCallId &&
      command == other.command;

  @override
  int get hashCode => Object.hash(toolCallId, command);
}

/// One watch or scheduled-wait entry inside an [AcpBackgroundWorkSnapshot].
@immutable
final class AcpBackgroundWatchSnapshotEntry {
  /// Creates a snapshot entry for [toolCallId].
  const AcpBackgroundWatchSnapshotEntry({
    required this.toolCallId,
    required this.watch,
  });

  /// Unscoped wire `toolCallId` within [watch.sessionId].
  final String toolCallId;

  /// Watch or schedule metadata.
  final AcpLiveBackgroundWatch watch;

  @override
  bool operator ==(Object other) =>
      other is AcpBackgroundWatchSnapshotEntry &&
      toolCallId == other.toolCallId &&
      watch == other.watch;

  @override
  int get hashCode => Object.hash(toolCallId, watch);
}

/// Bridge-primed snapshot of background commands and watches still live on the
/// provider process when a client attaches.
@immutable
final class AcpBackgroundWorkSnapshot {
  /// Creates a bridge snapshot.
  AcpBackgroundWorkSnapshot({
    List<AcpBackgroundCommandSnapshotEntry> commands = const [],
    List<AcpBackgroundWatchSnapshotEntry> watches = const [],
  }) : commands = List.unmodifiable(commands),
       watches = List.unmodifiable(watches);

  /// Parses [kAcpBackgroundWorkSnapshotMethod] notification params.
  static AcpBackgroundWorkSnapshot? tryFromJson(AcpJsonMap json) {
    final commands = <AcpBackgroundCommandSnapshotEntry>[];
    final rawCommands = AcpJson.listField(json, 'commands');
    if (rawCommands != null) {
      for (final raw in rawCommands) {
        if (commands.length >= _maxSnapshotItems) break;
        final object = AcpJson.object(raw);
        if (object == null) continue;
        final toolCallId = AcpJson.identifier(object, 'toolCallId');
        final item = toolCallId == null
            ? null
            : AcpLiveBackgroundCommand.tryFromJson(object);
        if (toolCallId != null && item != null) {
          commands.add(
            AcpBackgroundCommandSnapshotEntry(
              toolCallId: toolCallId,
              command: item,
            ),
          );
        }
      }
    }
    final watches = <AcpBackgroundWatchSnapshotEntry>[];
    final rawWatches = AcpJson.listField(json, 'watches');
    if (rawWatches != null) {
      for (final raw in rawWatches) {
        if (watches.length >= _maxSnapshotItems) break;
        final object = AcpJson.object(raw);
        if (object == null) continue;
        final toolCallId = AcpJson.identifier(object, 'toolCallId');
        final item = toolCallId == null
            ? null
            : AcpLiveBackgroundWatch.tryFromJson(object);
        if (toolCallId != null && item != null) {
          watches.add(
            AcpBackgroundWatchSnapshotEntry(
              toolCallId: toolCallId,
              watch: item,
            ),
          );
        }
      }
    }
    if (rawCommands == null && rawWatches == null) return null;
    return AcpBackgroundWorkSnapshot(commands: commands, watches: watches);
  }

  /// Live background commands reported by the bridge.
  final List<AcpBackgroundCommandSnapshotEntry> commands;

  /// Live watches and scheduled waits reported by the bridge.
  final List<AcpBackgroundWatchSnapshotEntry> watches;

  /// Whether the snapshot carries no live items.
  bool get isEmpty => commands.isEmpty && watches.isEmpty;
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

  /// Watches, workflows, and scheduled waits that may still run, keyed by
  /// scoped tool call id.
  final Map<String, AcpLiveBackgroundWatch> watches;

  /// Whether the root agent is producing output with no prompt open, as when
  /// it answers an event from background work on its own.
  final bool agentTurn;

  /// Whether there is nothing to show.
  bool get isEmpty => commands.isEmpty && watches.isEmpty && !agentTurn;

  /// Returns the live watch associated with [scopedToolId], matching both
  /// direct single-watch keys and grouped member keys belonging to
  /// [scopedToolId].
  AcpLiveBackgroundWatch? watchForToolCall(String scopedToolId) {
    final direct = watches[scopedToolId];
    if (direct != null) return direct;
    for (final MapEntry(:key, :value) in watches.entries) {
      if (value.memberIndex != null &&
          acpBackgroundWatchToolCallId(key) == scopedToolId) {
        return value;
      }
    }
    return null;
  }

  /// Whether [scopedToolId] owns any live background command or watch.
  bool containsToolCall(String scopedToolId) =>
      commands.containsKey(scopedToolId) ||
      watchForToolCall(scopedToolId) != null;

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

String? _toolNameOf(AcpJsonMap meta) => acpMetaToolName(meta);

AcpJsonMap? _toolResponseOf(AcpJsonMap meta) {
  final response = acpMetaToolResponse(meta);
  return response == null ? null : _slimResponseMap(response);
}

AcpJsonMap? _rawOutputMap(Object? rawOutput) {
  final object = AcpJson.object(rawOutput);
  if (object == null) return null;
  final slim = _slimResponseMap(object);
  return slim.isEmpty ? null : slim;
}

AcpJsonMap _slimResponseMap(AcpJsonMap response) {
  final structured = AcpJson.objectField(response, 'structuredContent');
  return {
    for (final key in const [
      'backgroundTaskId',
      'outputFile',
      'taskId',
      'task_id',
      'TaskId',
      'id',
      'jobId',
      'job_id',
      'shellId',
      'shell_id',
      'timeoutMs',
      'delaySeconds',
      'delay_seconds',
      'scheduledFor',
      'scheduled_for',
      'persistent',
      'recurring',
      'durable',
      'cron',
      'workflowName',
      'workflow_name',
      'message',
    ])
      key:
          ?(_slimValue(response[key]) ??
          (structured == null ? null : _slimValue(structured[key]))),
  };
}

({bool hasShellExit, List<String> shellIds}) _shellExitInfoOf(
  Object? rawOutput,
) {
  final object = AcpJson.object(rawOutput);
  if (object == null) {
    return (hasShellExit: false, shellIds: const <String>[]);
  }
  final contents = AcpJson.listField(object, 'contents');
  if (contents == null || contents.isEmpty) {
    return (hasShellExit: false, shellIds: const <String>[]);
  }
  var hasShellExit = false;
  final shellIds = <String>[];
  for (final item in contents) {
    final entry = AcpJson.object(item);
    if (entry == null) continue;
    final type = AcpJson.string(entry, 'type')?.trim().toLowerCase();
    if (type != 'shell_exit') continue;
    hasShellExit = true;
    final shellId =
        AcpJson.identifier(entry, 'shellId') ??
        AcpJson.identifier(entry, 'shell_id');
    if (shellId != null &&
        !shellIds.contains(shellId) &&
        shellIds.length < _maxExitedShellIds) {
      shellIds.add(shellId);
    }
  }
  return (
    hasShellExit: hasShellExit,
    shellIds: shellIds.isEmpty ? const <String>[] : List.unmodifiable(shellIds),
  );
}

/// [known] with the display terminals [content] names added.
List<String> _terminalIdsOf(List<AcpToolContent> content, List<String> known) {
  List<String>? merged;
  for (final item in content) {
    if (item is! AcpToolTerminal || item.terminalId.isEmpty) continue;
    final ids = merged ?? known;
    if (ids.contains(item.terminalId) || ids.length >= _maxTerminalIds) {
      continue;
    }
    (merged ??= List<String>.of(known)).add(item.terminalId);
  }
  return merged == null ? known : List<String>.unmodifiable(merged);
}

List<String> _mergeUniqueIds(List<String> existing, List<String> added) {
  if (added.isEmpty) return existing;
  if (existing.isEmpty) return added;
  final merged = List<String>.of(existing);
  for (final id in added) {
    if (!merged.contains(id) && merged.length < _maxExitedShellIds) {
      merged.add(id);
    }
  }
  return List<String>.unmodifiable(merged);
}

bool _isListShellTool({
  required String? name,
  required String? title,
  required AcpJsonMap input,
}) {
  if (AcpJson.string(input, 'command') != null) return false;
  final tool = name?.trim().toLowerCase() ?? '';
  if (tool == 'list_bash' || tool == 'list_powershell') return true;
  if (tool.isNotEmpty) return false;
  final normalizedTitle = title?.trim().toLowerCase() ?? '';
  return normalizedTitle == 'list_bash' ||
      normalizedTitle == 'list_powershell' ||
      normalizedTitle == 'listing shell sessions' ||
      normalizedTitle == 'listing powershell sessions';
}

List<String> _extractListedExitedShellIds(Iterable<String> texts) {
  final ids = <String>{};
  for (final text in texts) {
    if (text.isEmpty) continue;
    for (final match in _copilotListExitedShellPattern.allMatches(text)) {
      final candidate = match.group(1)?.trim();
      if (candidate != null && candidate.isNotEmpty) {
        ids.add(candidate);
      }
    }
  }
  return ids.isEmpty ? const <String>[] : List.unmodifiable(ids);
}

List<String> _mergeUniqueUnboundedIds(
  List<String> existing,
  List<String> added,
) {
  if (added.isEmpty) return existing;
  if (existing.isEmpty) return added;
  final merged = <String>{...existing, ...added};
  return merged.length == existing.length
      ? existing
      : List<String>.unmodifiable(merged);
}

AcpJsonMap? _slimInput(Object? rawInput) {
  final input = AcpJson.object(rawInput);
  if (input == null) return null;
  final slim = <String, Object?>{
    for (final key in _inputKeys) key: ?_slimValue(input[key]),
  };
  if (input['tasks'] case final List<Object?> tasks when tasks.isNotEmpty) {
    slim['tasksCount'] = tasks.length;
  }
  if (input['text'] case final String text
      when text.trimLeft().toLowerCase().startsWith('[done]')) {
    slim['postDone'] = true;
  }
  return slim;
}

String? _pathBasename(String? path) {
  final trimmed = _nonBlank(path);
  if (trimmed == null) return null;
  final slash = trimmed.lastIndexOf('/');
  final backslash = trimmed.lastIndexOf(r'\');
  final cut = slash > backslash ? slash : backslash;
  final name = cut >= 0 ? trimmed.substring(cut + 1) : trimmed;
  return _nonBlank(name);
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

String _tail(String text) => text.length <= _maxTailTextChars
    ? text
    : text.substring(text.length - _maxTailTextChars);

String _joinedContentText(List<AcpToolContent> content) => [
  for (final item in content)
    if (item case AcpToolContentBlock(content: AcpTextContent(:final text)))
      text,
].join('\n');

String _joinedRawOutputText(Object? rawOutput) {
  if (rawOutput is String) return rawOutput;
  if (rawOutput is List<Object?>) {
    return [
      for (final item in rawOutput)
        if (item case {'type': 'text', 'text': final String text}) text,
    ].join('\n');
  }
  final map = AcpJson.object(rawOutput);
  if (map == null) return '';
  return AcpJson.string(map, 'content') ??
      AcpJson.string(map, 'detailedContent') ??
      '';
}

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
  final unit = match.group(2)!.toLowerCase();
  if (unit == 'ms') return Duration(milliseconds: value);
  if (unit.startsWith('s')) return Duration(seconds: value);
  if (unit.startsWith('m')) return Duration(minutes: value);
  return Duration(hours: value);
}

DateTime? _epochDateTime(Object? value) {
  final ms = _integer(value);
  if (ms == null || ms <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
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

String? _boundedField(String? value) {
  final trimmed = _nonBlank(value);
  if (trimmed == null) return null;
  return trimmed.length > 512 ? '${trimmed.substring(0, 511)}…' : trimmed;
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
