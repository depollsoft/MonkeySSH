import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'acp_mcp_server.dart';
import 'acp_protocol.dart';

/// Maximum length of locally saved workspace instructions.
const kAcpWorkspaceInstructionsMaxLength = 8192;

/// Maximum additional workspace directories on one session.
const kAcpMaxAdditionalDirectories = 16;

/// Maximum MCP servers attached to one session.
const kAcpMaxSessionMcpServers = kAcpMcpServerMaxCount;

/// Saved device-local workspace instructions and how they apply to an agent's
/// system prompt.
@immutable
final class AcpWorkspaceInstructions {
  /// Creates workspace instructions.
  const AcpWorkspaceInstructions({
    required this.text,
    this.mode = AcpSystemPromptMode.append,
  });

  /// Instruction text.
  final String text;

  /// How the instructions apply (`append` or `override`).
  final AcpSystemPromptMode mode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpWorkspaceInstructions &&
          text == other.text &&
          mode == other.mode;

  @override
  int get hashCode => Object.hash(text, mode);

  // User-authored instructions are private: never log them.
  @override
  String toString() =>
      'AcpWorkspaceInstructions(mode: ${mode.wireValue}, '
      'length: ${text.length})';
}

/// Per-session workspace choices made when launching a native agent session:
/// which configured MCP servers to attach and which extra directories to
/// expose alongside the working directory.
@immutable
final class AcpSessionWorkspaceOptions {
  /// Creates workspace options.
  ///
  /// A `null` [mcpServerIds] means "no explicit choice": the servers marked
  /// "use by default" are attached. An empty list attaches none. A `null`
  /// [systemPromptMode] inherits the saved mode for the workspace (or defaults
  /// to [AcpSystemPromptMode.append] when none is saved).
  AcpSessionWorkspaceOptions({
    this.instructions,
    this.systemPromptMode,
    List<String>? mcpServerIds,
    List<String> additionalDirectories = const <String>[],
    Map<String, Object> initialConfigOptions = const <String, Object>{},
    Set<String> initialConfigModelOptionIds = const <String>{},
  }) : mcpServerIds = mcpServerIds == null
           ? null
           : List<String>.unmodifiable(mcpServerIds),
       additionalDirectories = List<String>.unmodifiable(additionalDirectories),
       initialConfigOptions = Map<String, Object>.unmodifiable(
         initialConfigOptions,
       ),
       initialConfigModelOptionIds = Set<String>.unmodifiable(
         initialConfigModelOptionIds,
       );

  /// User-authored instructions to apply on session setup.
  final String? instructions;

  /// Explicit `systemPrompt` mode (`append` or `override`) to apply, or `null`
  /// to inherit any saved workspace mode.
  final AcpSystemPromptMode? systemPromptMode;

  /// Local ids of the configured MCP servers to attach, or `null` to attach
  /// the defaults.
  final List<String>? mcpServerIds;

  /// Remote directories (absolute, or `~`-relative for a new session) to add
  /// to the session's root set.
  final List<String> additionalDirectories;

  /// Config option values (`String` for select, `bool` for boolean) a new
  /// session starts with, keyed by config id in the order the agent listed
  /// the options (unstable `session/options`). Only `session/new` sends
  /// them, and only to an agent that advertises `sessionCapabilities.options`.
  final Map<String, Object> initialConfigOptions;

  /// Option ids from [initialConfigOptions] known to be model selectors (even
  /// when their id is not literally `model`), so merging with saved options
  /// always applies the model before dependent options such as effort.
  final Set<String> initialConfigModelOptionIds;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionWorkspaceOptions &&
          instructions == other.instructions &&
          systemPromptMode == other.systemPromptMode &&
          const ListEquality<String>().equals(
            mcpServerIds,
            other.mcpServerIds,
          ) &&
          const ListEquality<String>().equals(
            additionalDirectories,
            other.additionalDirectories,
          ) &&
          const ListEquality<Object>().equals(
            _flatConfigEntries(initialConfigOptions),
            _flatConfigEntries(other.initialConfigOptions),
          ) &&
          setEquals(
            initialConfigModelOptionIds,
            other.initialConfigModelOptionIds,
          );

