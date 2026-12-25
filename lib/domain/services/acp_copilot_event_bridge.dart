/// Copilot CLI `github.com/copilot/sessionEvent` extension bridge.
///
/// Opts into Copilot's session events during `initialize`, correlates
/// subagent deltas and tool calls onto synthetic `copilot-task:<toolCallId>`
/// child sessions, enriches flattened search/MCP tool calls, synthesizes
/// `compaction_update` records, and forwards foreground turn and routing signals.
///
/// Provider-supplied payloads may contain user/code text and are never logged.
library;

import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/acp_content.dart';
import '../models/acp_json.dart';
import '../models/acp_protocol.dart';
import '../models/acp_provider.dart';
import '../models/acp_updates.dart';
import 'acp_json_rpc_connection.dart';

/// Copilot ACP `_meta` namespace.
const String kAcpCopilotNamespace = 'github.com/copilot';

/// Copilot extension notification method.
const String kAcpCopilotSessionEventMethod = 'github.com/copilot/sessionEvent';

/// Prefix for synthetic child sessions representing Copilot subagent tasks.
const String kAcpCopilotTaskSessionPrefix = 'copilot-task:';

/// Copilot session events requested via `clientCapabilities._meta`.
const List<String> kAcpCopilotSubscribedEvents = <String>[
  'subagent.started',
  'subagent.completed',
  'subagent.failed',
  'assistant.message_delta',
  'assistant.reasoning_delta',
  'session.compaction_complete',
  'session.auto_mode_resolved',
  'session.fusion_resolved',
  'assistant.fusion_phase_started',
  'assistant.turn_start',
  'assistant.idle',
  'tool.execution_start',
];

const Set<String> _kKnownCopilotAgentNames = <String>{
  'copilot',
  'copilot-cli',
  'github-copilot',
  'github-copilot-cli',
  'github copilot',
  'github copilot cli',
  '@github/copilot',
  '@github/copilot-cli',
};

/// Whether [providerId] or [agentInfo] identifies GitHub Copilot CLI.
bool isAcpCopilotProvider({String? providerId, AcpImplementation? agentInfo}) {
  if (providerId == AcpBuiltinProviderIds.copilotCli) return true;
  final name = agentInfo?.name.trim().toLowerCase() ?? '';
  return _kKnownCopilotAgentNames.contains(name);
}

/// `_meta` extras passed to `clientCapabilities.withMetaExtras(...)` when
/// initializing a Copilot CLI connection.
AcpJsonMap acpCopilotInitializeMetaExtras() => const <String, Object?>{
  kAcpCopilotNamespace: <String, Object?>{
    'events': kAcpCopilotSubscribedEvents,
  },
};

/// Foreground work state reported by root-session Copilot turn events.
enum AcpCopilotForegroundSignal {
  /// Root assistant turn started (`assistant.turn_start`).
  running,

  /// Root assistant turn settled (`assistant.idle`).
  idle,
}

/// Output produced by [AcpCopilotEventBridge.handleExtensionNotification].
@immutable
final class AcpCopilotEventResult {
  /// Creates an event result.
  const AcpCopilotEventResult({
    this.synthesizedUpdates = const <AcpSessionNotification>[],
    this.endedChildSessionIds = const <String>[],
    this.foregroundSessionId,
    this.foregroundSignal,
    this.fusionModelId,
  });

  /// Empty result when an event only updated internal correlation state or
  /// was ignored.
  static const empty = AcpCopilotEventResult();

  /// Synthesized ACP `session/update` notifications (such as `subagent_update`
  /// or `compaction_update`) to route through the normal session update path.
  final List<AcpSessionNotification> synthesizedUpdates;

  /// Synthetic `copilot-task:*` child session IDs that completed or failed in
  /// this event so callers can drop any per-session tracker state for them.
  final List<String> endedChildSessionIds;

  /// Root session id associated with [foregroundSignal] or [fusionModelId].
  final String? foregroundSessionId;

  /// Foreground turn liveness signal, when present.
  final AcpCopilotForegroundSignal? foregroundSignal;

  /// Concrete model chosen for the foreground Fusion turn or phase.
  final String? fusionModelId;
}

