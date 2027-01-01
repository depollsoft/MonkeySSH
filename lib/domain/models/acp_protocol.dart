import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_json.dart';
import 'acp_updates.dart' show AcpAvailableCommand;
import 'agent_catalog.dart';
import 'agent_version.dart';

/// Information identifying an ACP implementation.
@immutable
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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpImplementation &&
          name == other.name &&
          title == other.title &&
          version == other.version &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    name,
    title,
    version,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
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
    this.rewind = false,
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

  /// Whether `session_rewound` is applied to the transcript (unstable
  /// `session.rewind`). Agents offer `session/rewind` only with [cursors].
  final bool rewind;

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

  /// Returns a copy with [extras] merged into [_meta].
  AcpClientCapabilities withMetaExtras(AcpJsonMap extras) {
    if (extras.isEmpty) return this;
    return AcpClientCapabilities(
      fileSystem: fileSystem,
      terminal: terminal,
      sessionActivity: sessionActivity,
      promptSuggestions: promptSuggestions,
      cursors: cursors,
      rewind: rewind,
      booleanConfigOptions: booleanConfigOptions,
      terminalAuth: terminalAuth,
      elicitationForm: elicitationForm,
      elicitationUrl: elicitationUrl,
      meta: <String, Object?>{...meta, ...extras},
      extensions: extensions,
    );
  }

  /// Encodes these capabilities in ACP v1 wire format.
  AcpJsonMap toJson() => <String, Object?>{
    if (fileSystem != null) 'fs': fileSystem!.toJson(),
    'terminal': terminal,
    if (sessionActivity) 'plan': const <String, Object?>{},
    if (sessionActivity) 'subagents': const <String, Object?>{},
    if (booleanConfigOptions ||
        sessionActivity ||
        promptSuggestions ||
        cursors ||
        rewind)
      'session': <String, Object?>{
        if (sessionActivity) 'notices': const <String, Object?>{},
        if (sessionActivity) 'compaction': const <String, Object?>{},
        if (promptSuggestions) 'promptSuggestions': const <String, Object?>{},
        if (cursors) 'cursors': const <String, Object?>{},
        if (rewind) 'rewind': const <String, Object?>{},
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

  /// Encodes these capabilities in ACP v2 wire format (object markers, no
  /// client-side `fs`/`terminal`, and `auth.terminal: {}`).
  AcpJsonMap toV2Json() => <String, Object?>{
    if (sessionActivity) 'plan': const <String, Object?>{},
    if (sessionActivity) 'subagents': const <String, Object?>{},
    if (sessionActivity || promptSuggestions || cursors || rewind)
      'session': <String, Object?>{
        if (sessionActivity) 'notices': const <String, Object?>{},
        if (sessionActivity) 'compaction': const <String, Object?>{},
        if (promptSuggestions) 'promptSuggestions': const <String, Object?>{},
        if (cursors) 'cursors': const <String, Object?>{},
        if (rewind) 'rewind': const <String, Object?>{},
      },
    if (terminalAuth)
      'auth': const <String, Object?>{'terminal': <String, Object?>{}},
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
    this.skill = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses prompt capabilities (supports both v1 booleans and v2 object markers).
  factory AcpPromptCapabilities.fromJson(AcpJsonMap json) =>
      AcpPromptCapabilities(
        image: _supportsCapability(json, 'image'),
        audio: _supportsCapability(json, 'audio'),
        embeddedContext: _supportsCapability(json, 'embeddedContext'),
        skill: _supportsCapability(json, 'skill'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'image',
          'audio',
          'embeddedContext',
          'skill',
        ]),
      );

  /// Whether image prompts are supported.
  final bool image;

  /// Whether audio prompts are supported.
  final bool audio;

  /// Whether embedded resource prompts are supported.
  final bool embeddedContext;

  /// Whether skill prompt blocks are supported (ACP v2 unstable).
  final bool skill;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Filter controlling whether `session/list` includes archived sessions
/// (unstable `sessionCapabilities.archive`).
enum AcpSessionArchiveFilter {
  /// Return only unarchived sessions (default when omitted).
  exclude('exclude'),

  /// Return both archived and unarchived sessions.
  include('include'),

  /// Return only archived sessions.
  only('only');

  const AcpSessionArchiveFilter(this.wireValue);

  /// Wire string sent in `session/list` params.
  final String wireValue;
}

/// How `systemPrompt` instructions are applied to an agent's system prompt.
enum AcpSystemPromptMode {
  /// Appends instructions after the agent's default system prompt.
  append('append'),

  /// Replaces the agent's default system prompt (requires
  /// `sessionCapabilities.systemPrompt.mode.override`).
  override('override');

  const AcpSystemPromptMode(this.wireValue);

  /// Wire string sent in `systemPrompt.mode`.
  final String wireValue;

  /// Parses a wire value, defaulting unrecognized values to [append].
  static AcpSystemPromptMode fromWire(String? value) =>
      value == 'override' ? override : append;
}

/// Optional session lifecycle operations advertised by an ACP agent.
final class AcpSessionCapabilities implements AcpExtensible {
  /// Creates session capabilities.
  const AcpSessionCapabilities({
    this.list = false,
    this.delete = false,
    this.archive = false,
    this.additionalDirectories = false,
    this.systemPrompt = false,
    this.systemPromptOverride = false,
    this.fork = false,
    this.resume = false,
    this.close = false,
    this.title = false,
    this.options = false,
    this.status = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses v1 session capabilities using capability-object presence semantics.
  factory AcpSessionCapabilities.fromJson(
    AcpJsonMap json,
  ) => AcpSessionCapabilities(
    systemPrompt: json['systemPrompt'] is Map,
    systemPromptOverride: _supportsSystemPromptOverride(json['systemPrompt']),
    list: _supportsCapability(json, 'list'),
    delete: _supportsCapability(json, 'delete'),
    archive: json['archive'] is Map,
    additionalDirectories: _supportsCapability(json, 'additionalDirectories'),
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
      'archive',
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

  /// Parses v2 `capabilities.session`. Presence of the session capability
  /// object guarantees baseline `list`, `resume`, and `close`.
  factory AcpSessionCapabilities.fromV2Json(
    AcpJsonMap json,
  ) => AcpSessionCapabilities(
    list: true,
    resume: true,
    close: true,
    delete: _supportsCapability(json, 'delete'),
    additionalDirectories: _supportsCapability(json, 'additionalDirectories'),
    systemPrompt: json['systemPrompt'] is Map,
    systemPromptOverride: _supportsSystemPromptOverride(json['systemPrompt']),
    fork: _supportsCapability(json, 'fork'),
    archive: json['archive'] is Map,
    title: _supportsCapability(json, 'title'),
    options: _supportsCapability(json, 'options'),
    status: _supportsCapability(json, 'status'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'prompt',
      'mcp',
      'list',
      'delete',
      'additionalDirectories',
      'systemPrompt',
      'fork',
      'archive',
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

  /// Whether unstable `session/archive`, `session/unarchive`, and the
  /// `session/list` `archived` filter are supported.
  final bool archive;

  /// Whether the agent accepts appended system instructions.
  final bool systemPrompt;

  /// Whether the agent supports `systemPrompt.mode = "override"`.
  final bool systemPromptOverride;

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

  /// Encodes these session capabilities.
  AcpJsonMap toJson() => <String, Object?>{
    if (list) 'list': const <String, Object?>{},
    if (delete) 'delete': const <String, Object?>{},
    if (archive) 'archive': const <String, Object?>{},
    if (additionalDirectories)
      'additionalDirectories': const <String, Object?>{},
    if (systemPrompt || systemPromptOverride)
      'systemPrompt': systemPromptOverride
          ? const <String, Object?>{
              'mode': <String, Object?>{'override': <String, Object?>{}},
            }
          : const <String, Object?>{},
    if (fork) 'fork': const <String, Object?>{},
    if (resume) 'resume': const <String, Object?>{},
    if (close) 'close': const <String, Object?>{},
    if (title) 'title': const <String, Object?>{},
    if (options) 'options': const <String, Object?>{},
    if (status) 'status': const <String, Object?>{},
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };
}

/// MCP transport capabilities advertised by an ACP agent.
final class AcpMcpCapabilities implements AcpExtensible {
  /// Creates MCP transport capabilities.
  const AcpMcpCapabilities({
    this.stdio = true,
    this.http = false,
    this.sse = false,
    this.acp = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses v1 MCP transport capabilities (`stdio` defaults to `true` in v1).
  factory AcpMcpCapabilities.fromJson(AcpJsonMap json) => AcpMcpCapabilities(
    stdio: !json.containsKey('stdio') || _supportsCapability(json, 'stdio'),
    http: _supportsCapability(json, 'http'),
    sse: _supportsCapability(json, 'sse'),
    acp: _supportsCapability(json, 'acp'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['stdio', 'http', 'sse', 'acp']),
  );

  /// Parses v2 `capabilities.session.mcp` (`stdio` is explicit in v2).
  factory AcpMcpCapabilities.fromV2Json(AcpJsonMap json) => AcpMcpCapabilities(
    stdio: _supportsCapability(json, 'stdio'),
    http: _supportsCapability(json, 'http'),
    sse: _supportsCapability(json, 'sse'),
    acp: _supportsCapability(json, 'acp'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['stdio', 'http', 'sse', 'acp']),
  );

  /// Whether stdio MCP servers are supported.
  final bool stdio;

  /// Whether MCP over HTTP is supported.
  final bool http;

  /// Whether deprecated MCP over SSE is supported.
  final bool sse;

  /// Whether MCP-over-ACP (`type: "acp"`) servers are supported.
  final bool acp;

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
    this.quota = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses v1 agent capabilities.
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
      quota: _supportsCapability(json, 'quota'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'loadSession',
        'promptCapabilities',
        'mcpCapabilities',
        'sessionCapabilities',
        'auth',
        'providers',
        'quota',
      ]),
    );
  }

  /// Parses v2 `capabilities`.
  ///
  /// Presence of `capabilities.session` guarantees baseline session methods
  /// (`loadSession`, `list`, `resume`, `close`). When [hasAuthMethods] is true,
  /// v2 requires the agent to support `auth/logout`.
  factory AcpAgentCapabilities.fromV2Json(
    AcpJsonMap json, {
    bool hasAuthMethods = false,
  }) {
    final session = AcpJson.objectField(json, 'session');
    final prompt = session == null
        ? null
        : AcpJson.objectField(session, 'prompt');
    final mcp = session == null ? null : AcpJson.objectField(session, 'mcp');
    final auth = AcpJson.objectField(json, 'auth');
    final parsedAuth = auth == null
        ? AcpAuthCapabilities(logout: hasAuthMethods)
        : AcpAuthCapabilities(
            logout: hasAuthMethods || _supportsCapability(auth, 'logout'),
            status: _supportsCapability(auth, 'status'),
            meta: AcpJson.meta(auth),
            extensions: AcpJson.extensions(auth, const ['logout', 'status']),
          );
    return AcpAgentCapabilities(
      loadSession: session != null,
      prompt: prompt == null
          ? const AcpPromptCapabilities()
          : AcpPromptCapabilities.fromJson(prompt),
      mcp: mcp == null
          ? const AcpMcpCapabilities(stdio: false)
          : AcpMcpCapabilities.fromV2Json(mcp),
      session: session == null
          ? const AcpSessionCapabilities()
          : AcpSessionCapabilities.fromV2Json(session),
      auth: parsedAuth,
      providers: _supportsCapability(json, 'providers'),
      quota: _supportsCapability(json, 'quota'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'session',
        'auth',
        'providers',
        'quota',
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

  /// Whether the unstable `quota/status` method is supported.
  final bool quota;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// An environment variable descriptor for an `env_var` authentication method.
final class AcpAuthEnvVar implements AcpExtensible {
  /// Creates an authentication environment variable descriptor.
  const AcpAuthEnvVar({
    required this.name,
    this.label,
    this.secret = true,
    this.optional = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an authentication environment variable descriptor.
  factory AcpAuthEnvVar.fromJson(AcpJsonMap json) => AcpAuthEnvVar(
    name: AcpJson.string(json, 'name') ?? '',
    label: AcpJson.string(json, 'label'),
    secret: AcpJson.boolean(json, 'secret') ?? true,
    optional: AcpJson.boolean(json, 'optional') ?? false,
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'name',
      'label',
      'secret',
      'optional',
    ]),
  );

  /// Environment variable name (for example `OPENAI_API_KEY`).
  final String name;

  /// Optional human-readable label.
  final String? label;

  /// Whether the value should be treated as a secret (defaults to `true`).
  final bool secret;

  /// Whether the variable is optional (defaults to `false`).
  final bool optional;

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
    this.vars = const <AcpAuthEnvVar>[],
    this.link,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an authentication method (supports both v1 `id` / map `env` and
  /// v2 `methodId` / list `env`, plus `env_var` auth methods).
  factory AcpAuthMethod.fromJson(AcpJsonMap json) {
    final type = AcpJson.string(json, 'type') ?? agentType;
    return AcpAuthMethod(
      id:
          AcpJson.identifier(json, 'methodId') ??
          AcpJson.identifier(json, 'id') ??
          '',
      name: AcpJson.string(json, 'name') ?? '',
      type: type,
      description: AcpJson.string(json, 'description'),
      args: type == terminalType
          ? AcpJson.strings(json['args'])
          : const <String>[],
      env: type == terminalType
          ? _parseAuthEnv(json['env'])
          : const <String, String>{},
      vars: type == envVarType
          ? List<AcpAuthEnvVar>.unmodifiable([
              for (final envVar in AcpJson.objectList(
                json['vars'],
                AcpAuthEnvVar.fromJson,
              ))
                if (envVar.name.isNotEmpty) envVar,
            ])
          : const <AcpAuthEnvVar>[],
      link: type == envVarType ? AcpJson.string(json, 'link') : null,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'id',
        'methodId',
        'name',
        'type',
        'description',
        'args',
        'env',
        'vars',
        'link',
      ]),
    );
  }

  static Map<String, String> _parseAuthEnv(Object? raw) {
    if (raw is Map) {
      final obj = AcpJson.object(raw);
      if (obj == null) return const <String, String>{};
      return Map<String, String>.unmodifiable(<String, String>{
        for (final entry in obj.entries)
          if (entry.value is String) entry.key: entry.value! as String,
      });
    }
    if (raw is List) {
      final result = <String, String>{};
      for (final item in raw) {
        final obj = AcpJson.object(item);
        if (obj == null) continue;
        final name = AcpJson.string(obj, 'name');
        final value = AcpJson.string(obj, 'value');
        if (name != null && name.isNotEmpty && value != null) {
          result[name] = value;
        }
      }
      return Map<String, String>.unmodifiable(result);
    }
    return const <String, String>{};
  }

  /// Default method type: the agent runs the login flow after `authenticate`.
  static const agentType = 'agent';

  /// The client reruns the agent program interactively with [args] and [env].
  static const terminalType = 'terminal';

  /// The client prompts for environment variables and injects them on spawn.
  /// Never pass an `env_var` method id to `authenticate` or `auth/login`.
  static const envVarType = 'env_var';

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

  /// Environment variables required by an `env_var` authentication method.
  final List<AcpAuthEnvVar> vars;

  /// Optional documentation or key-creation URL for an `env_var` method.
  final String? link;

  static final _linkWhitespaceOrControlPattern = RegExp(
    r'[\u0000-\u001F\u007F\s]',
  );

  /// Validated `https://` URI parsed from [link] (without userInfo or
  /// whitespace/control characters), or `null`.
  Uri? get validatedLink {
    final raw = link?.trim();
    if (raw == null ||
        raw.isEmpty ||
        _linkWhitespaceOrControlPattern.hasMatch(raw)) {
      return null;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri;
  }

  /// Whether the client completes this method by calling `authenticate`.
  bool get isAgent => type == agentType;

  /// Whether the client completes this method in an interactive terminal.
  bool get isTerminal => type == terminalType;

  /// Whether the client completes this method by injecting environment
  /// variables on spawn.
  bool get isEnvVar => type == envVarType;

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
    this.isV2 = false,
    this.agentInfo,
    this.agentCapabilities = const AcpAgentCapabilities(),
    this.authMethods = const <AcpAuthMethod>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an initialization result, detecting ACP v2 strictly via presence
  /// of an object `info` field (`response['info'] is Map`).
  factory AcpInitializeResult.fromJson(AcpJsonMap json) {
    final v2Info = AcpJson.objectField(json, 'info');
    final isV2 = v2Info != null;
    final v1Info = AcpJson.objectField(json, 'agentInfo');
    final rawInfo = v2Info ?? v1Info;
    final authMethods = AcpJson.objectList(
      json['authMethods'],
      AcpAuthMethod.fromJson,
    );
    final AcpAgentCapabilities agentCapabilities;
    if (isV2) {
      final v2Caps = AcpJson.objectField(json, 'capabilities');
      agentCapabilities = v2Caps == null
          ? AcpAgentCapabilities(
              auth: AcpAuthCapabilities(logout: authMethods.isNotEmpty),
            )
          : AcpAgentCapabilities.fromV2Json(
              v2Caps,
              hasAuthMethods: authMethods.isNotEmpty,
            );
    } else {
      final v1Caps = AcpJson.objectField(json, 'agentCapabilities');
      agentCapabilities = v1Caps == null
          ? const AcpAgentCapabilities()
          : AcpAgentCapabilities.fromJson(v1Caps);
    }
    return AcpInitializeResult(
      protocolVersion: AcpJson.integer(json, 'protocolVersion') ?? 0,
      isV2: isV2,
      agentInfo: rawInfo == null ? null : AcpImplementation.fromJson(rawInfo),
      agentCapabilities: agentCapabilities,
      authMethods: authMethods,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'protocolVersion',
        'info',
        'agentInfo',
        'capabilities',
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
      final fallback = AcpJson.objectField(extensions, 'agentInfo');
      final name =
          agentInfo?.name ?? AcpJson.string(fallback ?? const {}, 'name');
      final minimum = name == null ? null : kAgentAcpSteeringMinVersions[name];
      if (minimum == null) return true;
      final version = agentInfo?.version ?? fallback?['version'];
      return version is String &&
          parseAgentVersion(version) == version &&
          compareAgentVersions(version, minimum) >= 0;
    }
    return false;
  }

  /// Whether this adapter supports native mid-turn steering, either through
  /// `_session/steering` or ACP v2 concurrent `session/prompt`.
  bool get supportsNativeSteering => supportsSteering || isV2;

  /// Negotiated ACP major version.
  final int protocolVersion;

  /// Whether the agent negotiated ACP v2 wire format (`info` object present).
  final bool isV2;

  /// Agent implementation identity (`info` in v2, `agentInfo` in v1).
  final AcpImplementation? agentInfo;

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
@immutable
final class AcpSessionInfo implements AcpExtensible {
  /// Creates session information.
  const AcpSessionInfo({
    required this.sessionId,
    required this.cwd,
    this.additionalDirectories = const <String>[],
    this.title,
    this.updatedAt,
    this.archived,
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
    archived: AcpJson.boolean(json, 'archived'),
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
      'archived',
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

  /// Whether this session is archived, or `null` when not reported by the
  /// agent (unstable `sessionCapabilities.archive`).
  final bool? archived;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  /// Encodes this session summary.
  AcpJsonMap toJson() => <String, Object?>{
    'sessionId': sessionId,
    'cwd': cwd,
    if (additionalDirectories.isNotEmpty)
      'additionalDirectories': additionalDirectories,
    if (title != null) 'title': title,
    if (updatedAt != null) 'updatedAt': updatedAt,
    if (archived != null) 'archived': archived,
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };

  /// Returns a copy with selected fields replaced.
  AcpSessionInfo copyWith({
    String? sessionId,
    String? cwd,
    List<String>? additionalDirectories,
    String? title,
    bool clearTitle = false,
    Object? updatedAt,
    bool clearUpdatedAt = false,
    bool? archived,
    bool clearArchived = false,
    AcpJsonMap? meta,
    AcpJsonMap? extensions,
  }) => AcpSessionInfo(
    sessionId: sessionId ?? this.sessionId,
    cwd: cwd ?? this.cwd,
    additionalDirectories: additionalDirectories ?? this.additionalDirectories,
    title: clearTitle ? null : (title ?? this.title),
    updatedAt: clearUpdatedAt ? null : (updatedAt ?? this.updatedAt),
    archived: clearArchived ? null : (archived ?? this.archived),
    meta: meta ?? this.meta,
    extensions: extensions ?? this.extensions,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionInfo &&
          sessionId == other.sessionId &&
          cwd == other.cwd &&
          const ListEquality<String>().equals(
            additionalDirectories,
            other.additionalDirectories,
          ) &&
          title == other.title &&
          updatedAt == other.updatedAt &&
          archived == other.archived &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    sessionId,
    cwd,
    const ListEquality<String>().hash(additionalDirectories),
    title,
    updatedAt,
    archived,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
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

  /// Parses a configuration value group (supports v2 `groupId` and v1 `group`).
  factory AcpConfigValueGroup.fromJson(AcpJsonMap json) => AcpConfigValueGroup(
    id:
        AcpJson.identifier(json, 'groupId') ??
        AcpJson.identifier(json, 'group') ??
        '',
    name: AcpJson.string(json, 'name') ?? '',
    options: AcpJson.objectList(json['options'], AcpConfigValue.fromJson),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'group',
      'groupId',
      'name',
      'options',
    ]),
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

  /// Parses a select configuration option (supports v2 `configId`/`groupId`
  /// and v1 `id`/`group`).
  factory AcpSelectConfigOption.fromJson(AcpJsonMap json) {
    final options = <AcpConfigValue>[];
    final groups = <AcpConfigValueGroup>[];
    for (final item in AcpJson.listField(json, 'options') ?? const []) {
      final option = AcpJson.object(item);
      if (option == null) continue;
      if (option.containsKey('groupId') || option.containsKey('group')) {
        groups.add(AcpConfigValueGroup.fromJson(option));
      } else {
        options.add(AcpConfigValue.fromJson(option));
      }
    }
    return AcpSelectConfigOption(
      id:
          AcpJson.identifier(json, 'configId') ??
          AcpJson.identifier(json, 'id') ??
          '',
      name: AcpJson.string(json, 'name') ?? '',
      currentValue: AcpJson.identifier(json, 'currentValue') ?? '',
      options: List<AcpConfigValue>.unmodifiable(options),
      groups: List<AcpConfigValueGroup>.unmodifiable(groups),
      description: AcpJson.string(json, 'description'),
      category: AcpJson.string(json, 'category'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'id',
        'configId',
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

  /// This option with [value] selected.
  AcpSelectConfigOption withCurrentValue(String value) => AcpSelectConfigOption(
    id: id,
    name: name,
    currentValue: value,
    options: options,
    groups: groups,
    description: description,
    category: category,
    meta: meta,
    extensions: extensions,
  );

  /// Whether [value] is one of this option's choices.
  bool offers(String value) =>
      options.any((option) => option.value == value) ||
      groups.any(
        (group) => group.options.any((option) => option.value == value),
      );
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

  /// Parses a boolean configuration option (supports v2 `configId` and v1 `id`).
  factory AcpBooleanConfigOption.fromJson(AcpJsonMap json) =>
      AcpBooleanConfigOption(
        id:
            AcpJson.identifier(json, 'configId') ??
            AcpJson.identifier(json, 'id') ??
            '',
        name: AcpJson.string(json, 'name') ?? '',
        currentValue: AcpJson.boolean(json, 'currentValue') ?? false,
        description: AcpJson.string(json, 'description'),
        category: AcpJson.string(json, 'category'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'id',
          'configId',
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

  /// Returns a copy with [currentValue] replaced by [value].
  AcpBooleanConfigOption withCurrentValue(bool value) => AcpBooleanConfigOption(
    id: id,
    name: name,
    currentValue: value,
    description: description,
    category: category,
    meta: meta,
    extensions: extensions,
  );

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
        id:
            AcpJson.identifier(json, 'configId') ??
            AcpJson.identifier(json, 'id') ??
            '',
        name: AcpJson.string(json, 'name') ?? '',
        type: AcpJson.string(json, 'type') ?? 'unknown',
        raw: AcpJson.immutableObject(json),
        description: AcpJson.string(json, 'description'),
        category: AcpJson.string(json, 'category'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'id',
          'configId',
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
    this.isReplay = false,
    this.modes,
    this.models,
    this.configOptions = const <AcpSessionConfigOption>[],
    this.hasConfigOptions = false,
    this.availableCommands,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session setup result.
  factory AcpSessionSetupResult.fromJson(
    AcpJsonMap json, {
    bool isReplay = false,
  }) {
    final modes = AcpJson.objectField(json, 'modes');
    final meta = AcpJson.meta(json);
    final models =
        AcpJson.objectField(json, 'models') ??
        AcpJson.objectField(json, 'modelState') ??
        (AcpJson.listField(json, 'models') == null ? null : json);
    return AcpSessionSetupResult(
      isReplay: isReplay,
      sessionId: AcpJson.identifier(json, 'sessionId'),
      modes: modes == null
          ? _modeStateFromProviderMeta(meta)
          : AcpSessionModeState.fromJson(modes),
      models: models == null ? null : AcpModelState.fromJson(models),
      configOptions: AcpJson.objectList(
        json['configOptions'],
        AcpSessionConfigOption.fromJson,
      ),
      hasConfigOptions: json['configOptions'] is List,
      availableCommands: json['availableCommands'] is List
          ? AcpJson.objectList(
              json['availableCommands'],
              AcpAvailableCommand.fromJson,
            )
          : null,
      meta: meta,
      extensions: AcpJson.extensions(json, const [
        'sessionId',
        'modes',
        'models',
        'modelState',
        'configOptions',
        'availableCommands',
      ]),
    );
  }

  /// New session identifier, when the operation creates one.
  final String? sessionId;

  /// Whether this setup was replayed from the bridge's history.
  final bool isReplay;

  /// Legacy mode state.
  final AcpSessionModeState? modes;

  /// Legacy model state.
  final AcpModelState? models;

  /// Generic session configuration options.
  final List<AcpSessionConfigOption> configOptions;

  /// Whether `configOptions` was explicitly present in the payload (including
  /// an explicit empty list `[]` that clears previously advertised options).
  final bool hasConfigOptions;

  /// Available slash commands returned on v2 session setup responses, or `null`
  /// when omitted.
  final List<AcpAvailableCommand>? availableCommands;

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
  /// The active turn accepted the input natively.
  injected,

  /// The active turn was interrupted with `session/cancel` and the message
  /// was promoted to dispatch immediately next.
  interrupted,

  /// The input was not consumed and can be sent normally.
  declined,
}

/// Wire result of a `_session/steering` request.
@immutable
final class AcpSteeringResult {
  /// Creates a steering result.
  const AcpSteeringResult(this.outcome, {this.unsupported = false});

  /// Parsed steering outcome.
  final AcpSteeringOutcome outcome;

  /// Whether the agent reported that the active backend does not support
  /// `_session/steering` (for example `reason: "unsupported"`), so the caller
  /// can fall back to interrupting the active turn.
  final bool unsupported;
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

  /// The turn ended with an error (ACP v2 `state_update`).
  static const error = AcpStopReason('error');

  /// The prompt was acknowledged asynchronously (ACP v2 `session/prompt` ack)
  /// and will report its final stop reason on `state_update: idle`.
  static const pending = AcpStopReason('pending');
}

/// Token usage reported for a completed prompt turn, `state_update`, or
/// subagent idle state.
@immutable
final class AcpTokenUsage implements AcpExtensible {
  /// Creates token usage counts.
  const AcpTokenUsage({
    required this.totalTokens,
    required this.inputTokens,
    required this.outputTokens,
    this.thoughtTokens,
    this.cachedReadTokens,
    this.cachedWriteTokens,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses token usage, defaulting missing required counts to `0`.
  factory AcpTokenUsage.fromJson(AcpJsonMap json) => AcpTokenUsage(
    totalTokens: AcpJson.integer(json, 'totalTokens') ?? 0,
    inputTokens: AcpJson.integer(json, 'inputTokens') ?? 0,
    outputTokens: AcpJson.integer(json, 'outputTokens') ?? 0,
    thoughtTokens: AcpJson.integer(json, 'thoughtTokens'),
    cachedReadTokens: AcpJson.integer(json, 'cachedReadTokens'),
    cachedWriteTokens: AcpJson.integer(json, 'cachedWriteTokens'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'totalTokens',
      'inputTokens',
      'outputTokens',
      'thoughtTokens',
      'cachedReadTokens',
      'cachedWriteTokens',
    ]),
  );

  /// Parses token usage, returning `null` when any required non-negative count
  /// (`totalTokens`, `inputTokens`, `outputTokens`) is missing or malformed.
  static AcpTokenUsage? tryFromJson(Object? raw) {
    final json = AcpJson.object(raw);
    if (json == null) return null;
    final total = _nonNegativeInt(json, 'totalTokens');
    final input = _nonNegativeInt(json, 'inputTokens');
    final output = _nonNegativeInt(json, 'outputTokens');
    if (total == null || input == null || output == null) return null;
    return AcpTokenUsage(
      totalTokens: total,
      inputTokens: input,
      outputTokens: output,
      thoughtTokens: _nonNegativeInt(json, 'thoughtTokens'),
      cachedReadTokens: _nonNegativeInt(json, 'cachedReadTokens'),
      cachedWriteTokens: _nonNegativeInt(json, 'cachedWriteTokens'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'totalTokens',
        'inputTokens',
        'outputTokens',
        'thoughtTokens',
        'cachedReadTokens',
        'cachedWriteTokens',
      ]),
    );
  }

  /// Total tokens consumed in the turn.
  final int totalTokens;

  /// Input prompt tokens.
  final int inputTokens;

  /// Output completion tokens.
  final int outputTokens;

  /// Optional reasoning/thought tokens.
  final int? thoughtTokens;

  /// Optional tokens read from prompt cache.
  final int? cachedReadTokens;

  /// Optional tokens written to prompt cache.
  final int? cachedWriteTokens;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  /// Encodes this token usage summary.
  AcpJsonMap toJson() => <String, Object?>{
    'totalTokens': totalTokens,
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    if (thoughtTokens != null) 'thoughtTokens': thoughtTokens,
    if (cachedReadTokens != null) 'cachedReadTokens': cachedReadTokens,
    if (cachedWriteTokens != null) 'cachedWriteTokens': cachedWriteTokens,
    if (meta.isNotEmpty) '_meta': meta,
    ...extensions,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpTokenUsage &&
          totalTokens == other.totalTokens &&
          inputTokens == other.inputTokens &&
          outputTokens == other.outputTokens &&
          thoughtTokens == other.thoughtTokens &&
          cachedReadTokens == other.cachedReadTokens &&
          cachedWriteTokens == other.cachedWriteTokens &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    totalTokens,
    inputTokens,
    outputTokens,
    thoughtTokens,
    cachedReadTokens,
    cachedWriteTokens,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// Result of a prompt turn (blocking in v1, async insertion ack in v2).
final class AcpPromptResult implements AcpExtensible {
  /// Creates a prompt result.
  const AcpPromptResult({
    required this.stopReason,
    this.isAsyncAck = false,
    this.messageId,
    this.usage,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a prompt result.
  ///
  /// When [isV2] is true and `stopReason` is absent, `session/prompt` returned
  /// an immediate insertion acknowledgement (`{messageId}` in beta.4 or `{}` in
  /// alpha.3) rather than waiting for the turn to settle. When a v2 agent
  /// answers synchronously with a `stopReason`, [isAsyncAck] is `false` so the
  /// turn completes immediately.
  factory AcpPromptResult.fromJson(AcpJsonMap json, {bool isV2 = false}) {
    final rawStopReason = AcpJson.string(json, 'stopReason');
    final hasStopReason = rawStopReason != null && rawStopReason.isNotEmpty;
    final isAsyncAck = isV2 && !hasStopReason;
    return AcpPromptResult(
      stopReason: AcpStopReason(
        hasStopReason
            ? rawStopReason
            : (isAsyncAck ? AcpStopReason.pending.value : 'unknown'),
      ),
      isAsyncAck: isAsyncAck,
      messageId: AcpJson.identifier(json, 'messageId'),
      usage: AcpTokenUsage.tryFromJson(json['usage']),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'stopReason',
        'messageId',
        'usage',
      ]),
    );
  }

  /// Why the prompt turn stopped, or [AcpStopReason.pending] for a v2 async
  /// prompt acknowledgement.
  final AcpStopReason stopReason;

  /// Whether this result is an ACP v2 asynchronous prompt acknowledgement
  /// whose completion will arrive via `state_update: idle`.
  final bool isAsyncAck;

  /// Inserted user message identifier returned by ACP v2 `session/prompt`.
  final String? messageId;

  /// Optional per-turn token usage summary reported with the prompt result.
  final AcpTokenUsage? usage;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

bool _supportsCapability(AcpJsonMap json, String key) =>
    json.containsKey(key) && json[key] != null && json[key] != false;

bool _supportsSystemPromptOverride(Object? value) {
  if (value is! Map) return false;
  final mode = value['mode'];
  return mode is Map && mode['override'] is Map;
}

int? _nonNegativeInt(AcpJsonMap json, String key) {
  final value = AcpJson.integer(json, key);
  return value != null && value >= 0 ? value : null;
}

Object? _timestampValue(Object? value) =>
    value is String || value is int ? value : null;
