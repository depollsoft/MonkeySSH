/// A chat as this device last had it, in a form that outlives the app.
library;

import 'package:flutter/foundation.dart';

import 'acp_active_model.dart';
import 'acp_json.dart';
import 'acp_permission_policy.dart';
import 'acp_protocol.dart';
import 'acp_session_keys.dart';
import 'acp_session_state.dart';
import 'acp_timeline.dart';
import 'acp_updates.dart';
import 'monkeymux_acp_bridge.dart';

/// Version of what [AcpSavedChat.encode] writes. Another version is not read.
const kAcpSavedChatVersion = 1;

/// An idle chat and how much of its bridge's output is in it.
///
/// After a restart the app shows the chat at once and asks the bridge only
/// for what came after [sequence].
@immutable
final class AcpSavedChat {
  /// Creates a saved chat.
  const AcpSavedChat({
    required this.state,
    required this.sequence,
    required this.bridgeStartedAt,
    this.childParents = const <String, String>{},
    this.childCwds = const <String, String>{},
    this.childDirectories = const <String, List<String>>{},
    this.askingChildren = const <String>[],
    this.childPermissionPolicies = const <String, AcpPermissionPolicy>{},
    this.rewoundChildren = const <String>[],
    this.localUserMessageIds = const <String, String>{},
  });

  /// What the chat shows besides its conversation.
  final AcpSessionState state;

  /// The last output of the bridge that the conversation includes.
  final int sequence;

  /// When the bridge started. One that started at another time numbers its
  /// output anew.
  final DateTime bridgeStartedAt;

  /// The session that started each subagent.
  final Map<String, String> childParents;

  /// Working directory of the subagents that have one of their own.
  final Map<String, String> childCwds;

  /// Additional directories of the subagents that have their own.
  final Map<String, List<String>> childDirectories;

  /// Subagents whose requests are asked about even when the chat approves its
  /// own.
  final List<String> askingChildren;

  /// Explicit per-child permission policy overrides (for example `ask` or
  /// `readOnly`) retained across restarts.
  final Map<String, AcpPermissionPolicy> childPermissionPolicies;

  /// Subagents that a rewind removed.
  final List<String> rewoundChildren;

  /// The local id of each prompt the agent named, by the agent's id.
  final Map<String, String> localUserMessageIds;

  /// The chat this is.
  AcpSessionKey get key => state.key;

  /// Whether [bridge] is the one this chat ran on, still counting on from
  /// [sequence].
  bool continuesOn(MonkeyMuxAcpBridgeMetadata bridge) =>
      bridge.startedAt.isAtSameMomentAs(bridgeStartedAt) &&
      bridge.nextSequence >= sequence;

  /// Encodes this chat with its conversation.
  AcpJsonMap encode(AcpTimelineRecord timeline) => <String, Object?>{
    'version': kAcpSavedChatVersion,
    'key': [key.hostId, key.providerId, key.bridgeId, key.acpSessionId],
    'sequence': sequence,
    'bridgeStartedAt': bridgeStartedAt.microsecondsSinceEpoch,
    'state': _stateToJson(state),
    if (childParents.isNotEmpty) 'childParents': childParents,
    if (childCwds.isNotEmpty) 'childCwds': childCwds,
    if (childDirectories.isNotEmpty) 'childDirectories': childDirectories,
    if (askingChildren.isNotEmpty) 'askingChildren': askingChildren,
    if (childPermissionPolicies.isNotEmpty)
      'childPermissionPolicies': {
        for (final MapEntry(:key, :value) in childPermissionPolicies.entries)
          key: value.name,
      },
    if (rewoundChildren.isNotEmpty) 'rewoundChildren': rewoundChildren,
    if (localUserMessageIds.isNotEmpty) 'localIds': localUserMessageIds,
    'timeline': timeline.toJson(),
  };

