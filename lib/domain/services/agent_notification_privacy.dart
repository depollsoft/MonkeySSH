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

/// Only a complete, bounded question. Never trim a prompt to make it fit.
/// The bridge and iOS extension enforce the same rules on Unicode scalars.
bool isPlainAgentQuestion(String question) =>
    question.runes.length <= 96 &&
    _questionPatterns.any(
      (pattern) => pattern.firstMatch(question)?.end == question.length,
    );

const _subject =
    '(?:(?:new|next|first|default|current|preferred|main|other|target) )?(?:branch|colou?r|theme|project|feature|page|button|style|language|framework|library|approach|version|format|title|design|layout|size|test|tests|section|heading|release|milestone|task|priority|platform|component|module|package|summary|documentation|interface|screen|font|spacing|icon|draft|build|environment|deployment|store|database|migration|strategy|name|label|direction|mode|directory|target|workspace|repository|region|time zone|template|architecture|pattern|service|plan|order|scope|destination|endpoint|table|model|implementation|configuration|path|file|folder|output format|test suite|testing framework)';

final _questionPatterns = [
  RegExp(
    '^(?:What|Which) (?:is (?:the |your )?)?'
    '$_subject'
    '(?: (?:do you (?:want|prefer|like)|would you (?:like|prefer)|should (?:I|we) (?:use|choose|pick|select|keep|test|build|update|deploy to|start with|work on)))?(?: (?:for|on|in) (?:the |this )?'
    '$_subject'
    r')?\?$',
  ),
  RegExp(
    '^(?:How|What|When|Where) (?:should|can|do) (?:I|we) (?:run|name|call|label|test|build|start|use|order|format|organize|deploy|update|design) (?:the |a |our |this |my )?'
    '$_subject'
    r'\?$',
  ),
  RegExp(
    r'^(?:Which|What) (?:port|interface) should (?:the|this|our) (?:server|service|client|app|application) (?:use|listen on|bind to)\?$',
  ),
  RegExp(
    r'^¿?(?:Qué|Cuál|Cuáles) (?:es (?:el |la )?)?(?:rama|nombre|color|tema|estilo|versión|entorno|formato|plataforma|idioma|proyecto|opción|tamaño|diseño|base de datos)(?: (?:prefieres|quieres|te gusta|debo usar|usamos|uso|elegimos|quieres usar|elegir))?\?$',
  ),
  RegExp(
    r'^(?:Quel|Quelle) (?:nom|branche|couleur|version|thème|langue|style|format|environnement)(?: (?:préférez-vous|choisir|utiliser|dois-je utiliser))?[ \u00a0\u202f]?\?$',
  ),
  RegExp(
    r'^(?:Welche|Welchen|Welches) (?:Farbe|Version|Sprache|Design|Namen|Branch|Format|Umgebung)(?: (?:soll ich (?:verwenden|wählen)|bevorzugst du|möchtest du))?\?$',
  ),
  RegExp(
    r'^(?:Qual|Que) (?:cor|nome|ramo|versão|idioma|tema|formato|ambiente)(?: (?:você prefere|devo usar|usar))?\?$',
  ),
  RegExp(
    r'^(?:どの|どんな)(?:色|テーマ|名前|言語|ブランチ|環境|バージョン)(?:を使いますか|を使用しますか|にしますか|がいいですか|にします|を選びますか)[？?]$',
  ),
  RegExp(
    r'^(?:你想|你希望|您希望|应该|要|你|请)?(?:选择|使用|用|喜欢|想用|選擇|喜歡)?(?:哪个|哪种|哪個|哪種|什么|什麼)(?:分支|颜色|顏色|主题|主題|版本|环境|環境|名字|名称|语言|語言|格式)[？?]$',
  ),
];
