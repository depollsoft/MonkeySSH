import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_permission_policy.dart';
import 'acp_provider.dart';
import 'acp_timeline.dart';
import 'acp_updates.dart';

/// Capability a MonkeyMux ACP bridge advertises in its hello when it can
/// carry out agent handoffs.
const kAcpAgentHandoffCapability = 'agent_handoff';

/// Client message telling the bridge how each agent is started.
const kAcpHandoffConfigureMethod = 'monkeyssh/handoff/configure';

/// Bridge notification that the bridge itself sent a session a prompt.
const kAcpHostPromptMethod = 'monkeyssh/host/prompt';

/// Command of the `mcpServers` entry the bridge replaces with its handoff
/// MCP server. It never reaches the agent.
const kAcpHandoffMarkerCommand = 'monkeymux:agent-handoff';

/// Name the agent sees the handoff MCP server under.
const kAcpHandoffServerName = 'monkeyssh';

/// The `mcpServers` entry that asks the bridge for the handoff tools, tagged
/// with [scope] so the bridge can tell which session a call came from.
AcpJsonMap acpHandoffMcpServerEntry(String scope) => <String, Object?>{
  'name': kAcpHandoffServerName,
  'command': kAcpHandoffMarkerCommand,
  'args': <String>[scope],
  'env': const <Object?>[],
};

/// One agent a task can be handed to, and how the bridge starts it.
@immutable
final class AcpHandoffAgent {
  /// An agent the bridge can start with [command].
  const AcpHandoffAgent({
    required this.id,
    required this.providerId,
    required this.label,
    required String this.command,
    this.safeCommand,
    this.launchCommand,
    this.aliases = const <String>[],
    this.commandIsSafe = false,
  }) : problem = null,
       transientFailure = false;

  /// An agent that is installed but cannot be started; [problem] says why,
  /// for the agent that asks for it.
  const AcpHandoffAgent.unavailable({
    required this.id,
    required this.providerId,
    required this.label,
    required String this.problem,
    this.aliases = const <String>[],
    this.transientFailure = false,
  }) : command = null,
       safeCommand = null,
       launchCommand = null,
       commandIsSafe = true;

  /// Short id an agent names it by, for example `codex`.
  final String id;

  /// ACP provider that runs it.
  final String providerId;

  /// Name shown to the user and to agents.
  final String label;

  /// Other names an agent may use for it, such as its command name.
  final List<String> aliases;

  /// The remote shell command that starts its ACP process.
  final String? command;

  /// Optional non-YOLO command used when a delegated task or live probe opts
  /// out of auto-approval while the parent chat runs in YOLO mode.
  final String? safeCommand;

  /// Client-side launch override matching [command], used when switching a chat
  /// directly to this agent's native session. Omitted from wire JSON.
  final AcpLaunchCommand? launchCommand;

  /// Why it cannot be started, or `null` when it can.
  final String? problem;

  /// Whether [problem] came from a transient probe error rather than a
  /// confirmed missing installation, so callers avoid caching it.
  final bool transientFailure;

  /// Whether [command] itself was built without permissive YOLO flags.
  final bool commandIsSafe;

  /// Returns an Ask-mode copy of this agent using [safeCommand] when present
  /// or [command] when [commandIsSafe] is true, or `null` when no safe command
  /// is known.
  AcpHandoffAgent? toSafeAgent() {
    if (command == null) return this;
    if (safeCommand case final safe?) {
      return AcpHandoffAgent(
        id: id,
        providerId: providerId,
        label: label,
        aliases: aliases,
        command: safe,
        commandIsSafe: true,
      );
    }
    return commandIsSafe ? this : null;
  }

  /// The wire form.
  AcpJsonMap toJson() => <String, Object?>{
    'id': id,
    'label': label,
    if (aliases.isNotEmpty) 'aliases': aliases,
    'providerId': providerId,
    'command': ?command,
    'safeCommand': ?safeCommand,
    'problem': ?problem,
  };
}

/// What a client tells a bridge so it can carry out handoffs on its own.
@immutable
final class AcpHandoffConfig {
  /// Creates a configuration.
  const AcpHandoffConfig({
    required this.enabled,
    this.autoApprove = false,
    AcpPermissionPolicy? permissionPolicy,
    this.agents = const <AcpHandoffAgent>[],
    this.discoveryFailed = false,
  }) : permissionPolicy =
           permissionPolicy ??
           (autoApprove ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask);

  /// Handoff turned off: the agent's tools answer that it is.
  static const disabled = AcpHandoffConfig(enabled: false);

  /// Whether the tools carry out calls.
  final bool enabled;

  /// Whether the calling chat approves permission requests on its own. A
  /// handed-off chat gets the same and never more.
  final bool autoApprove;

  /// Effective permission policy of the calling chat (`ask`,
  /// `autoAcceptEdits`, or `yolo`).
  final AcpPermissionPolicy permissionPolicy;