final class _PendingCopilotDelta {
  const _PendingCopilotDelta({
    required this.sessionId,
    required this.kind,
    required this.text,
    required this.task,
    required this.createdAt,
    this.messageId,
  });

  final String sessionId;
  final String kind;
  final String text;
  final String task;
  final DateTime createdAt;
  final String? messageId;
}

final class _CopilotToolHint {
  const _CopilotToolHint({
    this.mcpServerName,
    this.mcpToolName,
    this.isSearch = false,
    this.task,
  });

  final String? mcpServerName;
  final String? mcpToolName;
  final bool isSearch;
  final String? task;
}

/// Translates Copilot CLI `github.com/copilot/sessionEvent` extension
/// notifications and enriches/routes matching `session/update` notifications.
final class AcpCopilotEventBridge {
  /// Creates a Copilot event bridge.
  AcpCopilotEventBridge({
    DateTime Function() clock = DateTime.now,
    Duration pendingDeltaTtl = defaultPendingDeltaTtl,
    Iterable<String> knownCompactions = const <String>[],
  }) : _clock = clock,
       _pendingDeltaTtl = pendingDeltaTtl {
    // A conversation from before a restart has some of them already.
    for (final id in knownCompactions) {
      if (!id.startsWith(_compactionPrefix)) continue;
      final number = int.tryParse(id.substring(_compactionPrefix.length)) ?? 0;
      if (number > _compactionCounter) _compactionCounter = number;
    }
  }

  static const _compactionPrefix = 'copilot-compaction-';

  /// Default expiry for buffered subagent deltas awaiting correlation.
  static const Duration defaultPendingDeltaTtl = Duration(seconds: 5);

  static const _maxTrackedAgents = 256;
  static const _maxPendingDeltas = 64;
  static const _maxTrackedTools = 256;
  static const _searchToolNames = <String>{'glob', 'grep', 'rg'};

  final DateTime Function() _clock;
  final Duration _pendingDeltaTtl;
  final LinkedHashMap<String, String> _taskByAgentId =
      LinkedHashMap<String, String>();
  final LinkedHashSet<String> _activeTasks = LinkedHashSet<String>();
  final List<_PendingCopilotDelta> _pendingDeltas = <_PendingCopilotDelta>[];
  final LinkedHashMap<String, _CopilotToolHint> _toolHints =
      LinkedHashMap<String, _CopilotToolHint>();
  var _compactionCounter = 0;

  // The CLI uses different turn IDs for routing and generation. Hold at
  // most one early resolution for the next foreground start on this session.
  ({String sessionId, String modelId, DateTime receivedAt})? _pendingFusion;
  static const _fusionStartWindow = Duration(seconds: 5);
  DateTime? _lastForegroundIdle;

  // Compare timestamps from the same provider only. Host and client clocks
  // can disagree, especially across SSH.
  static DateTime? _eventTime(AcpJsonMap params) {
    final stamp = AcpJson.identifier(params, 'timestamp');
    return stamp == null ? null : DateTime.tryParse(stamp);
  }

  /// A prompt dispatched here will report its own routing decision.
  void discardPendingFusion() => _pendingFusion = null;

  /// Whether [error] is a Copilot `-32603` dead-session / lock-timeout error
  /// requiring session recovery (process restart).
  static bool isDeadSessionError(AcpRemoteException error) {
    if (error.code != -32603) return false;
    final candidates = <String>[
      error.message,
      if (error.data is String) error.data! as String,
      if (error.data is Map)
        ...[
          (error.data! as Map)['details'],
          (error.data! as Map)['detail'],
          (error.data! as Map)['message'],
        ].whereType<String>(),
    ];
    for (final raw in candidates) {
      final lower = raw.toLowerCase();
      if (lower.contains(
            'session event delivery failed: session not found: ',
          ) ||
          lower.contains(
            'session lock unavailable during is_session_generation_current: acquisition timed out',
          )) {
        return true;
      }
    }
    return false;
  }

