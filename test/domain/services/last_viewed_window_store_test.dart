import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/last_viewed_window_store.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

class _FlakySettings extends SettingsService {
  _FlakySettings(super.db);

  int failures = 0;

  @override
  Future<void> setString(String key, String value) {
    if (failures-- > 0) throw StateError('disk full');
    return super.setString(key, value);
  }
}

void main() {
  const bridge = '3123456789abcdef0123456789abcdef';
  const restartedBridge = '0123456789abcdef0123456789abcdef';
  final chat = LastViewedChat.of(
    AcpSessionKey.of(
      hostId: 1,
      providerId: 'codex',
      bridgeId: bridge,
      acpSessionId: 'fork',
    ),
  );

  TmuxWindow window(
    String id, {
    String? bridgeId,
    String? sessionId,
    String providerId = 'codex',
    List<String> previous = const [],
  }) => TmuxWindow(
    index: 0,
    id: id,
    name: 'window',
    isActive: false,
    nativeAcpBridgeId: bridgeId,
    nativeAcpProviderId: bridgeId == null ? null : providerId,
    nativeAcpSessionId: sessionId,
    nativeAcpPreviousBridgeIds: previous,
  );

  group('LastViewedWindowStore', () {
    late AppDatabase db;
    late SettingsService settings;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(db);
    });
    tearDown(() => db.close());

    test('keeps each workspace of each host apart across restarts', () async {
      final before = LastViewedWindowStore(settings)
        ..save(1, 'work', chat)
        ..save(1, 'a "quoted", name', const LastViewedTerminal('@1'))
        ..save(1, 'a "quoted", name', const LastViewedTerminal('@2'))
        ..save(12, 'work', const LastViewedTerminal('@9'));
      // A quick reconnect reads what is still being written.
      expect(await before.load(1), hasLength(2));

      final store = LastViewedWindowStore(settings);
      final loaded = await store.load(1);
      expect(loaded.keys, {'work', 'a "quoted", name'});
      expect(
        loaded['work'],
        isA<LastViewedChat>()
            .having((c) => c.providerId, 'provider', 'codex')
            .having((c) => c.bridgeId, 'bridge', bridge)
            .having((c) => c.acpSessionId, 'session', 'fork'),
      );
      expect(
        loaded['a "quoted", name'],
        isA<LastViewedTerminal>().having((t) => t.windowId, 'id', '@2'),
      );
      expect((await store.load(12)).keys, {'work'});
      expect(await store.load(2), isEmpty);
    });

    test('skips damaged rows', () async {
      const prefix = SettingKeys.lastViewedWindowPrefix;
      await settings.setString('$prefix[1,"a"]', '{bad');
      await settings.setString('$prefix[1,"b"]', '{"window":3}');
      await settings.setString('$prefix[1,"c"]', '{"provider":"codex"}');
      await settings.setString('$prefix[1,', '{"window":"@1"}');
      await settings.setString('$prefix[1,"ok"]', '{"window":"@1"}');
      expect((await LastViewedWindowStore(settings).load(1)).keys, {'ok'});
    });

    test('a failed write is tried again', () async {
      final flaky = _FlakySettings(db)..failures = 1;
      final store = LastViewedWindowStore(flaky)..save(1, 'work', chat);
      expect(await store.load(1), isEmpty);
      store.save(1, 'work', chat);
      expect((await store.load(1))['work'], isA<LastViewedChat>());
    });

    test('a stand-in is remembered only once it is chosen again', () async {
      const terminal = LastViewedTerminal('@1');
      final store = LastViewedWindowStore(settings)
        ..save(1, 'work', terminal)
        ..save(1, 'work', chat, standIn: true)
        // The same chat after leaving the screen or losing the connection.
        ..save(1, 'work', chat);
      expect((await store.load(1))['work'], isA<LastViewedTerminal>());
      store
        ..save(1, 'work', terminal)
        ..save(1, 'work', chat);
      expect((await store.load(1))['work'], isA<LastViewedChat>());
    });

    test('an unreadable database never blocks a connection', () async {
      await db.close();
      expect(await LastViewedWindowStore(settings).load(1), isEmpty);
    });
  });

  test('a chat is found by its bridge even after another device forks it', () {
    final match = window('@2', bridgeId: bridge, sessionId: 'other');
    expect(
      chat.findIn([
        window('@0'),
        window('@1', bridgeId: bridge, providerId: 'pi'),
        match,
      ]),
      match,
    );
  });

  test('a restarted chat is found only with the same conversation', () {
    TmuxWindow restarted(String sessionId) => window(
      '@4',
      bridgeId: restartedBridge,
      sessionId: sessionId,
      previous: const [bridge],
    );
    expect(chat.findIn([restarted('fork')])?.id, '@4');
    expect(chat.findIn([restarted('other')]), isNull);
    expect(chat.findIn([window('@4')]), isNull);
  });

  test('a terminal never matches a chat that reuses its window id', () {
    const terminal = LastViewedTerminal('@1');
    expect(terminal.findIn([window('@1')])?.id, '@1');
    expect(terminal.findIn([window('@1', bridgeId: bridge)]), isNull);
    expect(terminal.findIn([window('@2')]), isNull);
  });
}