  /// Reads what [encode] wrote.
  ///
  /// Throws a [FormatException] for anything else.
  static AcpReopenedChat decode(AcpJsonMap json) {
    try {
      if (json['version'] != kAcpSavedChatVersion) {
        throw const FormatException('Unknown saved chat version');
      }
      final [
        hostId as int,
        providerId as String,
        bridgeId as String,
        acpSessionId as String,
      ] = json['key']! as List;
      final chat = AcpSavedChat(
        state: _stateFromJson(
          json['state']! as AcpJsonMap,
          AcpSessionKey.of(
            hostId: hostId,
            providerId: providerId,
            bridgeId: bridgeId,
            acpSessionId: acpSessionId,
          ),
        ),
        sequence: json['sequence']! as int,
        bridgeStartedAt: DateTime.fromMicrosecondsSinceEpoch(
          json['bridgeStartedAt']! as int,
        ),
        childParents: _strings(json['childParents']),
        childCwds: _strings(json['childCwds']),
        childDirectories: {
          for (final MapEntry(:key, :value)
              in (json['childDirectories'] as AcpJsonMap? ?? const {}).entries)
            key: (value! as List).cast<String>(),
        },
        askingChildren: (json['askingChildren'] as List? ?? const <Object?>[])
            .cast<String>(),
        childPermissionPolicies: _childPolicies(
          json['childPermissionPolicies'],
        ),
        rewoundChildren: (json['rewoundChildren'] as List? ?? const <Object?>[])
            .cast<String>(),
        localUserMessageIds: _strings(json['localIds']),
      );
      final timeline = acpTimelineBuilderFromRecord(
        json['timeline']! as AcpJsonMap,
      );
      return (
        chat: chat,
        timeline: timeline,
        bytes: approximateTimelineBytes(timeline.snapshot()),
      );
      // A damaged file must read as one, whatever is wrong with it.
      // ignore: avoid_catching_errors
    } on Error {
      throw const FormatException('Damaged saved chat');
    }
  }

  static Map<String, String> _strings(Object? json) =>
      (json as AcpJsonMap? ?? const <String, Object?>{}).cast<String, String>();

  static Map<String, AcpPermissionPolicy> _childPolicies(Object? json) {
    final map = json as AcpJsonMap?;
    if (map == null || map.isEmpty) {
      return const <String, AcpPermissionPolicy>{};
    }
    final result = <String, AcpPermissionPolicy>{};
    for (final MapEntry(:key, :value) in map.entries) {
      if (value is! String) continue;
      final policy = AcpPermissionPolicy.values
          .where((candidate) => candidate.name == value)
          .firstOrNull;
      if (policy != null) result[key] = policy;
    }
    return result;
  }
}

/// A saved chat and its conversation, ready to go on from, with about how much
/// memory the conversation takes.
typedef AcpReopenedChat = ({
  AcpSavedChat chat,
  AcpTimelineBuilder timeline,
  int bytes,
});

/// The parts of a chat's state worth showing before it is attached. What the
/// agent does, asks for or offers right now comes with the attach.
AcpJsonMap _stateToJson(AcpSessionState state) => <String, Object?>{
  'provider': state.providerLabel,
  'cwd': state.cwd,
  'title': ?state.title,
  'createdAt': state.createdAt.microsecondsSinceEpoch,
  'lastActivityAt': state.lastActivityAt.microsecondsSinceEpoch,
  'updatedAt': ?state.sessionUpdatedAt?.microsecondsSinceEpoch,
  'policy': state.permissionPolicy.name,
  if (state.activeModel case final model?)
    'activeModel': [
      model.id,
      model.label,
      model.routedModel?.id,
      model.routedModel?.label,
    ],
  'modes': ?_modesToJson(state.modeState),
  'models': ?_modelsToJson(state.modelState),
  if (state.configOptions.isNotEmpty)
    'options': [
      for (final option in state.configOptions) _optionToJson(option),
    ],
  if (state.plan.isNotEmpty)
    'plan': [
      for (final entry in state.plan)
        _extended(entry, {
          'content': entry.content,
          'priority': entry.priority.value,
          'status': entry.status.value,
        }),
    ],
  if (state.usage case final usage?)
    'usage': _extended(usage, {'used': usage.used, 'size': usage.size}),
  'turnUsage': ?state.lastTurnUsage?.toJson(),
  'stopReason': ?state.lastStopReason?.value,
  if (state.earlierMessages != AcpEarlierMessages.none) 'earlier': true,
};