  @override
  int get hashCode => Object.hash(
    instructions,
    systemPromptMode,
    mcpServerIds == null
        ? null
        : const ListEquality<String>().hash(mcpServerIds),
    const ListEquality<String>().hash(additionalDirectories),
    Object.hashAll(_flatConfigEntries(initialConfigOptions)),
    Object.hashAllUnordered(initialConfigModelOptionIds),
  );

  /// Keys and values in order: the agent applies the entries in list order.
  static List<Object> _flatConfigEntries(Map<String, Object> options) => [
    for (final MapEntry(:key, :value) in options.entries) ...[key, value],
  ];

  // Paths are user data: never include them.
  @override
  String toString() =>
      'AcpSessionWorkspaceOptions(systemPromptMode: '
      '${systemPromptMode?.wireValue}, mcpServers: ${mcpServerIds?.length}, '
      'additionalDirectories: ${additionalDirectories.length}, '
      'initialConfigOptions: ${initialConfigOptions.length})';
}

/// The session-setup parameters actually sent to one agent, after filtering
/// the requested workspace by the agent's advertised capabilities.
@immutable
final class AcpSessionWorkspaceSetup {
  /// Creates a setup plan.
  AcpSessionWorkspaceSetup({
    List<AcpJsonMap> mcpServers = const <AcpJsonMap>[],
    List<String> additionalDirectories = const <String>[],
    this.unsupportedMcpServerCount = 0,
    this.unreadableMcpServerCount = 0,
    this.additionalDirectoriesUnsupported = false,
    this.instructions,
    this.systemPromptMode = AcpSystemPromptMode.append,
    this.instructionsUnsupported = false,
    this.instructionsOverrideUnsupported = false,
  }) : mcpServers = List<AcpJsonMap>.unmodifiable(mcpServers),
       additionalDirectories = List<String>.unmodifiable(additionalDirectories);

  /// Instructions accepted by the agent.
  final String? instructions;

  /// Effective `systemPrompt` mode to send to the agent.
  ///
  /// Always [AcpSystemPromptMode.append] unless the agent advertises
  /// `sessionCapabilities.systemPrompt.mode.override`.
  final AcpSystemPromptMode systemPromptMode;

  /// Whether the user requested instructions on an unsupported agent.
  final bool instructionsUnsupported;

  /// Whether the user requested `override` mode on an agent that only supports
  /// `append` mode (so instructions were downgraded safely to `append`).
  final bool instructionsOverrideUnsupported;

  /// ACP `McpServer` objects to send.
  final List<AcpJsonMap> mcpServers;

  /// Additional directories to send (empty when unsupported).
  final List<String> additionalDirectories;

  /// This setup with [server] sent after the user's own MCP servers.
  AcpSessionWorkspaceSetup withMcpServer(AcpJsonMap server) =>
      AcpSessionWorkspaceSetup(
        mcpServers: [...mcpServers, server],
        additionalDirectories: additionalDirectories,
        unsupportedMcpServerCount: unsupportedMcpServerCount,
        unreadableMcpServerCount: unreadableMcpServerCount,
        additionalDirectoriesUnsupported: additionalDirectoriesUnsupported,
        instructions: instructions,
        systemPromptMode: systemPromptMode,
        instructionsUnsupported: instructionsUnsupported,
        instructionsOverrideUnsupported: instructionsOverrideUnsupported,
      );

  /// Selected servers skipped because the agent lacks their transport.
  final int unsupportedMcpServerCount;

  /// Selected servers skipped because their secrets could not be read.
  final int unreadableMcpServerCount;

  /// Whether directories were requested but the agent does not advertise
  /// `sessionCapabilities.additionalDirectories`.
  final bool additionalDirectoriesUnsupported;