  /// The agents a task can go to.
  final List<AcpHandoffAgent> agents;

  /// Whether discovering the host's installed agents failed transiently.
  ///
  /// When `true`, [agents] is empty because the host could not be probed, not
  /// because zero agents are installed. Callers should avoid overwriting a
  /// previously discovered agent list with an empty set, and should retry.
  final bool discoveryFailed;

  /// The wire form. [initialize] holds the params of the ACP `initialize`
  /// request the bridge sends an agent it starts. When [sessionId] is set,
  /// the bridge applies this policy and agent list to that session alone so
  /// forks sharing a bridge keep independent permission settings.
  AcpJsonMap toJson({required AcpJsonMap initialize, String? sessionId}) =>
      <String, Object?>{
        'enabled': enabled,
        'autoApprove': autoApprove,
        'permissionPolicy': permissionPolicy.name,
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        'initialize': initialize,
        'agents': [for (final agent in agents) agent.toJson()],
      };
}

/// Says how a host's agents are started, for the bridges that hand tasks to
/// them. The session manager asks it for every session that offers handoff.
abstract interface class AcpHandoffHost {
  /// Whether a session set up now on [hostId] gets the handoff tools.
  FutureOr<bool> offersHandoffForHost(int hostId);

  /// The configuration for a chat on [hostId] that approves permission
  /// requests on its own exactly when [autoApprove] is set (with optional
  /// granular [permissionPolicy]). Must not throw.
  Future<AcpHandoffConfig> configFor(
    int hostId, {
    required bool autoApprove,
    AcpPermissionPolicy? permissionPolicy,
  });
}

/// A prompt the bridge sent a session itself: a handed-off task, a reply to
/// one, or a task's result going back to the agent that handed it off.
@immutable
final class AcpHostPrompt {
  /// Creates a prompt.
  const AcpHostPrompt({
    required this.sessionId,
    required this.text,
    this.requestId,
  });

  /// Session the prompt went to.
  final String sessionId;

  /// What the agent was sent.
  final String text;

  /// JSON-RPC ID of the request that carried the prompt, which a later
  /// `AcpPeerPromptWithdrawn` names. Not sent by an older helper.
  final Object? requestId;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpHostPrompt? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    final blocks = json['prompt'];
    if (sessionId is! String || sessionId.isEmpty || blocks is! List) {
      return null;
    }
    final text = [
      for (final block in blocks)
        if (AcpJson.object(block) case {'type': 'text', 'text': final String t})
          t,
    ].join('\n\n');
    if (text.isEmpty) return null;
    final requestId = json['requestId'];
    return AcpHostPrompt(
      sessionId: sessionId,
      text: text,
      requestId: requestId is String || requestId is int ? requestId : null,
    );
  }
}

/// First line of every message MonkeyMux writes to an agent about the tasks
/// it handed off. The agent's history keeps the message as a user message,
/// so the chat recognises it by this line wherever it comes from.
const kAcpHandoffMessageHeader =
    '[MonkeySSH: this message is from MonkeySSH, not the user.]';

/// A message MonkeyMux wrote to an agent about tasks it handed off: who is
/// reporting ([label]), the task's name ([detail]) and what they said.
typedef AcpHandoffMessage = ({String label, String? detail, String body});

/// Opening prefix of a handoff context note MonkeySSH prepends to the first
/// prompt sent after switching a native chat to another agent.
const kAcpHandoffContextHeaderPrefix = '[MonkeySSH: handoff context from ';

const _kAcpHandoffContextHeaderMid =
    '. This note is from MonkeySSH, not the user. '
    'Below is what happened in the previous chat, oldest first: what was said, '
    'commands run, and files changed. Those changes are already on disk in the '
    'working directory. It is context, not a new request. Do not answer this '
    "note: answer the user's message that follows it.]";

/// Closing line terminating a MonkeySSH handoff context note.
const kAcpHandoffContextFooter =
    "[End of handoff context. The user's message follows.]";

/// Default byte budget for carried handoff context.
const kAcpHandoffContextBudgetBytes = 64 * 1024;

/// Maximum bytes kept from one command's output in a handoff context note.
const kAcpHandoffToolOutputBytes = 4 * 1024;

/// Slash commands that start a fresh conversation and therefore discard any
/// pending handoff context.
const kAcpHandoffFreshSlashCommands = <String>{'clear', 'new', 'reset'};

final _leadingSlashCommandPattern = RegExp(r'^\s*/([^\s/]+)(?:\s|$)');

/// Whether the user starts a new conversation with [prompt], so that nothing
/// from before it may be handed over.
bool acpStartsOver(List<AcpContentBlock> prompt) =>
    kAcpHandoffFreshSlashCommands.contains(acpLeadingSlashCommand(prompt));