  /// Processes one extension notification from `AcpClient.extensionNotifications`.
  /// For an idle [rootSessionId], wait for a foreground start before
  /// publishing a routing decision.
  AcpCopilotEventResult handleExtensionNotification(
    AcpExtensionNotification notification, {
    String? rootSessionId,
    bool idle = false,
  }) {
    if (notification.method != kAcpCopilotSessionEventMethod) {
      return AcpCopilotEventResult.empty;
    }
    final params = AcpJson.object(notification.params);
    if (params == null) return AcpCopilotEventResult.empty;
    final sessionId = AcpJson.identifier(params, 'sessionId');
    final type = AcpJson.string(params, 'type');
    if (sessionId == null ||
        sessionId.isEmpty ||
        type == null ||
        type.isEmpty) {
      return AcpCopilotEventResult.empty;
    }
    final agentId = AcpJson.identifier(params, 'agentId');
    final data =
        AcpJson.objectField(params, 'data') ?? const <String, Object?>{};

    switch (type) {
      case 'subagent.started':
        return _onSubagentStarted(
          sessionId: sessionId,
          agentId: agentId,
          data: data,
          isReplay: notification.isReplay,
        );
      case 'subagent.completed':
      case 'subagent.failed':
        return _onSubagentEnded(
          sessionId: sessionId,
          agentId: agentId,
          data: data,
          failed: type == 'subagent.failed',
          isReplay: notification.isReplay,
        );
      case 'assistant.message_delta':
      case 'assistant.reasoning_delta':
        _onAssistantDelta(
          sessionId: sessionId,
          type: type,
          agentId: agentId,
          data: data,
        );
        return AcpCopilotEventResult.empty;
      case 'tool.execution_start':
        _onToolExecutionStart(agentId: agentId, data: data);
        return AcpCopilotEventResult.empty;
      case 'session.compaction_complete':
        return _onCompactionComplete(
          sessionId: sessionId,
          agentId: agentId,
          data: data,
          isReplay: notification.isReplay,
        );
      case 'session.auto_mode_resolved':
      case 'session.fusion_resolved':
      case 'assistant.fusion_phase_started':
        if (notification.isReplay ||
            params['agentId'] != null ||
            data['parentToolCallId'] != null) {
          return AcpCopilotEventResult.empty;
        }
        // A route also lists possible fallback and follow-up models. Only
        // report the primary pick and phases that actually start.
        final field = switch (type) {
          'session.auto_mode_resolved' => 'chosenModel',
          'session.fusion_resolved' => 'primaryModel',
          _ => 'model',
        };
        final model = AcpJson.identifier(data, field)?.trim();
        if (model == null ||
            model.isEmpty ||
            model.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
          return AcpCopilotEventResult.empty;
        }
        if (rootSessionId != null && rootSessionId != sessionId) {
          return AcpCopilotEventResult.empty;
        }
        final lastIdle = _lastForegroundIdle;
        if (lastIdle != null &&
            (_eventTime(params)?.isBefore(lastIdle) ?? false)) {
          return AcpCopilotEventResult.empty;
        }
        if (idle) {
          // A phase belongs to an existing run and cannot start a new one.
          if (type != 'assistant.fusion_phase_started') {
            _pendingFusion = (
              sessionId: sessionId,
              modelId: model,
              receivedAt: _clock(),
            );
          }
          return AcpCopilotEventResult.empty;
        }
        return AcpCopilotEventResult(
          foregroundSessionId: sessionId,
          fusionModelId: model,
        );
      case 'assistant.turn_start':
      case 'assistant.idle':
        if (notification.isReplay ||
            (agentId != null && agentId.isNotEmpty) ||
            (rootSessionId != null && rootSessionId != sessionId)) {
          return AcpCopilotEventResult.empty;
        }
        final pending = _pendingFusion;
        final running = type == 'assistant.turn_start';
        if (!running) _lastForegroundIdle = _eventTime(params);
        String? earlyPick;
        if (pending != null && pending.sessionId == sessionId) {
          discardPendingFusion();
          if (running &&
              idle &&
              _clock().difference(pending.receivedAt) < _fusionStartWindow) {
            earlyPick = pending.modelId;
          }
        }
        if (data['aborted'] == true) return AcpCopilotEventResult.empty;
        return AcpCopilotEventResult(
          foregroundSessionId: sessionId,
          fusionModelId: earlyPick,
          foregroundSignal: running
              ? AcpCopilotForegroundSignal.running
              : AcpCopilotForegroundSignal.idle,
        );
      default:
        return AcpCopilotEventResult.empty;
    }
  }

