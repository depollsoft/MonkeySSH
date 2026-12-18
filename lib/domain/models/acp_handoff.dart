import 'dart:async';

import 'package:flutter/foundation.dart';

import 'acp_json.dart';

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
    this.agents = const <AcpHandoffAgent>[],
    this.discoveryFailed = false,
  });

  /// Handoff turned off: the agent's tools answer that it is.
  static const disabled = AcpHandoffConfig(enabled: false);

  /// Whether the tools carry out calls.
  final bool enabled;

  /// Whether the calling chat approves permission requests on its own. A
  /// handed-off chat gets the same and never more.
  final bool autoApprove;

  /// The agents a task can go to.
  final List<AcpHandoffAgent> agents;

  /// Whether discovering the host's installed agents failed transiently.
  ///
  /// When `true`, [agents] is empty because the host could not be probed, not
  /// because zero agents are installed. Callers must not use this result to
  /// wipe out an any-agent router's configured agents, and should retry.
  final bool discoveryFailed;

  /// The wire form. [initialize] holds the params of the ACP `initialize`
  /// request the bridge sends an agent it starts. When [sessionId] is set,
  /// the bridge applies this policy and agent list to that session alone so
  /// forks sharing a bridge keep independent permission settings.
  AcpJsonMap toJson({required AcpJsonMap initialize, String? sessionId}) =>
      <String, Object?>{
        'enabled': enabled,
        'autoApprove': autoApprove,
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
  /// requests on its own exactly when [autoApprove] is set. Must not throw.
  Future<AcpHandoffConfig> configFor(int hostId, {required bool autoApprove});
}

/// A prompt the bridge sent a session itself: a handed-off task, a reply to
/// one, or a task's result going back to the agent that handed it off.
@immutable
final class AcpHostPrompt {
  /// Creates a prompt.
  const AcpHostPrompt({required this.sessionId, required this.text});

  /// Session the prompt went to.
  final String sessionId;

  /// What the agent was sent.
  final String text;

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
    return AcpHostPrompt(sessionId: sessionId, text: text);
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

/// Id of the model option of an any-agent chat. Its values are
/// `<agent id>/<the agent's own model id>`; an empty model id picks the
/// agent's own default.
const kAcpAnyAgentModelOptionId = 'any_agent_model';

/// The session id that asks MonkeyMux for an any-agent chat that takes over
/// the conversation [sessionId], which agent [agentId] had on its own.
/// Loading it has that agent load the conversation; the chat shows it and
/// keeps this id, and any other agent can then be picked to go on with it.
String acpAnyAgentAdoptedSessionId({
  required String agentId,
  required String sessionId,
}) => '$agentId~$sessionId';

const _anyAgentNotice = '$kAcpHandoffMessageHeader\n\n';
const _anyAgentAnswering = 'Now answering: ';
const _anyAgentNoticeStarts = ['Handed off: ', 'Model changed: '];
const _anyAgentFreshContext = 'New context';

/// Reads [text] as a line MonkeyMux writes into an any-agent chat, and
/// returns what to show for it: who answers first (`Codex · GPT-6`), who
/// took over from whom (`Handed off: Claude · Opus → Codex · GPT-6`), a
/// change of model, or the point the agents start afresh from. Returns
/// `null` for any other text.
///
/// The line arrives as an agent message of its own, so that it stays in
/// place in the stored conversation and reads sensibly in other clients.
String? acpAnyAgentNotice(String text) {
  if (!text.startsWith(_anyAgentNotice)) return null;
  final line = text.substring(_anyAgentNotice.length).trim();
  if (line.isEmpty || line.contains('\n')) return null;
  if (line == _anyAgentFreshContext) return line;
  if (line.startsWith(_anyAgentAnswering)) {
    final who = line.substring(_anyAgentAnswering.length).trim();
    return who.isEmpty ? null : who;
  }
  return _anyAgentNoticeStarts.any(line.startsWith) ? line : null;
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
