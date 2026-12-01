import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'acp_session_keys.dart';

/// Capability a MonkeyMux ACP bridge advertises in its hello when it can
/// serve the agent handoff tools.
const kAcpAgentHandoffCapability = 'agent_handoff';

/// Bridge notification carrying one handoff tool call for this client.
const kAcpHandoffCallMethod = 'monkeyssh/handoff/call';

/// Client request claiming a call; the bridge answers `{"pending": bool}`.
const kAcpHandoffAckMethod = 'monkeyssh/handoff/ack';

/// Client notification carrying a call's answer.
const kAcpHandoffResultMethod = 'monkeyssh/handoff/result';

/// Command of the `mcpServers` entry the bridge replaces with its handoff
/// MCP server. It never reaches the agent.
const kAcpHandoffMarkerCommand = 'monkeymux:agent-handoff';

/// Name the agent sees the handoff MCP server under.
const kAcpHandoffServerName = 'monkeyssh';

/// The `mcpServers` entry that asks the bridge for the handoff tools, tagged
/// with [scope] so the calls can be matched to the session that got them.
AcpJsonMap acpHandoffMcpServerEntry(String scope) => <String, Object?>{
  'name': kAcpHandoffServerName,
  'command': kAcpHandoffMarkerCommand,
  'args': <String>[scope],
  'env': const <Object?>[],
};

/// One handoff tool call an agent made, relayed by the bridge.
@immutable
final class AcpHandoffCall {
  /// Creates a call.
  const AcpHandoffCall({
    required this.callId,
    required this.scope,
    required this.tool,
    this.arguments = const <String, Object?>{},
  });

  /// Bridge-assigned id the answer must carry.
  final String callId;

  /// Scope of the session whose agent made the call.
  final String scope;

  /// Tool name, for example `delegate_task`.
  final String tool;

  /// Tool arguments as the agent sent them.
  final AcpJsonMap arguments;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpHandoffCall? tryFromJson(AcpJsonMap json) {
    final callId = json['callId'];
    final scope = json['scope'];
    final tool = json['tool'];
    if (callId is! String ||
        callId.isEmpty ||
        scope is! String ||
        tool is! String ||
        tool.isEmpty) {
      return null;
    }
    return AcpHandoffCall(
      callId: callId,
      scope: scope,
      tool: tool,
      arguments: AcpJson.object(json['arguments']) ?? const <String, Object?>{},
    );
  }
}

/// The text a handoff tool call returns to the agent that made it.
@immutable
final class AcpHandoffAnswer {
  /// A successful answer.
  const AcpHandoffAnswer(this.text) : isError = false;

  /// An answer the agent should read as a failed call.
  const AcpHandoffAnswer.error(this.text) : isError = true;

  /// What the agent reads.
  final String text;

  /// Whether the call failed.
  final bool isError;
}

/// Carries out the handoff tool calls agents make. The session manager passes
/// it every call a session's agent made.
abstract interface class AcpHandoffHost {
  /// Whether a session set up now gets the handoff tools.
  bool get offersHandoff;

  /// Carries out [call], made by the agent of [session], and returns what
  /// that agent reads as the tool's result. Must not throw.
  Future<AcpHandoffAnswer> handleCall(
    AcpSessionKey session,
    AcpHandoffCall call,
  );
}