  /// Transforms an incoming `session/update` notification using buffered
  /// Copilot subagent delta and tool execution hints.
  AcpSessionNotification transformSessionNotification(
    AcpSessionNotification notification,
  ) {
    final update = notification.update;
    if (update is AcpContentChunkUpdate &&
        (update.kind == 'agent_message_chunk' ||
            update.kind == 'agent_thought_chunk')) {
      return _transformContentChunk(notification, update);
    }
    if (update is AcpToolCallUpdate) {
      return _transformToolCall(notification, update);
    }
    return notification;
  }

  /// Whether a subagent has started and not ended.
  bool get hasActiveTasks => _activeTasks.isNotEmpty;

  /// Clears all correlation state (for example on reconnect/dispose).
  void reset() {
    discardPendingFusion();
    _lastForegroundIdle = null;
    _taskByAgentId.clear();
    _activeTasks.clear();
    _pendingDeltas.clear();
    _toolHints.clear();
  }

  AcpCopilotEventResult _onSubagentStarted({
    required String sessionId,
    required String? agentId,
    required AcpJsonMap data,
    required bool isReplay,
  }) {
    final toolCallId = AcpJson.identifier(data, 'toolCallId');
    if (toolCallId == null || toolCallId.isEmpty) {
      return AcpCopilotEventResult.empty;
    }
    _addBoundedSet(_activeTasks, toolCallId, _maxTrackedAgents);
    if (agentId != null && agentId.isNotEmpty) {
      _putBounded(_taskByAgentId, agentId, toolCallId, _maxTrackedAgents);
    }
    final title =
        AcpJson.string(data, 'agentDisplayName') ??
        AcpJson.string(data, 'agentName') ??
        AcpJson.string(data, 'title');
    final description = AcpJson.string(data, 'description');
    final model =
        AcpJson.string(data, 'modelName') ??
        AcpJson.string(data, 'model') ??
        AcpJson.string(data, 'modelId');
    final prompt = AcpJson.string(data, 'prompt');
    final childSessionId = '$kAcpCopilotTaskSessionPrefix$toolCallId';
    return AcpCopilotEventResult(
      synthesizedUpdates: <AcpSessionNotification>[
        AcpSessionNotification(
          sessionId: sessionId,
          isReplay: isReplay,
          update: AcpActivityUpdate(<String, Object?>{
            'sessionUpdate': 'subagent_update',
            'sessionId': childSessionId,
            'state': const <String, Object?>{'state': 'running'},
            if (title != null && title.trim().isNotEmpty) 'title': title,
            if (description != null && description.trim().isNotEmpty)
              'description': description,
            if (model != null && model.trim().isNotEmpty) 'model': model,
          }),
        ),
        if (prompt != null && prompt.trim().isNotEmpty)
          AcpSessionNotification(
            sessionId: childSessionId,
            isReplay: isReplay,
            update: AcpActivityUpdate(<String, Object?>{
              'sessionUpdate': 'session_message',
              'messageId': 'copilot-prompt:$toolCallId',
              'senderSessionId': sessionId,
              'recipientSessionId': childSessionId,
              'content': <Object?>[
                <String, Object?>{'type': 'text', 'text': prompt},
              ],
            }),
          ),
      ],
    );
  }

