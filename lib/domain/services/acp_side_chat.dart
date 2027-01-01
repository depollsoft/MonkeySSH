import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/acp_agent_config_preferences.dart';
import '../models/acp_content.dart';
import '../models/acp_handoff.dart';
import '../models/acp_protocol.dart';
import '../models/acp_session_state.dart';
import '../models/acp_timeline.dart';
import '../models/acp_tool_meta.dart';
import '../models/acp_updates.dart';
import 'acp_client.dart';
import 'acp_handoff_history.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_model_provider_store.dart';

/// A conversation scoped to one side sheet. The separate client keeps its
/// session setup, cancellations, permissions and updates off the main bridge.
final class AcpSideChat {
  /// Connects lazily so opening and dismissing an empty sheet costs no launch.
  AcpSideChat({
    required AcpSessionState? Function() currentSource,
    required Future<AcpClient> Function(bool Function() cancelled) connect,
    this.applyProviders,
    this.loadContext = _loadedContext,
    this.onClose,
  }) : _currentSource = currentSource,
       _connect = connect;

  final AcpSessionState? Function() _currentSource;
  final Future<AcpClient> Function(bool Function() cancelled) _connect;

  /// Applies saved model provider routing before session setup.
  final Future<int> Function(AcpClient client)? applyProviders;

  /// Builds the note that tells the side chat about the conversation.
  final Future<AcpPendingHandoffContext?> Function(AcpSessionState source)
  loadContext;

  static Future<AcpPendingHandoffContext?> _loadedContext(
    AcpSessionState source,
  ) => loadAcpHandoffContext(source, request: null);

  /// Releases the session manager's reference when the sheet or app closes.
  final VoidCallback? onClose;
  AcpClient? _client;
  String? _sessionId;
  bool _closed = false;
  bool _busy = false;

  bool get _cancelled => _closed || _currentSource() == null;

  Future<void> _open(AcpSessionState source) async {
    final client = await _connect(() => _cancelled);
    if (_cancelled) {
      await client.close();
      throw const AcpConnectionClosedException();
    }
    _client = client;
    // This client offers no filesystem, terminal or MCP servers. Never use
    // the main chat's automatic approval policy for a side question.
    client.serverRequests.listen((request) {
      switch (request.method) {
        case 'session/request_permission':
          request.respond({
            'outcome': const AcpCancelledPermissionOutcome().toJson(),
          }).ignore();
        case 'elicitation/create':
          request.respond(const {'action': 'cancel'}).ignore();
        default:
          request.respondError(-32601, 'Unavailable in side chat').ignore();
      }
    });
    await client.initialize(capabilities: const AcpClientCapabilities());
    if (_cancelled) throw const AcpConnectionClosedException();
    if ((await applyProviders?.call(client) ?? 0) != 0) {
      throw const AcpModelProviderException(
        'Could not apply model provider settings.',
      );
    }
    if (_cancelled) throw const AcpConnectionClosedException();
    final model = source.activeModel?.id;
    // Some agents send their model choices before session/new returns the
    // session id. Keep just the latest model information for each candidate.
    AcpSelectConfigOption? modelOption(List<AcpSessionConfigOption> options) =>
        options
            .whereType<AcpSelectConfigOption>()
            .where(isAcpModelConfigOption)
            .firstOrNull;
    const maxSetupSessions = 16;
    final earlyOptions = <String, AcpSelectConfigOption?>{};
    final earlyModels = <String, String>{};
    final setup = client.updates.listen((event) {
      if (model == null ||
          event.isReplay ||
          acpMetaIsSubagentTurn(event.update.meta)) {
        return;
      }
      final id = event.sessionId;
      switch (event.update) {
        case AcpConfigOptionsUpdate(:final options):
          earlyOptions[id] = modelOption(options);
          if (earlyOptions.length > maxSetupSessions) {
            earlyOptions.remove(earlyOptions.keys.first);
          }
        case AcpCurrentModelUpdate(:final modelId):
          earlyModels[id] = modelId;
          if (earlyModels.length > maxSetupSessions) {
            earlyModels.remove(earlyModels.keys.first);
          }
        default:
          break;
      }
    });
    final AcpSessionSetupResult result;
    try {
      result = await client.newSession(cwd: source.cwd);
    } finally {
      unawaited(setup.cancel());
    }
    // Session ids are local to each agent process. Isolation comes from
    // the separate transport, even if both processes return the same id.
    final id = result.sessionId;
    if (id == null || id.trim().isEmpty) {
      throw const AcpProtocolException('Missing side chat session id');
    }
    // A config update replaces the full list, even when it clears the model.
    if (model != null && !_cancelled) {
      final option = earlyOptions.containsKey(id)
          ? earlyOptions[id]
          : modelOption(result.configOptions);
      if (option != null &&
          option.currentValue != model &&
          option.offers(model)) {
        await client.setConfigOption(
          sessionId: id,
          configId: option.id,
          value: model,
        );
      } else if (result.models case final models?
          when option == null &&
              (earlyModels[id] ?? models.currentModelId) != model &&
              models.availableModels.any((entry) => entry.id == model)) {
        await client.setModel(sessionId: id, modelId: model);
      }
    }
    _sessionId = id;
  }