/// Returns the lowercased leading slash command name in [content], or `null`
/// when [content] does not open with a slash command.
String? acpLeadingSlashCommand(List<AcpContentBlock> content) {
  for (final block in content) {
    if (block is AcpTextContent) {
      final match = _leadingSlashCommandPattern.firstMatch(block.text);
      return match?[1]?.toLowerCase();
    }
  }
  return null;
}

/// Conversation context queued to accompany the first prompt sent after
/// switching a native chat directly to another agent.
@immutable
final class AcpPendingHandoffContext {
  /// Creates pending handoff context.
  const AcpPendingHandoffContext({
    required this.sourceAgentLabel,
    required this.note,
    this.sourceModelLabel,
  });

  /// Human-readable label of the agent handed off from.
  final String sourceAgentLabel;

  /// Optional model label active in the previous chat.
  final String? sourceModelLabel;

  /// Formatted handoff note prepended to the first prompt sent to the new
  /// agent.
  final String note;

  /// Compact display label naming the source agent and optional model.
  String get sourceDisplayLabel {
    final agent = sourceAgentLabel.trim();
    final model = sourceModelLabel?.trim();
    if (model == null ||
        model.isEmpty ||
        model.toLowerCase() == agent.toLowerCase()) {
      return agent.isEmpty ? 'another agent' : agent;
    }
    return agent.isEmpty ? model : '$agent · $model';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpPendingHandoffContext &&
          sourceAgentLabel == other.sourceAgentLabel &&
          sourceModelLabel == other.sourceModelLabel &&
          note == other.note;

  @override
  int get hashCode => Object.hash(sourceAgentLabel, sourceModelLabel, note);

  @override
  String toString() => 'AcpPendingHandoffContext(source: $sourceAgentLabel)';
}

/// Result of stripping a MonkeySSH handoff context prefix from a user prompt.
@immutable
final class AcpParsedHandoffPrompt {
  /// Creates a parsed handoff prompt.
  const AcpParsedHandoffPrompt({
    required this.sourceLabel,
    required this.contextBody,
    required this.userBlocks,
  });

  /// Source agent (and optional model) label recorded in the handoff header.
  final String sourceLabel;

  /// Carried conversation summary shown when the user expands the status row.
  final String contextBody;

  /// Remaining user-authored prompt blocks after the handoff context prefix.
  final List<AcpContentBlock> userBlocks;
}

/// Extracts a MonkeySSH handoff context prefix from [content], or returns
/// `null` when [content] is an ordinary user message.
///
/// Handles both a dedicated leading [AcpTextContent] block and a single merged
/// text block produced by agents that concatenate prompt blocks on replay.
AcpParsedHandoffPrompt? parseAcpHandoffContextBlocks(
  List<AcpContentBlock> content,
) {
  if (content.isEmpty) return null;
  final first = content.first;
  if (first is! AcpTextContent) return null;
  final text = first.text;
  if (!text.startsWith(kAcpHandoffContextHeaderPrefix)) return null;
  final midIndex = text.indexOf(_kAcpHandoffContextHeaderMid);
  if (midIndex < kAcpHandoffContextHeaderPrefix.length) return null;
  final sourceLabel = text
      .substring(kAcpHandoffContextHeaderPrefix.length, midIndex)
      .trim();
  if (sourceLabel.isEmpty || sourceLabel.contains('\n')) return null;

  final bodyStart = midIndex + _kAcpHandoffContextHeaderMid.length;
  final footerIndex = text.indexOf(kAcpHandoffContextFooter, bodyStart);
  if (footerIndex < 0) return null;

  final contextBody = text.substring(bodyStart, footerIndex).trim();
  final trailingText = text
      .substring(footerIndex + kAcpHandoffContextFooter.length)
      .replaceFirst(RegExp(r'^\s+'), '');

  final userBlocks = <AcpContentBlock>[
    if (trailingText.isNotEmpty)
      AcpTextContent(
        trailingText,
        annotations: first.annotations,
        meta: first.meta,
        extensions: first.extensions,
      ),
    ...content.skip(1),
  ];

  return AcpParsedHandoffPrompt(
    sourceLabel: sourceLabel,
    contextBody: contextBody,
    userBlocks: List<AcpContentBlock>.unmodifiable(userBlocks),
  );
}

/// What one item of a handoff context note records.
enum AcpHandoffItemKind {
  /// Something the user said.
  user,

  /// Something an agent said, or a handed-off task's report.
  agent,

  /// A command an agent ran.
  command,

  /// Files an agent changed or tried to change.
  files,

  /// The agent's plan at the time of the handoff.
  plan,

  /// Earlier context that could not be split into items.
  priorContext,
}

/// One message, command, file change or plan in a handoff context note.
@immutable
final class AcpHandoffItem {
  /// Creates a handoff item.
  const AcpHandoffItem({
    required this.kind,
    required this.who,
    required this.body,
  });