  AcpCopilotEventResult _onSubagentEnded({
    required String sessionId,
    required String? agentId,
    required AcpJsonMap data,
    required bool failed,
    required bool isReplay,
  }) {
    final mappedTask = agentId != null ? _taskByAgentId.remove(agentId) : null;
    final toolCallId = AcpJson.identifier(data, 'toolCallId') ?? mappedTask;
    if (toolCallId == null || toolCallId.isEmpty) {
      return AcpCopilotEventResult.empty;
    }
    _activeTasks.remove(toolCallId);
    _taskByAgentId.removeWhere((_, task) => task == toolCallId);
    _pendingDeltas.removeWhere((delta) => delta.task == toolCallId);
    final errorText = AcpJson.string(data, 'error');
    final childSessionId = '$kAcpCopilotTaskSessionPrefix$toolCallId';
    return AcpCopilotEventResult(
      endedChildSessionIds: <String>[childSessionId],
      synthesizedUpdates: <AcpSessionNotification>[
        AcpSessionNotification(
          sessionId: sessionId,
          isReplay: isReplay,
          update: AcpActivityUpdate(<String, Object?>{
            'sessionUpdate': 'subagent_update',
            'sessionId': childSessionId,
            'state': <String, Object?>{
              'state': 'idle',
              'stopReason': failed ? 'error' : 'end_turn',
            },
            'status': failed ? 'failed' : 'completed',
            if (errorText != null && errorText.trim().isNotEmpty)
              'result': errorText,
          }),
        ),
      ],
    );
  }

  void _onAssistantDelta({
    required String sessionId,
    required String type,
    required String? agentId,
    required AcpJsonMap data,
  }) {
    final now = _clock();
    _pruneExpiredDeltas(now);
    final deltaText = AcpJson.string(data, 'deltaContent');
    if (deltaText == null) return;
    final task =
        AcpJson.identifier(data, 'parentToolCallId') ??
        (agentId != null ? _taskByAgentId[agentId] : null);
    if (task == null || task.isEmpty || !_activeTasks.contains(task)) return;
    final messageId = AcpJson.identifier(data, 'messageId');
    if (_pendingDeltas.length >= _maxPendingDeltas) {
      _pendingDeltas.removeAt(0);
    }
    _pendingDeltas.add(
      _PendingCopilotDelta(
        sessionId: sessionId,
        kind: type,
        text: deltaText,
        task: task,
        createdAt: now,
        messageId: messageId,
      ),
    );
  }

  void _onToolExecutionStart({
    required String? agentId,
    required AcpJsonMap data,
  }) {
    final toolCallId = AcpJson.identifier(data, 'toolCallId');
    if (toolCallId == null || toolCallId.isEmpty) return;
    final mcpServerName = AcpJson.string(data, 'mcpServerName');
    final mcpToolName = AcpJson.string(data, 'mcpToolName');
    final hasMcp =
        mcpServerName != null &&
        mcpServerName.isNotEmpty &&
        mcpToolName != null &&
        mcpToolName.isNotEmpty;
    final toolName = AcpJson.string(data, 'toolName')?.toLowerCase();
    final isSearch = toolName != null && _searchToolNames.contains(toolName);
    final task =
        AcpJson.identifier(data, 'parentToolCallId') ??
        (agentId != null ? _taskByAgentId[agentId] : null);
    if (!hasMcp && !isSearch && (task == null || task.isEmpty)) return;
    _putBounded(
      _toolHints,
      toolCallId,
      _CopilotToolHint(
        mcpServerName: hasMcp ? mcpServerName : null,
        mcpToolName: hasMcp ? mcpToolName : null,
        isSearch: isSearch,
        task: task,
      ),
      _maxTrackedTools,
    );
  }

  AcpCopilotEventResult _onCompactionComplete({
    required String sessionId,
    required String? agentId,
    required AcpJsonMap data,
    required bool isReplay,
  }) {
    // Root-session applied compactions only.
    if (agentId != null && agentId.isNotEmpty) {
      return AcpCopilotEventResult.empty;
    }
    if (data['success'] != true) return AcpCopilotEventResult.empty;
    final outcome = AcpJson.string(data, 'outcome');
    if (outcome != null && outcome != 'applied') {
      return AcpCopilotEventResult.empty;
    }
    final compactionId =
        AcpJson.identifier(data, 'compactionId') ??
        '$_compactionPrefix${++_compactionCounter}';
    return AcpCopilotEventResult(
      synthesizedUpdates: <AcpSessionNotification>[
        AcpSessionNotification(
          sessionId: sessionId,
          isReplay: isReplay,
          update: AcpActivityUpdate(<String, Object?>{
            'sessionUpdate': 'compaction_update',
            'compactionId': compactionId,
            'status': 'completed',
          }),
        ),
      ],
    );
  }

