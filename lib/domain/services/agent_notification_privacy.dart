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
import 'settings_service.dart';

/// Device-only consent. Never imported from a host, backup or push opt-in.
@immutable
final class AgentAlertOptions {
  /// Private unless a new explicit consent epoch has been saved.
  const AgentAlertOptions({
    this.epoch,
    this.quickReply = false,
    this.hostEpochs = const {},
  });

  /// Refuse unreadable, unknown and partially saved choices. Unchanged hosts
  /// retain their original epoch when another host changes its enrollment.
  factory AgentAlertOptions.decode(String? value) {
    final parts = (value ?? '').split(',');
    final match = _choice.firstMatch(parts.first);
    if (match == null) return const AgentAlertOptions();
    final overrides = <int, String>{};
    for (final part in parts.skip(1)) {
      final item = _override.firstMatch(part);
      final id = int.tryParse(item?[1] ?? '');
      if (id == null || overrides.containsKey(id)) {
        return const AgentAlertOptions();
      }
      overrides[id] = item![2]!;
    }
    return AgentAlertOptions(
      epoch: match[1],
      quickReply: match[2] == '1',
      hostEpochs: Map.unmodifiable(overrides),
    );
  }

  static const _uuid =
      '[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}';
  static final _choice = RegExp('^v1:($_uuid):([01])\$');
  static final _override = RegExp('^([1-9][0-9]*):($_uuid)\$');

  /// Overrides for changed enrollments. A host ID is local to this device.
  final Map<int, String> hostEpochs;

  /// The effective choice and revocation epoch for one saved host.
  AgentAlertOptions forHost(int id) => previews
      ? AgentAlertOptions(
          epoch: hostEpochs[id] ?? epoch,
          quickReply: quickReply,
        )
      : const AgentAlertOptions();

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
  String get encoded => [
    'v1:${epoch ?? ''}:${quickReply ? 1 : 0}',
    for (final entry in hostEpochs.entries) '${entry.key}:${entry.value}',
  ].join(',');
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
  int _deviceRevision = 0;
  int _changing = 0;
  final _hostRevisions = <int, int>{};
  final _changingHosts = <int, int>{};
  bool _revoked = false;
  SettingsService? _pendingReset;

  /// Invoked while the app can still decrypt delivered push identifiers.
  Future<void> Function(int? hostId)? clearDelivered;

  /// All-host snapshot for registration batches and settings dialogs.
  int get revision => _revision;

  /// A reply for one host is independent of another host's enrollment.
  int revisionFor(int hostId) => _hostRevisions[hostId] ?? _deviceRevision;

  @override
  AgentAlertOptions build() {
    unawaited(Future.microtask(refresh));
    return const AgentAlertOptions();
  }

  /// Read again after protected data becomes accessible.
  Future<void> refresh() async {
    if (!ref.mounted || _changing != 0 || _changingHosts.isNotEmpty) return;
    final start = revision;
    final options = await read();
    if (ref.mounted && revision == start && state.encoded != options.encoded) {
      state = options;
    }
  }

  /// Never use a cached affirmative decision.
  Future<AgentAlertOptions> read([int? hostId]) async =>
      await readForRegistration(hostId) ?? const AgentAlertOptions();

  /// Null only while the OS has locked protected data. The sync loop can
  /// defer an unchanged registration, never use that state to grant one.
  Future<AgentAlertOptions?> readForRegistration(int? hostId) async {
    int current() => hostId == null ? _deviceRevision : revisionFor(hostId);
    bool busy() =>
        _revoked ||
        _pendingReset != null ||
        _changing > 0 ||
        (hostId != null && _changingHosts.containsKey(hostId));
    if (busy()) return const AgentAlertOptions();
    final start = current();
    try {
      final value = await ref.read(agentAlertReaderProvider)();
      if (!busy() && current() == start) {
        return hostId == null ? value : value.forHost(hostId);
      }
    } on PlatformException catch (error) {
      if (error.code == 'locked' && !busy() && current() == start) return null;
    } on Object {
      // An unreadable preference grants nothing.
    }
    return const AgentAlertOptions();
  }

  Future<void> _clearVisible(int? hostId) async {
    try {
      await clearDelivered?.call(hostId);
    } on Object {
      // OS cleanup is best effort and cannot keep a grant alive.
    }
  }

  /// Close the dispatch gate immediately, before queued push work, DB
  /// writes or native unlock callbacks can complete.
  void disarm() {
    _deviceRevision = ++_revision;
    _hostRevisions.clear();
    _revoked = true;
    state = const AgentAlertOptions();
  }

  /// Saves an explicit choice, replacing all prior grants.
  Future<void> set({required bool previews, required bool quickReply}) =>
      _set(previews: previews, quickReply: quickReply);

  Future<void> _set({
    required bool previews,
    required bool quickReply,
    SettingsService? revokePush,
  }) {
    _changing++;
    if (previews) {
      _deviceRevision = ++_revision;
      _hostRevisions.clear();
    } else {
      disarm();
    }
    return _writes.run(() async {
      try {
        if (revokePush != null) {
          _pendingReset = revokePush;
          await revokePush.setBool(
            SettingKeys.pushPreviewResetPending,
            value: true,
          );
        }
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
        await _pendingReset?.setBool(
          SettingKeys.pushPreviewResetPending,
          value: false,
        );
        _pendingReset = null;
        if (_changing == 1 || !previews) _revoked = !previews;
      } finally {
        if (!previews) await _clearVisible(null);
        _changing--;
        _deviceRevision = ++_revision;
        _hostRevisions.clear();
        if (ref.mounted && _changing == 0) await refresh();
      }
    });
  }

  /// Called before enabling a PIN. An old device choice must not survive.
  Future<void> revoke() => set(previews: false, quickReply: false);

  /// Persist the obligation before clearing the protected choice. If a key
  /// store is unavailable only an explicit fresh choice or a successful
  /// deletion can clear the marker, including after a restart.
  Future<void> revokeForPush(SettingsService settings) =>
      _set(previews: false, quickReply: false, revokePush: settings);

  /// Only the owner of an outstanding edit loses permission to answer.
  void invalidateHost(int id) => _hostRevisions[id] = ++_revision;

  /// Rotate the affected host before changing its saved enrollment. A failed
  /// protected read cannot justify deleting consent for unrelated hosts.
  Future<T> changeEnrollment<T>(int hostId, Future<T> Function() change) {
    _hostRevisions[hostId] = ++_revision;
    _changingHosts.update(hostId, (n) => n + 1, ifAbsent: () => 1);
    return _writes.run(() async {
      try {
        AgentAlertOptions old;
        try {
          old = await ref.read(agentAlertReaderProvider)();
        } on MissingPluginException {
          if (state.previews) rethrow;
          old = const AgentAlertOptions();
        }
        if (old.previews && !_revoked) {
          final rotated = AgentAlertOptions(
            epoch: old.epoch,
            quickReply: old.quickReply,
            hostEpochs: Map.unmodifiable({
              ...old.hostEpochs,
              hostId: const Uuid().v4(),
            }),
          );
          await _save(rotated);
          if (ref.mounted && !_revoked) state = rotated;
        }
        await _clearVisible(hostId);
        return await change();
      } finally {
        _hostRevisions[hostId] = ++_revision;
        if (_changingHosts[hostId] == 1) {
          _changingHosts.remove(hostId);
        } else {
          _changingHosts[hostId] = _changingHosts[hostId]! - 1;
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
      if (options.previews || _pendingReset != null) rethrow;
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