  /// Answers one question at a time, reporting streamed text and replacements.
  /// A new session gets only the same bounded context as a chat handoff.
  /// No parent draft, queued prompt or hidden thought is forwarded.
  Future<void> ask(String question, ValueChanged<String> onAnswer) async {
    // Read the snapshot when the question is sent. The parent can make
    // progress while the user types into an empty sheet.
    final source = _currentSource();
    if (_closed || _busy || source == null || question.trim().isEmpty) {
      throw StateError('Side chat unavailable');
    }
    _busy = true;
    try {
      final first = _sessionId == null;
      if (first) await _open(source);
      if (_cancelled) throw const AcpConnectionClosedException();
      final context = first ? await loadContext(source) : null;
      if (_cancelled) throw const AcpConnectionClosedException();
      await _prompt([
        if (context != null) AcpTextContent(context.note),
        AcpTextContent(
          'Answer this side question using only the conversation. '
          'Do not continue the main task, use tools or change files.\n\n'
          '${question.trim()}',
        ),
      ], onAnswer);
    } on Object {
      // A failed prompt can have reached the agent. Never silently replay it.
      await close();
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<void> _prompt(
    List<AcpContentBlock> content,
    ValueChanged<String> onAnswer,
  ) async {
    final client = _client!;
    final id = _sessionId!;
    final timeline = AcpTimelineBuilder();
    final idle = Completer<AcpStopReason>();
    var sent = false;
    var acknowledged = false;
    AcpStopReason? earlyIdle;
    var hasText = false;
    final updates = client.updates.listen((event) {
      if (_closed || event.sessionId != id || event.isReplay) return;
      final update = event.update;
      if (acpMetaIsSubagentTurn(update.meta)) return;
      if (update is AcpStateUpdate) {
        if (!sent || idle.isCompleted) return;
        if (update.state == AcpSessionExecutionState.running ||
            update.state == AcpSessionExecutionState.requiresAction) {
          // A fresh running transition invalidates the previous idle.
          earlyIdle = null;
        } else if (update.state == AcpSessionExecutionState.idle) {
          final stop = update.stopReason ?? AcpStopReason.endTurn;
          if (acknowledged) {
            idle.complete(stop);
          } else {
            earlyIdle = stop;
          }
        }
        return;
      }
      // Tool calls and thoughts end unlabeled v1 messages. Let the timeline
      // see those boundaries, but only publish visible agent replies.
      final isAnswer =
          update.kind == 'agent_message_chunk' ||
          update.kind == 'agent_message';
      final entries = timeline.apply(update, createSnapshot: isAnswer)?.entries;
      if (entries == null) return;
      final answer = [
        for (final entry in entries.whereType<AcpMessageEntry>())
          if (entry.role == AcpMessageRole.agent &&
              entry.parentToolCallId == null)
            [
              for (final block in entry.content.whereType<AcpTextContent>())
                if ((block.annotations?.audience.isEmpty ?? true) ||
                    block.annotations!.audience.contains('user'))
                  block.text,
            ].join(),
      ].join('\n\n');
      hasText = answer.trim().isNotEmpty;
      onAnswer(answer);
    });
    // A v2 prompt may already be acknowledged when SSH drops.
    final connection = client.connection.errors.listen(
      (_) {},
      onDone: () {
        if (!idle.isCompleted) idle.complete(AcpStopReason.error);
      },
    );
    try {
      final result = await client.prompt(
        sessionId: id,
        content: content,
        idempotencyKey: client.isV2 ? const Uuid().v4() : null,
        onSent: () => sent = true,
        onResponseReceived: (response) {
          // Observe the ack in wire order, before the next frame can run.
          if (!response.isAsyncAck) return;
          acknowledged = true;
          if (earlyIdle case final stop? when !idle.isCompleted) {
            idle.complete(stop);
          }
        },
      );
      final stop = result.isAsyncAck ? await idle.future : result.stopReason;
      // Cancellation can return a successful RPC with partial text. Keep
      // the original draft if the user closed the sheet or the app locked.
      if (_closed || stop == AcpStopReason.cancelled) {
        throw const AcpConnectionClosedException();
      }
      if (!hasText || stop == AcpStopReason.error) {
        throw const AcpProtocolException('Incomplete side answer');
      }
    } finally {
      // Both subscriptions are broadcast. Detaching is synchronous and the
      // side client itself stays open for follow-up questions.
      unawaited(updates.cancel());
      unawaited(connection.cancel());
    }
  }

  /// Stops only this conversation, including a pending connection or turn.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onClose?.call();
    final client = _client;
    if (client == null) return;
    final id = _sessionId;
    if (_busy && id != null && !client.connection.isClosed) {
      try {
        await client.cancel(id).timeout(const Duration(seconds: 1));
      } on Object {
        // A lost connection must not prevent local cleanup.
      }
    }
    await client.close();
  }
}