  AcpSessionNotification _transformContentChunk(
    AcpSessionNotification notification,
    AcpContentChunkUpdate update,
  ) {
    final now = _clock();
    _pruneExpiredDeltas(now);
    final expectedKind = update.kind == 'agent_message_chunk'
        ? 'assistant.message_delta'
        : 'assistant.reasoning_delta';
    final content = update.content;
    final chunkText = content is AcpTextContent ? content.text : null;

    final copilotMeta =
        AcpJson.objectField(update.meta, kAcpCopilotNamespace) ??
        AcpJson.objectField(notification.meta, kAcpCopilotNamespace);
    final metaParentToolCallId =
        (copilotMeta == null
            ? null
            : AcpJson.identifier(copilotMeta, 'parentToolCallId')) ??
        AcpJson.identifier(update.meta, 'parentToolCallId') ??
        AcpJson.identifier(notification.meta, 'parentToolCallId');
    final metaAgentId = copilotMeta == null
        ? null
        : AcpJson.identifier(copilotMeta, 'agentId');
    final chunkMessageId =
        update.messageId ??
        (copilotMeta == null
            ? null
            : AcpJson.identifier(copilotMeta, 'messageId')) ??
        AcpJson.identifier(update.meta, 'messageId') ??
        AcpJson.identifier(notification.meta, 'messageId');

    if (metaParentToolCallId != null && metaParentToolCallId.isNotEmpty) {
      if (!_activeTasks.contains(metaParentToolCallId)) {
        return notification;
      }
      _consumeMatchingDelta(
        sessionId: notification.sessionId,
        kind: expectedKind,
        task: metaParentToolCallId,
        text: chunkText,
        messageId: chunkMessageId,
      );
      return _rewriteNotificationSession(
        notification,
        '$kAcpCopilotTaskSessionPrefix$metaParentToolCallId',
      );
    }

    if (metaAgentId != null && metaAgentId.isNotEmpty) {
      final mappedTask = _taskByAgentId[metaAgentId];
      if (mappedTask == null || !_activeTasks.contains(mappedTask)) {
        return notification;
      }
      _consumeMatchingDelta(
        sessionId: notification.sessionId,
        kind: expectedKind,
        task: mappedTask,
        text: chunkText,
        messageId: chunkMessageId,
      );
      return _rewriteNotificationSession(
        notification,
        '$kAcpCopilotTaskSessionPrefix$mappedTask',
      );
    }

    if (_pendingDeltas.isEmpty) {
      return notification;
    }

    if (chunkMessageId != null && chunkMessageId.isNotEmpty) {
      int? firstMessageMatch;
      for (var i = 0; i < _pendingDeltas.length; i++) {
        final delta = _pendingDeltas[i];
        if (delta.sessionId != notification.sessionId ||
            delta.kind != expectedKind ||
            delta.messageId != chunkMessageId ||
            !_activeTasks.contains(delta.task)) {
          continue;
        }
        firstMessageMatch ??= i;
        if (chunkText != null && delta.text == chunkText) {
          _pendingDeltas.removeAt(i);
          return _rewriteNotificationSession(
            notification,
            '$kAcpCopilotTaskSessionPrefix${delta.task}',
          );
        }
      }
      if (firstMessageMatch != null) {
        final delta = _pendingDeltas.removeAt(firstMessageMatch);
        return _rewriteNotificationSession(
          notification,
          '$kAcpCopilotTaskSessionPrefix${delta.task}',
        );
      }
    }

    if (chunkText == null) {
      return notification;
    }
    for (var i = 0; i < _pendingDeltas.length; i++) {
      final delta = _pendingDeltas[i];
      if (delta.sessionId == notification.sessionId &&
          delta.kind == expectedKind &&
          delta.text == chunkText &&
          _activeTasks.contains(delta.task) &&
          (delta.messageId == null ||
              chunkMessageId == null ||
              delta.messageId == chunkMessageId)) {
        _pendingDeltas.removeAt(i);
        return _rewriteNotificationSession(
          notification,
          '$kAcpCopilotTaskSessionPrefix${delta.task}',
        );
      }
    }
    return notification;
  }

  AcpSessionNotification _rewriteNotificationSession(
    AcpSessionNotification notification,
    String sessionId,
  ) => AcpSessionNotification(
    sessionId: sessionId,
    update: notification.update,
    isReplay: notification.isReplay,
    meta: notification.meta,
    extensions: notification.extensions,
  );

