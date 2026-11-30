import 'acp_session_state.dart';

/// Whether a child session's last announcement reports foreground work:
/// `running`, or `requires_action` while that work waits on the user.
///
/// `idle`, `unknown` and any state the app does not recognize are not
/// confirmed work.
bool acpChildActivityIsActive(AcpChildActivity child) =>
    child.status == 'running' || child.status == 'requires_action';

/// Work an agent does for a native session, inside or outside a prompt turn.
extension AcpSessionActiveWork on AcpSessionState {
  /// Whether the agent is still working for this session.
  ///
  /// A prompt turn in flight is work. So is a subagent this connection
  /// confirmed `running` or `requires_action`: in ACP the parent's
  /// `session/prompt` can return while its children keep working, and only
  /// their `subagent_update` reports when they stop. A turn the agent started
  /// on its own and a command still running in the background are work too.
  /// A watch (for example a Monitor) is not: it only waits for events, and
  /// each event it reports starts an agent turn.
  bool get hasActiveWork =>
      promptStatus != AcpPromptStatus.idle ||
      backgroundWork.agentTurn ||
      backgroundWork.commands.isNotEmpty ||
      childStates.values.any(acpChildActivityIsActive);
}