  /// What the item records.
  final AcpHandoffItemKind kind;

  /// Who said or did it, as written in the note.
  final String who;

  /// The item's text.
  final String body;

  static final _commandPattern = RegExp(
    r'^Command: (.*?)\nStatus: ([^\n]*)(?:\nExit code: (-?\d+|not reported))?(?:\n(.*))?$',
    dotAll: true,
  );
  static final _filesPattern = RegExp(
    r'^(?:Status: ([^\n]*)\n)?(.*)$',
    dotAll: true,
  );

  /// The command [body] describes, or null for other kinds and for a body
  /// clipped too short to read.
  ({String command, String status, int? exitCode, String output})? get command {
    if (kind != AcpHandoffItemKind.command) return null;
    final match = _commandPattern.firstMatch(body);
    if (match == null) return null;
    return (
      command: _unescapeLines(match[1]!, _escapedStatusPattern),
      status: match[2]!,
      exitCode: int.tryParse(match[3] ?? ''),
      output: match[4] ?? '',
    );
  }

  /// The changed files [body] names, or null for other kinds. A change the
  /// note gives no status for was completed.
  ({String target, String status})? get files {
    if (kind != AcpHandoffItemKind.files) return null;
    final match = _filesPattern.firstMatch(body)!;
    return (
      target: match[2]!,
      status: match[1] ?? AcpToolStatus.completed.value,
    );
  }
}

final _escapedItemHeaderPattern = RegExp(
  r'^(\\*)(#\d+ · [^\n]+:)$',
  multiLine: true,
);

final _escapedStatusPattern = RegExp(r'^(\\*)(Status: )', multiLine: true);

/// Marks lines of [text] that [pattern] finds reading like the note's own
/// format, such as a quoted note, so they are not taken for it later.
String _escapeLines(String text, RegExp pattern) =>
    text.replaceAllMapped(pattern, (match) => '\\${match[0]}');

String _unescapeLines(String text, RegExp pattern) => text.replaceAllMapped(
  pattern,
  (match) => match[1]!.isEmpty ? match[0]! : match[0]!.substring(1),
);

String _sanitizeHandoffBody(String text) => text
    .replaceAll(kAcpHandoffContextFooter, '[End of prior handoff context.]')
    .replaceAll(kAcpHandoffContextHeaderPrefix, '[Prior handoff context from ');

String _clipUtf8Bytes(String text, int maxBytes) {
  final bytes = utf8.encode(text);
  if (bytes.length <= maxBytes) return text;
  String notice(int chars) => '\n[... $chars characters left out ...]\n';
  final room = math.max(0, maxBytes - utf8.encode(notice(text.length)).length);
  final headBytes = (room * 2) ~/ 3;
  final tailBytes = room ~/ 3;

  var headEnd = 0;
  var acc = 0;
  for (final rune in text.runes) {
    final len = utf8.encode(String.fromCharCode(rune)).length;
    if (acc + len > headBytes) break;
    acc += len;
    headEnd += rune > 0xFFFF ? 2 : 1;
  }

  final runes = text.runes.toList(growable: false);
  var tailRuneStart = runes.length;
  var tailAcc = 0;
  for (var i = runes.length - 1; i >= 0; i--) {
    final len = utf8.encode(String.fromCharCode(runes[i])).length;
    if (tailAcc + len > tailBytes) break;
    tailAcc += len;
    tailRuneStart = i;
  }
  var tailStart = text.length;
  for (var i = runes.length - 1; i >= tailRuneStart; i--) {
    tailStart -= runes[i] > 0xFFFF ? 2 : 1;
  }
  if (tailStart <= headEnd) return text;
  final omittedChars = text.substring(headEnd, tailStart).runes.length;
  return '${text.substring(0, headEnd)}'
      '${notice(omittedChars)}'
      '${text.substring(tailStart)}';
}

String _handoffBlocksToText(List<AcpContentBlock> blocks) {
  final parts = <String>[];
  for (final block in blocks) {
    switch (block) {
      case AcpTextContent(:final text):
        final trimmed = text.trim();
        if (trimmed.isNotEmpty) parts.add(trimmed);
      case AcpImageContent():
        parts.add('[an image]');
      case AcpAudioContent():
        parts.add('[an audio clip]');
      case AcpResourceLinkContent(:final uri, :final name):
        final target = uri.trim().isNotEmpty ? uri.trim() : name.trim();
        if (target.isNotEmpty) parts.add('[file: $target]');
      case AcpResourceContent(:final resource):
        if (resource is AcpTextResource && resource.text.trim().isNotEmpty) {
          parts.add('[file: ${resource.uri}]\n${resource.text.trim()}');
        } else if (resource.uri.trim().isNotEmpty) {
          parts.add('[file: ${resource.uri.trim()}]');
        }
      case AcpUnknownContent():
        break;
    }
  }
  return parts.join('\n\n').trim();
}

String _toolCommandTitle(AcpToolCallEntry entry) {
  final rawInput = entry.rawInput;
  if (rawInput is Map) {
    final cmd = rawInput['command'];
    if (cmd is String && cmd.trim().isNotEmpty) return cmd.trim();
    if (cmd is List) {
      final joined = cmd
          .whereType<String>()
          .where((part) => part.isNotEmpty)
          .join(' ')
          .trim();
      if (joined.isNotEmpty) return joined;
    }
  }
  final title = entry.title?.trim();
  if (title != null && title.isNotEmpty) return title;
  final name = entry.name?.trim();
  if (name != null && name.isNotEmpty) return name;
  return '(not reported)';
}

String _toolCommandOutput(AcpToolCallEntry entry) {
  final parts = <String>[];
  for (final item in entry.content) {
    if (item case AcpToolContentBlock(:final content)) {
      final text = _handoffBlocksToText(<AcpContentBlock>[content]);
      if (text.isNotEmpty) parts.add(text);
    }
  }
  if (parts.isNotEmpty) return parts.join('\n');
  final streamed = entry.streamedTerminalOutput?.trim();
  if (streamed != null && streamed.isNotEmpty) return streamed;
  final rawOutput = entry.rawOutput;
  if (rawOutput is Map) {
    final stdout =
        (rawOutput['stdout'] ??
                rawOutput['output'] ??
                rawOutput['formatted_output'])
            ?.toString()
            .trim();
    final stderr = rawOutput['stderr']?.toString().trim();
    final combined = <String>[
      if (stdout != null && stdout.isNotEmpty) stdout,
      if (stderr != null && stderr.isNotEmpty) stderr,
    ].join('\n').trim();
    if (combined.isNotEmpty) return combined;
  } else if (rawOutput is String && rawOutput.trim().isNotEmpty) {
    return rawOutput.trim();
  }
  return '';
}

int? _toolCommandExitCode(AcpToolCallEntry entry) {
  if (entry.streamedTerminalExitCode != null) {
    return entry.streamedTerminalExitCode;
  }
  final rawOutput = entry.rawOutput;
  if (rawOutput is Map) {
    final code = rawOutput['exit_code'] ?? rawOutput['exitCode'];
    if (code is int) return code;
  }
  return null;
}

final _handoffOmittedLinePattern = RegExp(
  r'^\[(Left out \d+ of \d+ items to fit)\.\]\s*',
);
// A label may itself hold a colon, as in the model name `llama3:8b`.
final _handoffItemHeaderPattern = RegExp(r'(?:^|\n\n)#\d+ · ([^\n]+):\n');

/// Stands where messages are missing that could not be read.
const _missingMessages = AcpHandoffItem(
  kind: AcpHandoffItemKind.priorContext,
  who: 'Missing messages',
  body: 'The chat has more messages here. They are not in this note.',
);

/// Whether [item] is [_missingMessages], also one from an earlier note.
bool _saysMissing(AcpHandoffItem item) => item.who == _missingMessages.who;

AcpHandoffItemKind _handoffItemKindForWho(String who) {
  if (who == 'User') return AcpHandoffItemKind.user;
  if (who.endsWith(' ran a command')) return AcpHandoffItemKind.command;
  if (who.endsWith(' changed files') ||
      who.endsWith(' attempted file changes')) {
    return AcpHandoffItemKind.files;
  }
  if (who.endsWith("'s plan")) return AcpHandoffItemKind.plan;
  if (who == _missingMessages.who) return AcpHandoffItemKind.priorContext;
  return AcpHandoffItemKind.agent;
}

/// Reads the conversation recorded in a delivered or pending handoff note,
/// oldest first, with the note's own remark about items it left out.
({List<AcpHandoffItem> items, String? omitted}) acpHandoffTranscript(
  AcpParsedHandoffPrompt handoff,
) => (
  items: _flattenPriorHandoffItems(
    handoff.contextBody,
    fallbackSourceLabel: handoff.sourceLabel,
  ),
  omitted: _handoffOmittedLinePattern.firstMatch(
    handoff.contextBody.trim(),
  )?[1],
);

/// Flattens a prior MonkeySSH handoff context body into individual budgeted
/// items so multi-hop switches drop only the oldest middle entries instead of
/// an entire earlier conversation at once.
List<AcpHandoffItem> _flattenPriorHandoffItems(
  String contextBody, {
  required String fallbackSourceLabel,
}) {
  var body = contextBody.trim();
  if (body.isEmpty) return const <AcpHandoffItem>[];
  body = body.replaceFirst(_handoffOmittedLinePattern, '').trim();
  if (body.isEmpty) return const <AcpHandoffItem>[];

  final matches = _handoffItemHeaderPattern.allMatches(body).toList();
  if (matches.isEmpty || matches.first.start != 0) {
    return <AcpHandoffItem>[
      AcpHandoffItem(
        kind: AcpHandoffItemKind.priorContext,
        who: 'Earlier context (from $fallbackSourceLabel)',
        body: _sanitizeHandoffBody(body),
      ),
    ];
  }

  final parsed = <AcpHandoffItem>[];
  for (var i = 0; i < matches.length; i++) {
    final match = matches[i];
    final who = match.group(1)!.trim();
    final contentEnd = i + 1 < matches.length
        ? matches[i + 1].start
        : body.length;
    final itemBody = body.substring(match.end, contentEnd).trim();
    if (who.isEmpty || itemBody.isEmpty) continue;
    parsed.add(
      AcpHandoffItem(
        kind: _handoffItemKindForWho(who),
        who: who,
        body: _sanitizeHandoffBody(
          _unescapeLines(itemBody, _escapedItemHeaderPattern),
        ),
      ),
    );
  }
  if (parsed.isEmpty) {
    return <AcpHandoffItem>[
      AcpHandoffItem(
        kind: AcpHandoffItemKind.priorContext,
        who: 'Earlier context (from $fallbackSourceLabel)',
        body: _sanitizeHandoffBody(body),
      ),
    ];
  }
  return parsed;
}

/// Builds a budgeted [AcpPendingHandoffContext] summarizing [timeline] so a
/// newly started agent can continue the conversation on the user's next turn.
///
/// Entries at or before [resetAfterOrder] (and any entries up through a fresh
/// conversation slash command such as `/clear`, `/new`, or `/reset`) are
/// skipped so cleared context is never resurrected. Returns [previousHandoff]
/// unchanged when [timeline] has no recorded turns yet (and was not reset), or
/// `null` when there is no conversation context to carry over.
///
/// When [timeline] lacks messages before the entry with the order
/// [missingBefore], the note says so in that place.
AcpPendingHandoffContext? buildAcpHandoffContext({
  required AcpTimeline timeline,
  required String sourceAgentLabel,
  String? sourceModelLabel,
  List<AcpPlanEntry> plan = const <AcpPlanEntry>[],
  AcpPendingHandoffContext? previousHandoff,
  int? resetAfterOrder,
  int? missingBefore,
  int budgetBytes = kAcpHandoffContextBudgetBytes,
}) {
  final cleanAgent = sourceAgentLabel.trim().isEmpty
      ? 'another agent'
      : sourceAgentLabel.trim();
  final cleanModel = sourceModelLabel?.trim();
  final sourceDisplay =
      cleanModel != null &&
          cleanModel.isNotEmpty &&
          cleanModel.toLowerCase() != cleanAgent.toLowerCase()
      ? '$cleanAgent · $cleanModel'
      : cleanAgent;

  final items = <AcpHandoffItem>[];
  var sawDeliveredHandoff = false;
  var sawReset = resetAfterOrder != null;
  var awaitingPostResetTurn = false;
  var toldMissing = missingBefore == null;

  for (final entry in timeline.entries) {
    if (resetAfterOrder != null && entry.order <= resetAfterOrder) continue;
    if (toldMissing case false when entry.order >= missingBefore!) {
      toldMissing = true;
      items.add(_missingMessages);
    }
    if (entry is AcpMessageEntry) {
      if (entry.queued || entry.parentToolCallId != null) continue;
      switch (entry.role) {
        case AcpMessageRole.user:
          final parsedHandoff = parseAcpHandoffContextBlocks(entry.content);
          if (acpStartsOver(parsedHandoff?.userBlocks ?? entry.content)) {
            items.clear();
            sawDeliveredHandoff = false;
            sawReset = true;
            awaitingPostResetTurn = true;
            continue;
          }
          awaitingPostResetTurn = false;
          if (parsedHandoff != null) {
            sawDeliveredHandoff = true;
            if (parsedHandoff.contextBody.isNotEmpty) {
              items.addAll(
                _flattenPriorHandoffItems(
                  parsedHandoff.contextBody,
                  fallbackSourceLabel: parsedHandoff.sourceLabel,
                ),
              );
            }
            final userText = _handoffBlocksToText(parsedHandoff.userBlocks);
            if (userText.isNotEmpty) {
              items.add(
                AcpHandoffItem(
                  kind: AcpHandoffItemKind.user,
                  who: 'User',
                  body: _sanitizeHandoffBody(userText),
                ),
              );
            }
            continue;
          }
          final rawText = _handoffBlocksToText(entry.content);
          if (rawText.isEmpty) continue;
          if (acpHandoffMessage(rawText) case final report?) {
            final reportBody = report.detail == null
                ? report.body
                : '${report.detail}\n${report.body}';
            if (reportBody.trim().isNotEmpty) {
              items.add(
                AcpHandoffItem(
                  kind: AcpHandoffItemKind.agent,
                  who: report.label,
                  body: _sanitizeHandoffBody(reportBody.trim()),
                ),
              );
            }
            continue;
          }
          items.add(
            AcpHandoffItem(
              kind: AcpHandoffItemKind.user,
              who: 'User',
              body: _sanitizeHandoffBody(rawText),
            ),
          );
        case AcpMessageRole.agent:
          if (awaitingPostResetTurn) continue;
          final visible = [
            for (final block in entry.content)
              if (block.annotations?.audience == null ||
                  block.annotations!.audience.isEmpty ||
                  block.annotations!.audience.contains('user'))
                block,
          ];
          final text = _handoffBlocksToText(visible);
          if (text.isEmpty) continue;
          items.add(
            AcpHandoffItem(
              kind: AcpHandoffItemKind.agent,
              who: sourceDisplay,
              body: _sanitizeHandoffBody(text),
            ),
          );
        case AcpMessageRole.thought:
          continue;
      }
    } else if (entry is AcpToolCallEntry) {
      if (entry.parentToolCallId != null || awaitingPostResetTurn) continue;
      switch (entry.toolKind) {
        case AcpToolKind.execute:
          final lines = <String>[
            'Command: ${_escapeLines(_toolCommandTitle(entry), _escapedStatusPattern)}',
            'Status: ${entry.status?.value ?? 'unknown'}',
          ];
          if (_toolCommandExitCode(entry) case final code?) {
            lines.add('Exit code: $code');
          }
          final output = _toolCommandOutput(entry);
          // Keep output that opens like the line above from reading as it.
          if (lines.length == 2 && output.startsWith('Exit code: ')) {
            lines.add('Exit code: not reported');
          }
          if (output.isNotEmpty) {
            lines.add(_clipUtf8Bytes(output, kAcpHandoffToolOutputBytes));
          }
          items.add(
            AcpHandoffItem(
              kind: AcpHandoffItemKind.command,
              who: '$sourceDisplay ran a command',
              body: _sanitizeHandoffBody(lines.join('\n')),
            ),
          );
        case AcpToolKind.edit || AcpToolKind.delete || AcpToolKind.move:
          final paths = <String>{
            for (final location in entry.locations)
              if (location.path.trim().isNotEmpty) location.path.trim(),
            for (final item in entry.content)
              if (item is AcpToolDiff && item.path.trim().isNotEmpty)
                item.path.trim(),
          };
          final target = paths.isNotEmpty
              ? paths.join(', ')
              : (entry.title?.trim() ?? '');
          if (target.isNotEmpty) {
            final confirmed = entry.status == AcpToolStatus.completed;
            final body = confirmed
                ? target
                : 'Status: ${entry.status?.value ?? 'unknown'}\n$target';
            items.add(
              AcpHandoffItem(
                kind: AcpHandoffItemKind.files,
                who: confirmed
                    ? '$sourceDisplay changed files'
                    : '$sourceDisplay attempted file changes',
                body: _sanitizeHandoffBody(body),
              ),
            );
          }
        case _:
          continue;
      }
    }
  }

  if (items.every(_saysMissing)) items.clear();

  if (plan.isNotEmpty && (!sawReset || items.isNotEmpty)) {
    final planLines = [
      for (final entry in plan)
        '- [${entry.status.value}] ${entry.content.trim()}',
    ].join('\n').trim();
    if (planLines.isNotEmpty) {
      items.add(
        AcpHandoffItem(
          kind: AcpHandoffItemKind.plan,
          who: "$sourceDisplay's plan",
          body: _sanitizeHandoffBody(planLines),
        ),
      );
    }
  }

  if (previousHandoff != null && !sawReset && !sawDeliveredHandoff) {
    if (items.isEmpty) return previousHandoff;
    final parsedPending = parseAcpHandoffContextBlocks([
      AcpTextContent(previousHandoff.note),
    ]);
    final priorItems = parsedPending != null
        ? _flattenPriorHandoffItems(
            parsedPending.contextBody,
            fallbackSourceLabel: parsedPending.sourceLabel,
          )
        : <AcpHandoffItem>[
            AcpHandoffItem(
              kind: AcpHandoffItemKind.priorContext,
              who:
                  'Earlier context (from ${previousHandoff.sourceDisplayLabel})',
              body: _sanitizeHandoffBody(previousHandoff.note),
            ),
          ];
    items.insertAll(0, priorItems);
  }

  if (items.isEmpty) return null;

  final opening =
      '$kAcpHandoffContextHeaderPrefix$sourceDisplay$_kAcpHandoffContextHeaderMid';
  const closing = '\n\n$kAcpHandoffContextFooter';

  final formatted = <String>[
    for (var i = 0; i < items.length; i++)
      '#${i + 1} · ${items[i].who}:\n${_escapeLines(items[i].body, _escapedItemHeaderPattern)}',
  ];
  final formattedBytes = <int>[
    for (final entry in formatted) utf8.encode(entry).length,
  ];

  // Reserve room for the omitted-items line at its maximum length.
  final omittedReserve = utf8
      .encode('\n\n[Left out ${items.length} of ${items.length} items to fit.]')
      .length;
  final fixedBytes =
      utf8.encode(opening).length +
      utf8.encode(closing).length +
      omittedReserve;
  if (fixedBytes >= budgetBytes) return null;

  var remaining = budgetBytes - fixedBytes;
  final chosen = List<bool>.filled(items.length, false);
  void take(int index) {
    if (index < 0 || index >= items.length || chosen[index]) return;
    final cost = formattedBytes[index] + 2;
    if (cost > remaining) return;
    chosen[index] = true;
    remaining -= cost;
  }

  int lastOf(AcpHandoffItemKind kind) {
    for (var i = items.length - 1; i >= 0; i--) {
      if (items[i].kind == kind) return i;
    }
    return -1;
  }

  // Prioritize the word of missing messages, the latest user message, latest
  // agent answer, first user message, then the newest of everything else.
  for (final (index, item) in items.indexed) {
    if (_saysMissing(item)) take(index);
  }
  take(lastOf(AcpHandoffItemKind.user));
  take(lastOf(AcpHandoffItemKind.agent));
  take(items.indexWhere((item) => item.kind == AcpHandoffItemKind.user));
  for (var i = items.length - 1; i >= 0; i--) {
    take(i);
  }

  // If even the newest single item exceeded the budget, clip it so we still
  // carry meaningful context rather than dropping everything.
  if (!items.indexed.any((item) => chosen[item.$1] && !_saysMissing(item.$2))) {
    final fallbackIndex = math.max(
      0,
      lastOf(AcpHandoffItemKind.agent) >= 0
          ? lastOf(AcpHandoffItemKind.agent)
          : items.lastIndexWhere((item) => !_saysMissing(item)),
    );
    final clipped = _clipUtf8Bytes(formatted[fallbackIndex], remaining - 2);
    if (utf8.encode(clipped).length > remaining - 2) return null;
    formatted[fallbackIndex] = clipped;
    chosen[fallbackIndex] = true;
  }

  final omittedCount = chosen.where((picked) => !picked).length;
  final buffer = StringBuffer(opening);
  if (omittedCount > 0) {
    buffer.write(
      '\n\n[Left out $omittedCount of ${items.length} items to fit.]',
    );
  }
  for (var i = 0; i < formatted.length; i++) {
    if (chosen[i]) {
      buffer
        ..write('\n\n')
        ..write(formatted[i]);
    }
  }
  buffer.write(closing);

  return AcpPendingHandoffContext(
    sourceAgentLabel: cleanAgent,
    sourceModelLabel: cleanModel,
    note: buffer.toString(),
  );
}

final _handoffFinished = RegExp(
  r'^(.+?) finished handed-off task t\d+ \("(.*?)"\)\. Its final message:\n\n',
);
final _handoffEnded = RegExp(
  r'^Handed-off task t\d+ \("(.*?)"\) with (.+?) (was stopped|did not finish)\. ',
);
final _orchestratorWatch = RegExp(
  r'^\[MonkeyMux watch (w\d+) (triggered|timed out) \| [^\]]+\](?:\n|$)',
);

/// Reads [text] as a message from MonkeyMux about handed-off tasks or window
/// watches, or returns `null` when the user wrote it.
AcpHandoffMessage? acpHandoffMessage(String text) {
  if (!text.startsWith(kAcpHandoffMessageHeader)) return null;
  var body = text.substring(kAcpHandoffMessageHeader.length).trim();
  // The closing line tells the agent how to answer; it says nothing to the
  // reader.
  final hint = body.lastIndexOf('\n\n(Reply to a task with task_send');
  if (hint >= 0 && body.endsWith(')')) body = body.substring(0, hint).trim();
  String title(String quoted) => quoted.replaceAll(r'\"', '"');
  if (_orchestratorWatch.firstMatch(body) case final match?) {
    final watchId = match[1]!;
    final outcome = match[2]!;
    return (
      label: outcome == 'timed out'
          ? 'Window watch timed out'
          : 'Window watch triggered',
      detail: watchId,
      body: body.substring(match.end).trim(),
    );
  }
  if (!body.contains('\n\n---\n\n')) {
    if (_handoffFinished.firstMatch(body) case final match?) {
      return (
        label: '${match[1]} finished',
        detail: title(match[2]!),
        body: body.substring(match.end).trim(),
      );
    }
    if (_handoffEnded.firstMatch(body) case final match?) {
      return (
        label: '${match[2]} ${match[3]}',
        detail: title(match[1]!),
        body: body.substring(match.end).trim(),
      );
    }
  }
  return (label: 'Handed-off tasks reported back', detail: null, body: body);
}
