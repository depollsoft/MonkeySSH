import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:notification_privacy/notification_privacy.dart';
import 'package:uuid/uuid.dart';

import 'auth_service.dart';
import 'serial_task_queue.dart';

/// Device-only consent. Never imported from a host, backup or push opt-in.
@immutable
final class AgentAlertOptions {
  /// Private unless a new explicit consent epoch has been saved.
  const AgentAlertOptions({this.epoch, this.quickReply = false});

  /// Refuse unreadable, unknown and partially saved choices.
  factory AgentAlertOptions.decode(String? value) {
    final match = RegExp(
      r'^v1:([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}):([01])$',
    ).firstMatch(value ?? '');
    if (match == null) return const AgentAlertOptions();
    return AgentAlertOptions(epoch: match[1], quickReply: match[2] == '1');
  }

  /// Fresh random epoch. Rotating it rejects already encrypted pushes.
  final String? epoch;

  /// Whether an authenticated live reply is allowed.
  final bool quickReply;

  /// Whether to show supported questions.
  bool get previews => epoch != null;

  /// Opaque permission for exactly one installation, saved host and workspace.
  String? grant(String? device, String hostRef, String? session) {
    if (epoch == null ||
        device == null ||
        device.isEmpty ||
        hostRef.isEmpty ||
        session == null ||
        session.isEmpty) {
      return null;
    }
    return Hmac(sha256, utf8.encode(epoch!))
        .convert(utf8.encode('question-v1\n$device\n$hostRef\n$session'))
        .toString();
  }

  /// Stored only by the platform on this device.
  String get encoded => 'v1:${epoch ?? ''}:${quickReply ? 1 : 0}';
}

/// Both Android engines and the iOS extension read the current choice.
Future<AgentAlertOptions> readAgentAlertOptions() async {
  if (defaultTargetPlatform != TargetPlatform.android &&
      defaultTargetPlatform != TargetPlatform.iOS) {
    return const AgentAlertOptions();
  }
  return AgentAlertOptions.decode(
    await notificationPrivacyChannel.invokeMethod<String>('read'),
  );
}

/// Access to the protected preference, injectable without platform storage.
final agentAlertReaderProvider = Provider<Future<AgentAlertOptions> Function()>(
  (_) => readAgentAlertOptions,
);

/// Observable preferences for settings and push registration.
final agentAlertOptionsProvider =
    NotifierProvider<AgentAlertPreferences, AgentAlertOptions>(
      AgentAlertPreferences.new,
    );

/// Invalidates pending replies before the first await of a privacy change.
class AgentAlertPreferences extends Notifier<AgentAlertOptions> {
  final _writes = SerialTaskQueue();
  int _revision = 0;
  int _changing = 0;

  /// Snapshot for synchronous last-moment checks.
  int get revision => _revision;

  @override
  AgentAlertOptions build() {
    unawaited(Future.microtask(refresh));
    return const AgentAlertOptions();
  }

  /// Read again after protected data becomes accessible.
  Future<void> refresh() async {
    if (!ref.mounted) return;
    final start = revision;
    final options = await read();
    if (ref.mounted && revision == start && state.encoded != options.encoded) {
      state = options;
    }
  }

  /// Never use a cached affirmative decision.
  Future<AgentAlertOptions> read() async {
    final start = revision;
    if (_changing > 0) return const AgentAlertOptions();
    try {
      final value = await ref.read(agentAlertReaderProvider)();
      if (_changing == 0 && revision == start) return value;
    } on Object {
      // An unreadable preference grants nothing.
    }
    return const AgentAlertOptions();
  }

  /// Saves an explicit choice, replacing all prior grants.
  Future<void> set({required bool previews, required bool quickReply}) =>
      _change(() async {
        if (previews) {
          final auth = ref.read(authServiceProvider);
          if (await auth.isAuthEnabled() || auth.configuringPin) {
            throw StateError('App lock keeps questions private');
          }
        }
        await _save(
          previews
              ? AgentAlertOptions(
                  epoch: const Uuid().v4(),
                  quickReply: quickReply,
                )
              : const AgentAlertOptions(),
        );
      });

  /// Called before enabling a PIN. An old device choice must not survive.
  Future<void> revoke() => set(previews: false, quickReply: false);

  /// Revoke in-flight payloads before committing a change to host enrollment.
  Future<T> changeEnrollment<T>(Future<T> Function() change) =>
      _change(() async {
        try {
          final old = await ref.read(agentAlertReaderProvider)();
          if (old.previews) {
            await _save(
              AgentAlertOptions(
                epoch: const Uuid().v4(),
                quickReply: old.quickReply,
              ),
            );
          }
        } on Object {
          // A locked device may delete consent even when it cannot read or
          // rotate it. Never mistake a failed read for an absent grant.
          await _save(const AgentAlertOptions());
        }
        return change();
      });

  Future<T> _change<T>(Future<T> Function() change) {
    _revision++;
    _changing++;
    return _writes.run(() async {
      try {
        return await change();
      } finally {
        _changing--;
        _revision++;
        if (ref.mounted && _changing == 0) {
          final current = await read();
          if (ref.mounted) state = current;
        }
      }
    });
  }

  Future<void> _save(AgentAlertOptions options) async {
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    try {
      final saved = await notificationPrivacyChannel.invokeMethod<bool>(
        options.previews ? 'write' : 'disable',
        options.previews ? options.encoded : null,
      );
      if (saved != true) throw StateError('Notification preference not saved');
    } on MissingPluginException {
      if (options.previews) rethrow;
    }
  }
}

/// The original question or nothing. Shared, intentionally small English
/// vocabulary with the bridge and iOS. Never truncate or extract a fragment.
bool isPlainAgentQuestion(String question) {
  if (question.length > 96 || !question.endsWith('?')) return false;
  final words = question.substring(0, question.length - 1).split(' ');
  return words.length >= 3 &&
      _starters.contains(words.first) &&
      words.skip(1).every(_questionWords.contains);
}

final _starters = 'What Which How Where When'.split(' ').toSet();
final _questionWords = 'a an the this that new next first second last main default current other preferred newest I we you it do does would should can is are be to as for from in on or and with of like want prefer choose pick select call use name label start keep try continue go proceed called named best more less long short light dark red green blue branch color colour theme project feature page button style language framework library approach option version format title design layout size direction test tests example examples section heading release milestone task plan priority target platform component module package order step summary detail details documentation interface screen view mode display font spacing icon variant draft build change changes before after update review add include show here instead'
    .split(' ')
    .toSet();
