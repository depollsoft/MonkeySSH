import 'acp_json.dart';
import 'agent_catalog.dart';
import 'agent_version.dart';

/// Information identifying an ACP implementation.
final class AcpImplementation implements AcpExtensible {
  /// Creates implementation information.
  const AcpImplementation({
    required this.name,
    this.title,
    this.version,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses implementation information.
  factory AcpImplementation.fromJson(AcpJsonMap json) => AcpImplementation(
    name: AcpJson.string(json, 'name') ?? '',
    title: AcpJson.string(json, 'title'),
    version: AcpJson.string(json, 'version'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['name', 'title', 'version']),
  );

  /// Programmatic implementation name.
  final String name;

  /// Human-readable implementation title.
  final String? title;

  /// Implementation version.
  final String? version;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  /// Encodes this implementation.
  AcpJsonMap toJson() => <String, Object?>{
    'name': name,
    if (title != null) 'title': title,
    if (version != null) 'version': version,
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };
}

/// File-system methods offered by an ACP client.
final class AcpFileSystemCapabilities implements AcpExtensible {
  /// Creates file-system capabilities.
  const AcpFileSystemCapabilities({
    this.readTextFile = false,
    this.writeTextFile = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Whether `fs/read_text_file` is supported.
  final bool readTextFile;

  /// Whether `fs/write_text_file` is supported.
  final bool writeTextFile;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  /// Encodes these capabilities.
  AcpJsonMap toJson() => <String, Object?>{
    'readTextFile': readTextFile,
    'writeTextFile': writeTextFile,
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };
}

/// Capabilities advertised by the ACP client.
final class AcpClientCapabilities implements AcpExtensible {
  /// Creates client capabilities.
  const AcpClientCapabilities({
    this.fileSystem,
    this.terminal = false,
    this.sessionActivity = false,
    this.promptSuggestions = false,
    this.cursors = false,
    this.booleanConfigOptions = true,
    this.terminalAuth = false,
    this.elicitationForm = false,
    this.elicitationUrl = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Optional file-system capabilities.
  final AcpFileSystemCapabilities? fileSystem;

  /// Whether terminal methods are supported.
  final bool terminal;

  /// Whether the attached session manager handles v1 activity updates.
  final bool sessionActivity;

  /// Whether `prompt_suggestions_update` is shown to the user
  /// (unstable `session.promptSuggestions`, text and resource links only).
  final bool promptSuggestions;

  /// Whether `cursor_update` is tracked (unstable `session.cursors`).
  final bool cursors;

  /// Whether boolean session configuration options are supported.
  final bool booleanConfigOptions;

  /// Whether `terminal` authentication methods can be run interactively
  /// (`clientCapabilities.auth.terminal`).
  final bool terminalAuth;

  /// Whether form-mode `elicitation/create` requests are supported.
  final bool elicitationForm;

  /// Whether URL-mode `elicitation/create` requests are supported.
  final bool elicitationUrl;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  /// Encodes these capabilities.
  AcpJsonMap toJson() => <String, Object?>{
    if (fileSystem != null) 'fs': fileSystem!.toJson(),
    'terminal': terminal,
    if (sessionActivity) 'plan': const <String, Object?>{},
    if (sessionActivity) 'subagents': const <String, Object?>{},
    if (booleanConfigOptions || sessionActivity || promptSuggestions || cursors)
      'session': <String, Object?>{
        if (sessionActivity) 'notices': const <String, Object?>{},
        if (sessionActivity) 'compaction': const <String, Object?>{},
        if (promptSuggestions) 'promptSuggestions': const <String, Object?>{},
        if (cursors) 'cursors': const <String, Object?>{},
        if (booleanConfigOptions)
          'configOptions': <String, Object?>{
            'boolean': const <String, Object?>{},
          },
      },
    if (terminalAuth) 'auth': const <String, Object?>{'terminal': true},
    // Each elicitation mode is advertised only by an explicit object; an empty
    // `elicitation` object would advertise no modes at all.
    if (elicitationForm || elicitationUrl)
      'elicitation': <String, Object?>{
        if (elicitationForm) 'form': const <String, Object?>{},
        if (elicitationUrl) 'url': const <String, Object?>{},
      },
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };
}

/// Prompt content capabilities advertised by an ACP agent.
final class AcpPromptCapabilities implements AcpExtensible {
  /// Creates prompt capabilities.
  const AcpPromptCapabilities({
    this.image = false,
    this.audio = false,
    this.embeddedContext = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses prompt capabilities.
  factory AcpPromptCapabilities.fromJson(AcpJsonMap json) =>
      AcpPromptCapabilities(
        image: AcpJson.boolean(json, 'image') ?? false,
        audio: AcpJson.boolean(json, 'audio') ?? false,
        embeddedContext: AcpJson.boolean(json, 'embeddedContext') ?? false,
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'image',
          'audio',
          'embeddedContext',
        ]),
      );

  /// Whether image prompts are supported.
  final bool image;

  /// Whether audio prompts are supported.
  final bool audio;

  /// Whether embedded resource prompts are supported.
  final bool embeddedContext;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Optional session lifecycle operations advertised by an ACP agent.
final class AcpSessionCapabilities implements AcpExtensible {
  /// Creates session capabilities.
  const AcpSessionCapabilities({
    this.list = false,
    this.delete = false,
    this.additionalDirectories = false,
    this.systemPrompt = false,
    this.fork = false,
    this.resume = false,
    this.close = false,
    this.title = false,
    this.options = false,
    this.status = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses session capabilities using capability-object presence semantics.
  factory AcpSessionCapabilities.fromJson(AcpJsonMap json) =>
      AcpSessionCapabilities(
        systemPrompt: json['systemPrompt'] is Map,
        list: _supportsCapability(json, 'list'),
        delete: _supportsCapability(json, 'delete'),
        additionalDirectories: _supportsCapability(
          json,
          'additionalDirectories',
        ),
        fork: _supportsCapability(json, 'fork'),
        resume: _supportsCapability(json, 'resume'),
        close: _supportsCapability(json, 'close'),
        title: _supportsCapability(json, 'title'),
        options: _supportsCapability(json, 'options'),
        status: _supportsCapability(json, 'status'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'list',
          'delete',
          'additionalDirectories',
          'systemPrompt',
          'fork',
          'resume',
          'close',
          'title',
          'options',
          'status',
        ]),
      );

  /// Whether `session/list` is supported.
  final bool list;

  /// Whether `session/delete` is supported.
  final bool delete;

  /// Whether the agent accepts appended system instructions.
  final bool systemPrompt;

  /// Whether additional workspace directories are supported.
  final bool additionalDirectories;

  /// Whether the unstable `session/fork` operation is supported.
  final bool fork;

  /// Whether `session/resume` is supported.
  final bool resume;

  /// Whether `session/close` is supported.
  final bool close;

  /// Whether the unstable `session/set_title` operation is supported.
  final bool title;

  /// Whether the unstable `session/options` operation is supported.
  final bool options;

  /// Whether the unstable `session/status` operation is supported.
  final bool status;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// MCP transport capabilities advertised by an ACP agent.
final class AcpMcpCapabilities implements AcpExtensible {
  /// Creates MCP transport capabilities.
  const AcpMcpCapabilities({
    this.http = false,
    this.sse = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses MCP transport capabilities.
  factory AcpMcpCapabilities.fromJson(AcpJsonMap json) => AcpMcpCapabilities(
    http: AcpJson.boolean(json, 'http') ?? false,
    sse: AcpJson.boolean(json, 'sse') ?? false,
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['http', 'sse']),
  );

  /// Whether MCP over HTTP is supported.
  final bool http;

  /// Whether deprecated MCP over SSE is supported.
  final bool sse;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Authentication capabilities advertised by an ACP agent.
final class AcpAuthCapabilities implements AcpExtensible {
  /// Creates authentication capabilities.
  const AcpAuthCapabilities({
    this.logout = false,
    this.status = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses authentication capabilities.
  factory AcpAuthCapabilities.fromJson(AcpJsonMap json) => AcpAuthCapabilities(
    logout: _supportsCapability(json, 'logout'),
    status: _supportsCapability(json, 'status'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['logout', 'status']),
  );

  /// Whether `logout` is supported.
  final bool logout;

  /// Whether the unstable `auth/status` method is supported.
  final bool status;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Capabilities advertised by an ACP agent.
final class AcpAgentCapabilities implements AcpExtensible {
  /// Creates agent capabilities.
  const AcpAgentCapabilities({
    this.loadSession = false,
    this.prompt = const AcpPromptCapabilities(),
    this.mcp = const AcpMcpCapabilities(),
    this.session = const AcpSessionCapabilities(),
    this.auth = const AcpAuthCapabilities(),
    this.providers = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses agent capabilities.
  factory AcpAgentCapabilities.fromJson(AcpJsonMap json) {
    final prompt = AcpJson.objectField(json, 'promptCapabilities');
    final mcp = AcpJson.objectField(json, 'mcpCapabilities');
    final session = AcpJson.objectField(json, 'sessionCapabilities');
    final auth = AcpJson.objectField(json, 'auth');
    return AcpAgentCapabilities(
      loadSession: AcpJson.boolean(json, 'loadSession') ?? false,
      prompt: prompt == null
          ? const AcpPromptCapabilities()
          : AcpPromptCapabilities.fromJson(prompt),
      mcp: mcp == null
          ? const AcpMcpCapabilities()
          : AcpMcpCapabilities.fromJson(mcp),
      session: session == null
          ? const AcpSessionCapabilities()
          : AcpSessionCapabilities.fromJson(session),
      auth: auth == null
          ? const AcpAuthCapabilities()
          : AcpAuthCapabilities.fromJson(auth),
      providers: _supportsCapability(json, 'providers'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'loadSession',
        'promptCapabilities',
        'mcpCapabilities',
        'sessionCapabilities',
        'auth',
        'providers',
      ]),
    );
  }

  /// Whether legacy `session/load` is supported.
  final bool loadSession;

  /// Supported prompt content.
  final AcpPromptCapabilities prompt;

  /// Supported MCP transports.
  final AcpMcpCapabilities mcp;

  /// Supported optional session operations.
  final AcpSessionCapabilities session;

  /// Supported authentication operations.
  final AcpAuthCapabilities auth;

  /// Whether the unstable `providers/*` methods are supported.
  final bool providers;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// An authentication method offered by an ACP agent.
final class AcpAuthMethod implements AcpExtensible {
  /// Creates an authentication method.
  const AcpAuthMethod({
    required this.id,
    required this.name,
    this.type = agentType,
    this.description,
    this.args = const <String>[],
    this.env = const <String, String>{},
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an authentication method.
  factory AcpAuthMethod.fromJson(AcpJsonMap json) {
    final type = AcpJson.string(json, 'type') ?? agentType;
    final rawEnv = AcpJson.object(json['env']);
    return AcpAuthMethod(
      id: AcpJson.identifier(json, 'id') ?? '',
      name: AcpJson.string(json, 'name') ?? '',
      type: type,
      description: AcpJson.string(json, 'description'),
      args: type == terminalType
          ? AcpJson.strings(json['args'])
          : const <String>[],
      env: type == terminalType && rawEnv != null
          ? Map<String, String>.unmodifiable(<String, String>{
              for (final entry in rawEnv.entries)
                if (entry.value is String) entry.key: entry.value! as String,
            })
          : const <String, String>{},
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'id',
        'name',
        'type',
        'description',
        'args',
        'env',
      ]),
    );
  }

  /// Default method type: the agent runs the login flow after `authenticate`.
  static const agentType = 'agent';

  /// The client reruns the agent program interactively with [args] and [env].
  static const terminalType = 'terminal';

  /// Stable authentication method identifier.
  final String id;

  /// Human-readable authentication method name.
  final String name;

  /// Authentication method discriminator.
  final String type;

  /// Optional method description.
  final String? description;

  /// Arguments appended to the agent launch command for a terminal method.
  final List<String> args;

  /// Environment overrides applied for a terminal method.
  final Map<String, String> env;

  /// Whether the client completes this method by calling `authenticate`.
  bool get isAgent => type == agentType;

  /// Whether the client completes this method in an interactive terminal.
  bool get isTerminal => type == terminalType;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Result of ACP initialization.
final class AcpInitializeResult implements AcpExtensible {
  /// Creates an initialization result.
  const AcpInitializeResult({
    required this.protocolVersion,
    this.agentCapabilities = const AcpAgentCapabilities(),
    this.authMethods = const <AcpAuthMethod>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an initialization result.
  factory AcpInitializeResult.fromJson(AcpJsonMap json) {
    final capabilities = AcpJson.objectField(json, 'agentCapabilities');
    return AcpInitializeResult(
      protocolVersion: AcpJson.integer(json, 'protocolVersion') ?? 0,
      agentCapabilities: capabilities == null
          ? const AcpAgentCapabilities()
          : AcpAgentCapabilities.fromJson(capabilities),
      authMethods: AcpJson.objectList(
        json['authMethods'],
        AcpAuthMethod.fromJson,
      ),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'protocolVersion',
        'agentCapabilities',
        'authMethods',
      ]),
    );
  }

  /// Whether this adapter supports steering with host-owned idle fallback.
  /// Minimum versions come from [kAgentAcpSteeringMinVersions] so older
  /// adapters that can start an untracked turn when idle are excluded.
  bool get supportsSteering {
    final steering = meta['steering'] ?? agentCapabilities.meta['steering'];
    if (steering case {'supported': true} || true) {
      final agent = AcpJson.objectField(extensions, 'agentInfo');
      final name = agent?['name'];
      final minimum = name is String
          ? kAgentAcpSteeringMinVersions[name]
          : null;
      if (minimum == null) return true;
      final version = agent?['version'];
      return version is String &&
          parseAgentVersion(version) == version &&
          compareAgentVersions(version, minimum) >= 0;
    }
    return false;
  }

  /// Negotiated ACP major version.
  final int protocolVersion;

  /// Agent capabilities.
  final AcpAgentCapabilities agentCapabilities;

  /// Authentication methods.
  final List<AcpAuthMethod> authMethods;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Summary of a resumable ACP session.
final class AcpSessionInfo implements AcpExtensible {
  /// Creates session information.
  const AcpSessionInfo({
    required this.sessionId,
    required this.cwd,
    this.additionalDirectories = const <String>[],
    this.title,
    this.updatedAt,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses session information.
  factory AcpSessionInfo.fromJson(AcpJsonMap json) => AcpSessionInfo(
    sessionId: AcpJson.identifier(json, 'sessionId') ?? '',
    cwd:
        AcpJson.string(json, 'cwd') ??
        AcpJson.string(json, 'workingDirectory') ??
        AcpJson.string(json, 'directory') ??
        '',
    additionalDirectories: AcpJson.strings(json['additionalDirectories']),
    title:
        AcpJson.string(json, 'title') ??
        AcpJson.string(json, 'summary') ??
        AcpJson.string(json, 'name'),
    updatedAt: _timestampValue(
      json['updatedAt'] ?? json['updated_at'] ?? json['updated'],
    ),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'sessionId',
      'cwd',
      'workingDirectory',
      'directory',
      'additionalDirectories',
      'title',
      'summary',
      'name',
      'updatedAt',
      'updated_at',
      'updated',
    ]),
  );

  /// Session identifier.
  final String sessionId;

  /// Session working directory.
  final String cwd;

  /// Additional workspace roots.
  final List<String> additionalDirectories;

  /// Optional session title.
  final String? title;

  /// ISO-8601 update timestamp or a legacy epoch-millisecond value.
  final Object? updatedAt;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A session mode offered by an ACP agent.
final class AcpSessionMode implements AcpExtensible {
  /// Creates a session mode.
  const AcpSessionMode({
    required this.id,
    required this.name,
    this.description,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session mode.
  factory AcpSessionMode.fromJson(AcpJsonMap json) => AcpSessionMode(
    id: AcpJson.identifier(json, 'id') ?? '',
    name: AcpJson.string(json, 'name') ?? '',
    description: AcpJson.string(json, 'description'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['id', 'name', 'description']),
  );

  /// Mode identifier.
  final String id;

  /// Mode name.
  final String name;

  /// Optional mode description.
  final String? description;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Current and available legacy session modes.
final class AcpSessionModeState implements AcpExtensible {
  /// Creates session mode state.
  const AcpSessionModeState({
    required this.currentModeId,
    this.availableModes = const <AcpSessionMode>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses session mode state.
  factory AcpSessionModeState.fromJson(AcpJsonMap json) => AcpSessionModeState(
    currentModeId: AcpJson.identifier(json, 'currentModeId') ?? '',
    availableModes: AcpJson.objectList(
      json['availableModes'],
      AcpSessionMode.fromJson,
    ),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'currentModeId',
      'availableModes',
    ]),
  );

  /// Active mode identifier.
  final String currentModeId;

  /// Available modes.
  final List<AcpSessionMode> availableModes;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A legacy ACP model description retained for provider compatibility.
final class AcpModelInfo implements AcpExtensible {
  /// Creates model information.
  const AcpModelInfo({
    required this.id,
    required this.name,
    this.description,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses model information.
  factory AcpModelInfo.fromJson(AcpJsonMap json) => AcpModelInfo(
    id:
        AcpJson.identifier(json, 'id') ??
        AcpJson.identifier(json, 'modelId') ??
        AcpJson.identifier(json, 'value') ??
        '',
    name: AcpJson.string(json, 'name') ?? AcpJson.string(json, 'title') ?? '',
    description: AcpJson.string(json, 'description'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'id',
      'modelId',
      'value',
      'name',
      'title',
      'description',
    ]),
  );

  /// Model identifier.
  final String id;

  /// Model name.
  final String name;

  /// Optional model description.
  final String? description;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Current and available legacy ACP models.
final class AcpModelState implements AcpExtensible {
  /// Creates model state.
  const AcpModelState({
    required this.currentModelId,
    this.availableModels = const <AcpModelInfo>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses model state.
  factory AcpModelState.fromJson(AcpJsonMap json) {
    final models = AcpJson.objectList(
      AcpJson.listField(json, 'availableModels') ??
          AcpJson.listField(json, 'models'),
      AcpModelInfo.fromJson,
    );
    return AcpModelState(
      currentModelId:
          AcpJson.identifier(json, 'currentModelId') ??
          AcpJson.identifier(json, 'modelId') ??
          '',
      availableModels: List<AcpModelInfo>.unmodifiable(models),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'currentModelId',
        'modelId',
        'availableModels',
        'models',
      ]),
    );
  }

  /// Active model identifier.
  final String currentModelId;

  /// Available models.
  final List<AcpModelInfo> availableModels;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A selectable value for a session configuration option.
final class AcpConfigValue implements AcpExtensible {
  /// Creates a configuration value.
  const AcpConfigValue({
    required this.value,
    required this.name,
    this.description,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a configuration value.
  factory AcpConfigValue.fromJson(AcpJsonMap json) => AcpConfigValue(
    value: AcpJson.identifier(json, 'value') ?? '',
    name: AcpJson.string(json, 'name') ?? '',
    description: AcpJson.string(json, 'description'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'value',
      'name',
      'description',
    ]),
  );

  /// Value identifier.
  final String value;

  /// Display name.
  final String name;

  /// Optional value description.
  final String? description;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A group of selectable configuration values.
final class AcpConfigValueGroup implements AcpExtensible {
  /// Creates a configuration value group.
  const AcpConfigValueGroup({
    required this.id,
    required this.name,
    this.options = const <AcpConfigValue>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a configuration value group.
  factory AcpConfigValueGroup.fromJson(AcpJsonMap json) => AcpConfigValueGroup(
    id: AcpJson.identifier(json, 'group') ?? '',
    name: AcpJson.string(json, 'name') ?? '',
    options: AcpJson.objectList(json['options'], AcpConfigValue.fromJson),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['group', 'name', 'options']),
  );

  /// Group identifier.
  final String id;

  /// Group display name.
  final String name;

  /// Values in this group.
  final List<AcpConfigValue> options;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Base class for ACP session configuration options.
sealed class AcpSessionConfigOption implements AcpExtensible {
  const AcpSessionConfigOption();

  /// Parses a known or extension configuration option.
  factory AcpSessionConfigOption.fromJson(AcpJsonMap json) =>
      switch (AcpJson.string(json, 'type')) {
        'select' => AcpSelectConfigOption.fromJson(json),
        'boolean' => AcpBooleanConfigOption.fromJson(json),
        _ => AcpUnknownConfigOption.fromJson(json),
      };

  /// Configuration identifier.
  String get id;

  /// Display name.
  String get name;

  /// Optional description.
  String? get description;

  /// Optional semantic category.
  String? get category;

  /// Configuration type discriminator.
  String get type;
}

/// A select configuration option.
final class AcpSelectConfigOption extends AcpSessionConfigOption {
  /// Creates a select configuration option.
  const AcpSelectConfigOption({
    required this.id,
    required this.name,
    required this.currentValue,
    this.options = const <AcpConfigValue>[],
    this.groups = const <AcpConfigValueGroup>[],
    this.description,
    this.category,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a select configuration option.
  factory AcpSelectConfigOption.fromJson(AcpJsonMap json) {
    final options = <AcpConfigValue>[];
    final groups = <AcpConfigValueGroup>[];
    for (final item in AcpJson.listField(json, 'options') ?? const []) {
      final option = AcpJson.object(item);
      if (option == null) continue;
      if (option.containsKey('group')) {
        groups.add(AcpConfigValueGroup.fromJson(option));
      } else {
        options.add(AcpConfigValue.fromJson(option));
      }
    }
    return AcpSelectConfigOption(
      id: AcpJson.identifier(json, 'id') ?? '',
      name: AcpJson.string(json, 'name') ?? '',
      currentValue: AcpJson.identifier(json, 'currentValue') ?? '',
      options: List<AcpConfigValue>.unmodifiable(options),
      groups: List<AcpConfigValueGroup>.unmodifiable(groups),
      description: AcpJson.string(json, 'description'),
      category: AcpJson.string(json, 'category'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'id',
        'name',
        'currentValue',
        'options',
        'description',
        'category',
        'type',
      ]),
    );
  }

  @override
  final String id;

  @override
  final String name;

  /// Currently selected value.
  final String currentValue;

  /// Ungrouped values.
  final List<AcpConfigValue> options;

  /// Grouped values.
  final List<AcpConfigValueGroup> groups;

  @override
  final String? description;

  @override
  final String? category;

  @override
  String get type => 'select';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A boolean configuration option.
final class AcpBooleanConfigOption extends AcpSessionConfigOption {
  /// Creates a boolean configuration option.
  const AcpBooleanConfigOption({
    required this.id,
    required this.name,
    required this.currentValue,
    this.description,
    this.category,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a boolean configuration option.
  factory AcpBooleanConfigOption.fromJson(AcpJsonMap json) =>
      AcpBooleanConfigOption(
        id: AcpJson.identifier(json, 'id') ?? '',
        name: AcpJson.string(json, 'name') ?? '',
        currentValue: AcpJson.boolean(json, 'currentValue') ?? false,
        description: AcpJson.string(json, 'description'),
        category: AcpJson.string(json, 'category'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'id',
          'name',
          'currentValue',
          'description',
          'category',
          'type',
        ]),
      );

  @override
  final String id;

  @override
  final String name;

  /// Current toggle value.
  final bool currentValue;

  @override
  final String? description;

  @override
  final String? category;

  @override
  String get type => 'boolean';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Unknown configuration option retained for future protocol versions.
final class AcpUnknownConfigOption extends AcpSessionConfigOption {
  /// Creates an unknown configuration option.
  const AcpUnknownConfigOption({
    required this.id,
    required this.name,
    required this.type,
    required this.raw,
    this.description,
    this.category,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an unknown configuration option.
  factory AcpUnknownConfigOption.fromJson(AcpJsonMap json) =>
      AcpUnknownConfigOption(
        id: AcpJson.identifier(json, 'id') ?? '',
        name: AcpJson.string(json, 'name') ?? '',
        type: AcpJson.string(json, 'type') ?? 'unknown',
        raw: AcpJson.immutableObject(json),
        description: AcpJson.string(json, 'description'),
        category: AcpJson.string(json, 'category'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'id',
          'name',
          'type',
          'description',
          'category',
        ]),
      );

  @override
  final String id;

  @override
  final String name;

  @override
  final String type;

  /// Complete unrecognized option.
  final AcpJsonMap raw;

  @override
  final String? description;

  @override
  final String? category;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

AcpSessionModeState? _modeStateFromProviderMeta(AcpJsonMap meta) {
  final config = AcpJson.objectField(meta, 'x.ai/sessionConfig');
  final rawOptions = config == null
      ? null
      : AcpJson.listField(config, 'options');
  if (rawOptions == null) {
    return null;
  }
  final modes = <AcpSessionMode>[];
  String? selectedId;
  for (final item in rawOptions) {
    final option = AcpJson.object(item);
    if (option == null || AcpJson.string(option, 'category') != 'mode') {
      continue;
    }
    final id = AcpJson.string(option, 'id')?.trim() ?? '';
    if (id.isEmpty) {
      continue;
    }
    modes.add(
      AcpSessionMode(
        id: id,
        name: AcpJson.string(option, 'label') ?? id,
        description: AcpJson.string(option, 'description'),
        meta: AcpJson.meta(option),
        extensions: AcpJson.extensions(option, const [
          'id',
          'category',
          'label',
          'description',
          'selected',
        ]),
      ),
    );
    if (AcpJson.boolean(option, 'selected') ?? false) {
      selectedId = id;
    }
  }
  if (modes.isEmpty) {
    return null;
  }
  return AcpSessionModeState(
    currentModeId: selectedId ?? modes.first.id,
    availableModes: List<AcpSessionMode>.unmodifiable(modes),
    meta: config == null ? const <String, Object?>{} : AcpJson.meta(config),
  );
}

/// Result of creating, loading, resuming, or forking a session.
final class AcpSessionSetupResult implements AcpExtensible {
  /// Creates a session setup result.
  const AcpSessionSetupResult({
    this.sessionId,
    this.modes,
    this.models,
    this.configOptions = const <AcpSessionConfigOption>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session setup result.
  factory AcpSessionSetupResult.fromJson(AcpJsonMap json) {
    final modes = AcpJson.objectField(json, 'modes');
    final meta = AcpJson.meta(json);
    final models =
        AcpJson.objectField(json, 'models') ??
        AcpJson.objectField(json, 'modelState') ??
        (AcpJson.listField(json, 'models') == null ? null : json);
    return AcpSessionSetupResult(
      sessionId: AcpJson.identifier(json, 'sessionId'),
      modes: modes == null
          ? _modeStateFromProviderMeta(meta)
          : AcpSessionModeState.fromJson(modes),
      models: models == null ? null : AcpModelState.fromJson(models),
      configOptions: AcpJson.objectList(
        json['configOptions'],
        AcpSessionConfigOption.fromJson,
      ),
      meta: meta,
      extensions: AcpJson.extensions(json, const [
        'sessionId',
        'modes',
        'models',
        'modelState',
        'configOptions',
      ]),
    );
  }

  /// New session identifier, when the operation creates one.
  final String? sessionId;

  /// Legacy mode state.
  final AcpSessionModeState? modes;

  /// Legacy model state.
  final AcpModelState? models;

  /// Generic session configuration options.
  final List<AcpSessionConfigOption> configOptions;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// One page returned by `session/list`.
final class AcpSessionListResult implements AcpExtensible {
  /// Creates a session list result.
  const AcpSessionListResult({
    this.sessions = const <AcpSessionInfo>[],
    this.nextCursor,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session list result.
  factory AcpSessionListResult.fromJson(AcpJsonMap json) {
    final sessions = <AcpSessionInfo>[];
    for (final item in AcpJson.listField(json, 'sessions') ?? const []) {
      final session = AcpJson.object(item);
      if (session == null) continue;
      final parsed = AcpSessionInfo.fromJson(session);
      if (parsed.sessionId.isNotEmpty) sessions.add(parsed);
    }
    return AcpSessionListResult(
      sessions: List<AcpSessionInfo>.unmodifiable(sessions),
      nextCursor: AcpJson.identifier(json, 'nextCursor'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const ['sessions', 'nextCursor']),
    );
  }

  /// Sessions in this page.
  final List<AcpSessionInfo> sessions;

  /// Opaque cursor for the next page.
  final String? nextCursor;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Forward-compatible `auth/status` state (unstable).
extension type const AcpAuthState(String value) {
  /// The agent holds credentials and can start sessions.
  static const authenticated = AcpAuthState('authenticated');

  /// The user must sign in before sessions can start.
  static const unauthenticated = AcpAuthState('unauthenticated');

  /// The agent needs no sign-in.
  static const notRequired = AcpAuthState('not_required');

  /// The agent cannot tell. Unrecognized values are treated as this.
  static const unknown = AcpAuthState('unknown');

  /// Normalizes a wire value; unrecognized states become [unknown].
  static AcpAuthState fromWire(String? value) => switch (value) {
    'authenticated' => authenticated,
    'unauthenticated' => unauthenticated,
    'not_required' => notRequired,
    _ => unknown,
  };
}

/// An account an agent reports for display in `auth/status`.
///
/// Names and email addresses are user data: show them, never log them.
final class AcpAuthAccount implements AcpExtensible {
  /// Creates an account summary.
  const AcpAuthAccount({
    required this.label,
    this.description,
    this.active,
    this.name,
    this.email,
    this.organization,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an account summary.
  factory AcpAuthAccount.fromJson(AcpJsonMap json) => AcpAuthAccount(
    label: AcpJson.string(json, 'label') ?? '',
    description: AcpJson.string(json, 'description'),
    active: AcpJson.boolean(json, 'active'),
    name: AcpJson.string(json, 'name'),
    email: AcpJson.string(json, 'email'),
    organization: AcpJson.string(json, 'organization'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'label',
      'description',
      'active',
      'name',
      'email',
      'organization',
    ]),
  );

  /// Display label, for example the provider or account kind.
  final String label;

  /// Short text shown with [label], such as the credential source.
  final String? description;

  /// Whether this account is in effect, when the agent says.
  final bool? active;

  /// Account holder name.
  final String? name;

  /// Account email.
  final String? email;

  /// Organization the account belongs to.
  final String? organization;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Result of `auth/status` and payload of `auth/status_update` (unstable).
final class AcpAuthStatus implements AcpExtensible {
  /// Creates an auth status.
  const AcpAuthStatus({
    required this.state,
    this.accounts = const <AcpAuthAccount>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an auth status.
  factory AcpAuthStatus.fromJson(AcpJsonMap json) => AcpAuthStatus(
    state: AcpAuthState.fromWire(AcpJson.string(json, 'state')),
    accounts: List<AcpAuthAccount>.unmodifiable([
      for (final account in AcpJson.objectList(
        json['accounts'],
        AcpAuthAccount.fromJson,
      ))
        if (account.label.isNotEmpty) account,
    ]),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['state', 'accounts']),
  );

  /// Whether sessions can start without signing in.
  final AcpAuthState state;

  /// Configured accounts, for display only.
  final List<AcpAuthAccount> accounts;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Whether the agent holds a session in memory (unstable `session/status`).
extension type const AcpSessionStatus(String value) {
  /// The session is loaded in the agent process.
  static const open = AcpSessionStatus('open');

  /// The session is stored but not loaded.
  static const saved = AcpSessionStatus('saved');

  /// Normalizes a wire value; the spec requires unknown values to mean saved.
  static AcpSessionStatus fromWire(String? value) =>
      value == 'open' ? open : saved;
}

/// Options a session would start with (unstable `session/options`).
///
/// A snapshot: the session setup response is authoritative.
final class AcpSessionOptions implements AcpExtensible {
  /// Creates session options.
  const AcpSessionOptions({
    this.modes,
    this.configOptions = const <AcpSessionConfigOption>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `session/options` response.
  factory AcpSessionOptions.fromJson(AcpJsonMap json) {
    final modes = AcpJson.objectField(json, 'modes');
    final meta = AcpJson.meta(json);
    return AcpSessionOptions(
      modes: modes == null
          ? _modeStateFromProviderMeta(meta)
          : AcpSessionModeState.fromJson(modes),
      configOptions: AcpJson.objectList(
        json['configOptions'],
        AcpSessionConfigOption.fromJson,
      ),
      meta: meta,
      extensions: AcpJson.extensions(json, const ['modes', 'configOptions']),
    );
  }

  /// Mode state a new session would start with.
  final AcpSessionModeState? modes;

  /// Config options a new session would start with.
  final List<AcpSessionConfigOption> configOptions;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Where an agent currently sends one provider's LLM requests (unstable).
final class AcpProviderConfig {
  /// Creates a provider routing summary.
  const AcpProviderConfig({required this.apiType, required this.baseUrl});

  /// API protocol, for example `anthropic` or `openai`.
  final String apiType;

  /// Base URL requests go to.
  final String baseUrl;
}

/// One configurable LLM provider from `providers/list` (unstable).
///
/// `providers/list` never returns headers, so secrets stay client-side.
final class AcpProviderInfo implements AcpExtensible {
  /// Creates provider information.
  const AcpProviderInfo({
    required this.providerId,
    this.supported = const <String>[],
    this.required = false,
    this.current,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses provider information.
  factory AcpProviderInfo.fromJson(AcpJsonMap json) {
    final current = AcpJson.objectField(json, 'current');
    final apiType = current == null ? null : AcpJson.string(current, 'apiType');
    final baseUrl = current == null ? null : AcpJson.string(current, 'baseUrl');
    return AcpProviderInfo(
      providerId: AcpJson.identifier(json, 'providerId') ?? '',
      supported: List<String>.unmodifiable(AcpJson.strings(json['supported'])),
      required: AcpJson.boolean(json, 'required') ?? false,
      current: apiType == null || baseUrl == null
          ? null
          : AcpProviderConfig(apiType: apiType, baseUrl: baseUrl),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'providerId',
        'supported',
        'required',
        'current',
      ]),
    );
  }

  /// Provider id used by `providers/set` and `providers/disable`.
  final String providerId;

  /// API protocols this provider accepts.
  final List<String> supported;

  /// Whether the provider cannot be disabled.
  final bool required;

  /// Current routing, or `null` when the provider is disabled.
  final AcpProviderConfig? current;

  /// Whether the provider is turned off.
  bool get disabled => current == null;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// How the agent handled a mid-turn message.
enum AcpSteeringOutcome {
  /// The active turn accepted the input.
  injected,

  /// The input was not consumed and can be sent normally.
  declined,
}

/// Forward-compatible ACP prompt stop reason.
extension type const AcpStopReason(String value) {
  /// The turn completed normally.
  static const endTurn = AcpStopReason('end_turn');

  /// The agent reached its token limit.
  static const maxTokens = AcpStopReason('max_tokens');

  /// The agent reached its per-turn request limit.
  static const maxTurnRequests = AcpStopReason('max_turn_requests');

  /// The agent refused the prompt.
  static const refusal = AcpStopReason('refusal');

  /// The client cancelled the turn.
  static const cancelled = AcpStopReason('cancelled');
}

/// Result of a prompt turn.
final class AcpPromptResult implements AcpExtensible {
  /// Creates a prompt result.
  const AcpPromptResult({
    required this.stopReason,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a prompt result.
  factory AcpPromptResult.fromJson(AcpJsonMap json) => AcpPromptResult(
    stopReason: AcpStopReason(AcpJson.string(json, 'stopReason') ?? 'unknown'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['stopReason']),
  );

  /// Why the prompt turn stopped.
  final AcpStopReason stopReason;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

bool _supportsCapability(AcpJsonMap json, String key) =>
    json.containsKey(key) && json[key] != null && json[key] != false;

Object? _timestampValue(Object? value) =>
    value is String || value is int ? value : null;
