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
    this.aliases = const <String>[],
  }) : problem = null;

  /// An agent that is installed but cannot be started; [problem] says why,
  /// for the agent that asks for it.
  const AcpHandoffAgent.unavailable({
    required this.id,
    required this.providerId,
    required this.label,
    required String this.problem,
    this.aliases = const <String>[],
  }) : command = null;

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

  /// Why it cannot be started, or `null` when it can.
  final String? problem;

  /// The wire form.
  AcpJsonMap toJson() => <String, Object?>{
    'id': id,
    'label': label,
    if (aliases.isNotEmpty) 'aliases': aliases,
    'providerId': providerId,
    'command': ?command,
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

  /// The wire form. [initialize] holds the params of the ACP `initialize`
  /// request the bridge sends an agent it starts.
  AcpJsonMap toJson({required AcpJsonMap initialize}) => <String, Object?>{
    'enabled': enabled,
    'autoApprove': autoApprove,
    'initialize': initialize,
    'agents': [for (final agent in agents) agent.toJson()],
  };
}

/// Says how a host's agents are started, for the bridges that hand tasks to
/// them. The session manager asks it for every session that offers handoff.
abstract interface class AcpHandoffHost {
  /// Whether a session set up now gets the handoff tools.
  bool get offersHandoff;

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

const _anyAgentByline = '$kAcpHandoffMessageHeader\n\nNow answering: ';

/// Reads [text] as the line MonkeyMux writes into an any-agent chat when
/// another agent or model starts answering, and returns who answers, such
/// as `Codex · GPT-6`. Returns `null` for any other text.
///
/// The line arrives as an agent message of its own, so that it stays in
/// place in the agents' history and reads sensibly in other clients.
String? acpAnyAgentByline(String text) {
  if (!text.startsWith(_anyAgentByline)) return null;
  final who = text.substring(_anyAgentByline.length).trim();
  return who.isEmpty || who.contains('\n') ? null : who;
}

final _handoffFinished = RegExp(
  r'^(.+?) finished handed-off task t\d+ \("(.*?)"\)\. Its final message:\n\n',
);
final _handoffEnded = RegExp(
  r'^Handed-off task t\d+ \("(.*?)"\) with (.+?) (was stopped|did not finish)\. ',
);

/// Reads [text] as a message from MonkeyMux about handed-off tasks, or
/// returns `null` when the user wrote it.
AcpHandoffMessage? acpHandoffMessage(String text) {
  if (!text.startsWith(kAcpHandoffMessageHeader)) return null;
  var body = text.substring(kAcpHandoffMessageHeader.length).trim();
  // The closing line tells the agent how to answer; it says nothing to the
  // reader.
  final hint = body.lastIndexOf('\n\n(Reply to a task with task_send');
  if (hint >= 0 && body.endsWith(')')) body = body.substring(0, hint).trim();
  String title(String quoted) => quoted.replaceAll(r'\"', '"');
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