AcpSessionState _stateFromJson(AcpJsonMap json, AcpSessionKey key) {
  final model = json['activeModel'] as List?;
  final modes = json['modes'] as AcpJsonMap?;
  final models = json['models'] as AcpJsonMap?;
  final usage = json['usage'] as AcpJsonMap?;
  final turnUsage = json['turnUsage'] as AcpJsonMap?;
  final stopReason = json['stopReason'] as String?;
  final updatedAt = json['updatedAt'] as int?;
  return AcpSessionState(
    key: key,
    providerLabel: json['provider']! as String,
    cwd: json['cwd']! as String,
    title: json['title'] as String?,
    status: AcpConnectionStatus.detached,
    attached: false,
    detachReason: AcpDetachReason.connectionLost,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(json['createdAt']! as int),
    lastActivityAt: DateTime.fromMicrosecondsSinceEpoch(
      json['lastActivityAt']! as int,
    ),
    sessionUpdatedAt: updatedAt == null
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(updatedAt),
    permissionPolicy: AcpPermissionPolicy.values.byName(
      json['policy']! as String,
    ),
    activeModel: model == null
        ? null
        : AcpActiveModel(
            id: model[0] as String,
            label: model[1] as String,
            routedModel: model[2] == null
                ? null
                : (id: model[2] as String, label: model[3] as String),
          ),
    modeState: modes == null ? null : AcpSessionModeState.fromJson(modes),
    modelState: models == null ? null : AcpModelState.fromJson(models),
    configOptions: AcpJson.objectList(
      json['options'],
      AcpSessionConfigOption.fromJson,
    ),
    plan: AcpJson.objectList(json['plan'], AcpPlanEntry.fromJson),
    usage: usage == null ? null : AcpUsageUpdate.fromJson(usage),
    lastTurnUsage: turnUsage == null ? null : AcpTokenUsage.fromJson(turnUsage),
    lastStopReason: stopReason == null ? null : AcpStopReason(stopReason),
    earlierMessages: json['earlier'] == true
        ? AcpEarlierMessages.onHost
        : AcpEarlierMessages.none,
  );
}

AcpJsonMap _extended(AcpExtensible value, AcpJsonMap fields) =>
    <String, Object?>{
      ...fields,
      if (value.meta.isNotEmpty) '_meta': value.meta,
      ...value.extensions,
    };

AcpJsonMap? _modesToJson(AcpSessionModeState? state) => state == null
    ? null
    : _extended(state, {
        'currentModeId': state.currentModeId,
        'availableModes': [
          for (final mode in state.availableModes)
            _extended(mode, {
              'id': mode.id,
              'name': mode.name,
              'description': ?mode.description,
            }),
        ],
      });

AcpJsonMap? _modelsToJson(AcpModelState? state) => state == null
    ? null
    : _extended(state, {
        'currentModelId': state.currentModelId,
        'availableModels': [
          for (final model in state.availableModels)
            _extended(model, {
              'id': model.id,
              'name': model.name,
              'description': ?model.description,
            }),
        ],
      });

AcpJsonMap _optionToJson(AcpSessionConfigOption option) => switch (option) {
  AcpUnknownConfigOption(:final raw) => raw,
  AcpSelectConfigOption() || AcpBooleanConfigOption() => _extended(option, {
    'type': option.type,
    'id': option.id,
    'name': option.name,
    'description': ?option.description,
    'category': ?option.category,
    ...switch (option) {
      AcpSelectConfigOption() => {
        'currentValue': option.currentValue,
        'options': [
          for (final value in option.options) _valueToJson(value),
          for (final group in option.groups)
            _extended(group, {
              'groupId': group.id,
              'name': group.name,
              'options': [
                for (final value in group.options) _valueToJson(value),
              ],
            }),
        ],
      },
      AcpBooleanConfigOption() => {'currentValue': option.currentValue},
      AcpUnknownConfigOption() => const <String, Object?>{},
    },
  }),
};

AcpJsonMap _valueToJson(AcpConfigValue value) => _extended(value, {
  'value': value.value,
  'name': value.name,
  'description': ?value.description,
});