  /// A short, content-free notice describing anything that was not sent, or
  /// `null` when everything requested was sent.
  String? get notice {
    final parts = <String>[
      if (instructionsUnsupported)
        'This agent does not support workspace instructions.',
    ];
    if (instructionsOverrideUnsupported) {
      parts.add(
        'This agent does not support replacing its system prompt; workspace '
        'instructions were appended instead.',
      );
    }
    if (unsupportedMcpServerCount > 0) {
      final count = unsupportedMcpServerCount;
      parts.add(
        count == 1
            ? '1 MCP server was skipped because this agent does not support '
                  'its transport.'
            : '$count MCP servers were skipped because this agent does not '
                  'support their transport.',
      );
    }
    if (unreadableMcpServerCount > 0) {
      final count = unreadableMcpServerCount;
      parts.add(
        count == 1
            ? '1 MCP server was skipped because its saved secrets could not '
                  'be read. Re-enter them in Settings.'
            : '$count MCP servers were skipped because their saved secrets '
                  'could not be read. Re-enter them in Settings.',
      );
    }
    if (additionalDirectoriesUnsupported) {
      parts.add(
        'This agent does not support additional directories; only the '
        'working directory was shared.',
      );
    }
    return parts.isEmpty ? null : parts.join(' ');
  }
}

/// Filters [mcpServers], [additionalDirectories], and [instructions] by what
/// [capabilities] advertises: stdio servers are always sent, HTTP only with
/// `mcp.http`, SSE only with `mcp.sse`, directories only with
/// `sessionCapabilities.additionalDirectories`, and `override` system prompt
/// mode only with `sessionCapabilities.systemPrompt.mode.override`.
AcpSessionWorkspaceSetup planAcpSessionWorkspaceSetup({
  required List<AcpMcpServerConfig> mcpServers,
  required List<String> additionalDirectories,
  required AcpAgentCapabilities capabilities,
  String? instructions,
  bool isV2 = false,
  AcpSystemPromptMode systemPromptMode = AcpSystemPromptMode.append,
}) {
  final sent = <AcpJsonMap>[];
  var unsupported = 0;
  var unreadable = 0;
  for (final server in mcpServers) {
    if (server.hasUnreadableSecrets) {
      unreadable++;
      continue;
    }
    final supported = switch (server.transport) {
      AcpMcpServerTransport.stdio => capabilities.mcp.stdio,
      AcpMcpServerTransport.http => capabilities.mcp.http,
      AcpMcpServerTransport.sse => !isV2 && capabilities.mcp.sse,
      AcpMcpServerTransport.acp => capabilities.mcp.acp,
    };
    if (!supported) {
      unsupported++;
      continue;
    }
    sent.add(server.toAcpJson(isV2: isV2));
  }
  final directoriesSupported = capabilities.session.additionalDirectories;
  final systemPromptSupported = capabilities.session.systemPrompt;
  final overrideUnsupported =
      instructions != null &&
      systemPromptSupported &&
      systemPromptMode == AcpSystemPromptMode.override &&
      !capabilities.session.systemPromptOverride;
  final effectiveMode =
      systemPromptSupported &&
          systemPromptMode == AcpSystemPromptMode.override &&
          capabilities.session.systemPromptOverride
      ? AcpSystemPromptMode.override
      : AcpSystemPromptMode.append;
  return AcpSessionWorkspaceSetup(
    mcpServers: sent,
    instructions: systemPromptSupported ? instructions : null,
    systemPromptMode: effectiveMode,
    instructionsUnsupported: instructions != null && !systemPromptSupported,
    instructionsOverrideUnsupported: overrideUnsupported,
    additionalDirectories: directoriesSupported
        ? additionalDirectories
        : const <String>[],
    unsupportedMcpServerCount: unsupported,
    unreadableMcpServerCount: unreadable,
    additionalDirectoriesUnsupported:
        !directoriesSupported && additionalDirectories.isNotEmpty,
  );
}
