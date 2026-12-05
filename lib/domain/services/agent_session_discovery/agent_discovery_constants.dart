/// Shared markers and parsing constants used across agent session discovery,
/// active tmux session probing, and SSH command diagnostics.
library;

/// Marker embedded in the remote active-session metadata probe script so both
/// `TmuxService` and `SshService` classify its diagnostics without sniffing an
/// agent-specific path.
const agentActiveSessionMetadataCommandMarker =
    '__flutty_active_session_metadata__';

/// Marker emitted at the end of session-discovery exec commands.
const agentSessionDiscoveryExecDoneMarker =
    '__flutty_agent_discovery_exec_done__';

/// Openings of user-role text Codex injects itself: instructions, environment,
/// plugins, skills, review results, and image attachment wrappers. A prompt
/// that merely starts with markup is still the user's.
const codexInjectedContextPrefixes = <String>[
  '# AGENTS.md instructions',
  '<environment_context>',
  '<user_instructions>',
  '<recommended_plugins>',
  '<skill>',
  '<user_action>',
  '<user_shell_command>',
  '<turn_aborted>',
  '<subagent_notification>',
  '<image ',
  '<image>',
  '</image>',
];