  void _consumeMatchingDelta({
    required String sessionId,
    required String kind,
    required String task,
    String? text,
    String? messageId,
  }) {
    for (var i = 0; i < _pendingDeltas.length; i++) {
      final delta = _pendingDeltas[i];
      if (delta.sessionId != sessionId ||
          delta.kind != kind ||
          delta.task != task) {
        continue;
      }
      if (messageId != null &&
          delta.messageId != null &&
          delta.messageId != messageId) {
        continue;
      }
      if (text == null || delta.text == text) {
        _pendingDeltas.removeAt(i);
        return;
      }
    }
  }

  void _pruneExpiredDeltas(DateTime now) {
    if (_pendingDeltas.isEmpty) return;
    _pendingDeltas.removeWhere(
      (delta) =>
          !_activeTasks.contains(delta.task) ||
          now.difference(delta.createdAt) >= _pendingDeltaTtl,
    );
  }

  AcpSessionNotification _transformToolCall(
    AcpSessionNotification notification,
    AcpToolCallUpdate update,
  ) {
    final hint = _toolHints[update.toolCallId];
    final copilotMeta = AcpJson.objectField(update.meta, kAcpCopilotNamespace);
    final metaParentTask = copilotMeta == null
        ? null
        : AcpJson.identifier(copilotMeta, 'parentToolCallId');
    final metaAgentId = copilotMeta == null
        ? null
        : AcpJson.identifier(copilotMeta, 'agentId');
    final task =
        metaParentTask ??
        (metaAgentId != null ? _taskByAgentId[metaAgentId] : null) ??
        hint?.task;

    final status = update.status;
    if (status == AcpToolStatus.completed ||
        status == AcpToolStatus.failed ||
        status == AcpToolStatus.cancelled) {
      _toolHints.remove(update.toolCallId);
    }

    final rewrittenSessionId = task != null && task.isNotEmpty
        ? '$kAcpCopilotTaskSessionPrefix$task'
        : notification.sessionId;
    final rewrittenKind =
        (hint?.isSearch ?? false) &&
            (update.toolKind == null || update.toolKind == AcpToolKind.read)
        ? AcpToolKind.search
        : update.toolKind;
    final needsMcpMeta =
        hint?.mcpServerName != null &&
        hint?.mcpToolName != null &&
        (!update.meta.containsKey('serverId') ||
            !update.meta.containsKey('toolName'));
    final rewrittenMeta = needsMcpMeta
        ? Map<String, Object?>.unmodifiable(<String, Object?>{
            ...update.meta,
            'serverId': hint!.mcpServerName,
            'toolName': hint.mcpToolName,
          })
        : update.meta;

    if (rewrittenSessionId == notification.sessionId &&
        rewrittenKind == update.toolKind &&
        identical(rewrittenMeta, update.meta)) {
      return notification;
    }

    return AcpSessionNotification(
      sessionId: rewrittenSessionId,
      isReplay: notification.isReplay,
      meta: notification.meta,
      extensions: notification.extensions,
      update: AcpToolCallUpdate(
        toolCallId: update.toolCallId,
        isInitial: update.isInitial,
        title: update.title,
        name: update.name,
        reason: update.reason,
        toolKind: rewrittenKind,
        status: update.status,
        content: update.content,
        locations: update.locations,
        rawInput: update.rawInput,
        rawOutput: update.rawOutput,
        hasCapabilities: update.hasCapabilities,
        canCancel: update.canCancel,
        meta: rewrittenMeta,
        extensions: update.extensions,
      ),
    );
  }

  static void _putBounded<K, V>(
    LinkedHashMap<K, V> map,
    K key,
    V value,
    int maxEntries,
  ) {
    map.remove(key);
    while (map.length >= maxEntries) {
      map.remove(map.keys.first);
    }
    map[key] = value;
  }

  static void _addBoundedSet<T>(LinkedHashSet<T> set, T value, int maxEntries) {
    set.remove(value);
    while (set.length >= maxEntries) {
      set.remove(set.first);
    }
    set.add(value);
  }
}
