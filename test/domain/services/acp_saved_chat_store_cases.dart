// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_saved_chat.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_saved_chat_store.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';

AcpSessionKey _key(int host, String session, {String bridge = 'bridge'}) =>
    AcpSessionKey.of(
      hostId: host,
      providerId: 'provider',
      bridgeId: bridge,
      acpSessionId: session,
    );

AcpSavedChat _chat(AcpSessionKey key) => AcpSavedChat(
  state: AcpSessionState(
    key: key,
    providerLabel: 'Agent',
    cwd: '/work',
    title: 'Title',
    status: AcpConnectionStatus.ready,
    createdAt: DateTime(2026, 12, 24, 9),
    lastActivityAt: DateTime(2026, 12, 24, 10),
    permissionPolicy: AcpPermissionPolicy.yolo,
    activeModel: const AcpActiveModel(
      id: 'auto',
      label: 'Auto',
      routedModel: (id: 'big', label: 'Big'),
    ),
    modeState: AcpSessionModeState.fromJson(const {
      'currentModeId': 'plan',
      'availableModes': [
        {'id': 'plan', 'name': 'Plan', 'icon': 'x'},
      ],
    }),
    modelState: AcpModelState.fromJson(const {
      'currentModelId': 'auto',
      'availableModels': [
        {'modelId': 'auto', 'name': 'Auto', 'description': 'Picks'},
      ],
    }),
    configOptions: [
      for (final json in const <Map<String, Object?>>[
        {
          'id': 'effort',
          'type': 'select',
          'name': 'Effort',
          'category': 'thought_level',
          'currentValue': 'high',
          'options': [
            {'value': 'low', 'name': 'Low'},
            {
              'groupId': 'more',
              'name': 'More',
              'options': [
                {'value': 'high', 'name': 'High'},
              ],
            },
          ],
        },
        {'id': 'fast', 'type': 'boolean', 'name': 'Fast', 'currentValue': true},
        {'id': 'new', 'type': 'slider', 'name': 'New', 'max': 3},
      ])
        AcpSessionConfigOption.fromJson(json),
    ],
    plan: [
      AcpPlanEntry.fromJson(const {'content': 'Do', 'status': 'completed'}),
    ],
    usage: const AcpUsageUpdate(used: 5, size: 10, extensions: {'cost': 1}),
    lastTurnUsage: const AcpTokenUsage(
      totalTokens: 3,
      inputTokens: 2,
      outputTokens: 1,
    ),
    lastStopReason: AcpStopReason.endTurn,
  ),
  sequence: 42,
  bridgeStartedAt: DateTime(2026, 12, 23),
  childParents: const {'child': 'session'},
  childCwds: const {'child': '/other'},
  childDirectories: const {
    'child': ['/more'],
  },
  askingChildren: const ['child'],
  childPermissionPolicies: const {
    'child': AcpPermissionPolicy.ask,
    'ro-child': AcpPermissionPolicy.readOnly,
  },
  rewoundChildren: const ['gone'],
  localUserMessageIds: const {'remote': 'local'},
);

AcpTimelineBuilder _conversation(String text) =>
    AcpTimelineBuilder(clock: () => DateTime(2026, 12, 24))
      ..appendLocalUserPrompt([AcpTextContent(text)]);

String _textOf(AcpReopenedChat reopened) {
  final message =
      reopened.timeline.snapshot().entries.single as AcpMessageEntry;
  return (message.content.single as AcpTextContent).text;
}

/// Registers tests of the chats saved on this device.
void registerDomainServicesAcpSavedChatStoreTests() {
  group('AcpSavedChatStore', () {
    late Directory base;
    late SecretEncryptionService secrets;
    late DiagnosticsLogService diagnostics;

    setUp(() async {
      base = await Directory.systemTemp.createTemp('acp-saved-chats');
      secrets = SecretEncryptionService.forTesting();
      diagnostics = DiagnosticsLogService(enabled: true);
    });
    tearDown(() => base.delete(recursive: true));

    AcpSavedChatStore store({
      DateTime Function() clock = DateTime.now,
      int maxChatBytes = 1024 * 1024,
      int maxTotalBytes = 1024 * 1024,
    }) => AcpSavedChatStore(
      secrets,
      baseDirectory: () async => base,
      clock: clock,
      diagnostics: diagnostics,
      maxChatBytes: maxChatBytes,
      maxTotalBytes: maxTotalBytes,
    );

    Future<bool> save(
      AcpSavedChatStore store,
      AcpSessionKey key, [
      String text = 'Hello',
    ]) => store.save(_chat(key), _conversation(text).record()!);

    List<File> files() => base
        .listSync(recursive: true)
        .whereType<File>()
        .toList(growable: false);

    test('brings a chat back after a restart', () async {
      final key = _key(1, 'session');
      expect(await save(store(), key), isTrue);

      final reopened = (await store().read(key))!;

      expect(reopened.chat.sequence, 42);
      expect(reopened.chat.bridgeStartedAt, DateTime(2026, 12, 23));
      expect(reopened.chat.childParents, {'child': 'session'});
      expect(reopened.chat.childCwds, {'child': '/other'});
      expect(reopened.chat.childDirectories, {
        'child': ['/more'],
      });
      expect(reopened.chat.askingChildren, ['child']);
      expect(reopened.chat.childPermissionPolicies, const {
        'child': AcpPermissionPolicy.ask,
        'ro-child': AcpPermissionPolicy.readOnly,
      });
      expect(reopened.chat.rewoundChildren, ['gone']);
      expect(reopened.chat.localUserMessageIds, {'remote': 'local'});
      final message =
          reopened.timeline.snapshot().entries.single as AcpMessageEntry;
      expect((message.content.single as AcpTextContent).text, 'Hello');

      final before = _chat(key).state;
      final state = reopened.chat.state;
      expect(state.key, key);
      expect(state.status, AcpConnectionStatus.detached);
      expect(state.detachReason, AcpDetachReason.connectionLost);
      expect(state.attached, isFalse);
      expect(state.title, before.title);
      expect(state.cwd, before.cwd);
      expect(state.providerLabel, before.providerLabel);
      expect(state.createdAt, before.createdAt);
      expect(state.lastActivityAt, before.lastActivityAt);
      expect(state.permissionPolicy, before.permissionPolicy);
      expect(state.activeModel, before.activeModel);
      expect(state.modeState!.currentModeId, 'plan');
      expect(state.modeState!.availableModes.single.name, 'Plan');
      expect(state.modeState!.availableModes.single.extensions, {'icon': 'x'});
      expect(state.modelState!.availableModels.single.description, 'Picks');
      final [effort, fast, other] = state.configOptions;
      expect(effort.category, 'thought_level');
      expect((effort as AcpSelectConfigOption).currentValue, 'high');
      expect(effort.options.single.name, 'Low');
      expect(effort.offers('high'), isTrue);
      expect((fast as AcpBooleanConfigOption).currentValue, isTrue);
      expect((other as AcpUnknownConfigOption).raw['max'], 3);
      expect(state.plan.single.status, AcpPlanStatus.completed);
      expect(state.usage!.size, 10);
      expect(state.usage!.extensions, {'cost': 1});
      expect(state.lastTurnUsage!.totalTokens, 3);
      expect(state.lastStopReason, AcpStopReason.endTurn);
    });

    test('leaves nothing readable on disk', () async {
      await save(store(), _key(1, 'session'), 'A very private question');
      final file = files().single;
      expect(file.path, isNot(contains('session')));
      final text = latin1.decode(await file.readAsBytes());
      for (final secret in ['private', '/work', 'Title', 'session']) {
        expect(text, isNot(contains(secret)));
      }
    });

    test('reads what a host has, the latest first', () async {
      final saved = store();
      for (final (index, session) in ['b', 'c', 'a', 'd'].indexed) {
        final before = {for (final file in files()) file.path};
        await save(saved, _key(1, session));
        files()
            .singleWhere((file) => !before.contains(file.path))
            .setLastModifiedSync(
              DateTime.now().subtract(Duration(hours: 9 - index)),
            );
      }
      await save(saved, _key(12, 'other host'));
      expect(
        await saved
            .readHost(1)
            .map((reopened) => reopened.chat.key.acpSessionId)
            .toList(),
        ['d', 'a', 'c', 'b'],
      );
    });

    test('a later save takes the place of an earlier one', () async {
      final saved = store();
      await save(saved, _key(1, 'session'), 'one');
      await save(saved, _key(1, 'session'), 'two');
      expect(files(), hasLength(1));
      final reopened = (await saved.read(_key(1, 'session')))!;
      final message =
          reopened.timeline.snapshot().entries.single as AcpMessageEntry;
      expect((message.content.single as AcpTextContent).text, 'two');
    });

    test('deletes a conversation whichever bridge ran it', () async {
      final saved = store();
      await save(saved, _key(1, 'session', bridge: 'one'));
      await save(saved, _key(1, 'session', bridge: 'two'));
      await save(saved, _key(1, 'other'));
      // One still being written goes too.
      final pending = save(saved, _key(1, 'session', bridge: 'three'));
      await saved.forget(_key(1, 'session'));
      await pending;
      expect(
        await saved
            .readHost(1)
            .map((reopened) => reopened.chat.key.acpSessionId)
            .toList(),
        ['other'],
      );
    });

    test('a deleted host keeps nothing and saves nothing more', () async {
      final saved = store();
      await save(saved, _key(1, 'session'));
      await save(saved, _key(12, 'session'));
      await saved.forgetHost(1);
      expect(await save(saved, _key(1, 'session')), isFalse);
      expect(await saved.readHost(1).toList(), isEmpty);
      expect(await saved.readHost(12).toList(), hasLength(1));
    });

    test('keeps within its limits', () async {
      final saved = store(maxChatBytes: 4000);
      await save(saved, _key(1, 'session'));
      expect(files(), hasLength(1));
      // Too large now, so the old copy is of no use either.
      expect(await save(saved, _key(1, 'session'), 'x' * 4000), isFalse);
      expect(files(), isEmpty);

      await save(saved, _key(1, 'a'));
      final size = files().single.lengthSync();
      final small = store(maxTotalBytes: size * 2 + size ~/ 2);
      files().single.setLastModifiedSync(DateTime(2026));
      for (final session in ['b', 'c']) {
        await save(small, _key(1, session));
      }
      expect(files(), hasLength(2));
      expect(await small.read(_key(1, 'a')), isNull);

      // What a save that was cut short left takes no room from the others.
      final leftover = File('${files().first.path}.tmp')
        ..writeAsBytesSync(List.filled(size * 2, 0))
        ..setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
      expect(await small.readHost(1).toList(), hasLength(2));
      expect(leftover.existsSync(), isFalse);

      final later = store(
        clock: () => DateTime.now().add(const Duration(days: 8)),
      );
      expect(await later.read(_key(1, 'b')), isNull);
      expect(files(), hasLength(1));
      expect(await later.readHost(1).toList(), isEmpty);
      expect(files(), isEmpty);
    });

    test('compresses a chat, but limits its size before that', () async {
      final key = _key(1, 'session');
      final text = 'word ' * 20000;
      expect(await save(store(maxChatBytes: 50000), key, text), isFalse);
      expect(files(), isEmpty);

      expect(await save(store(), key, text), isTrue);
      expect(files().single.lengthSync(), lessThan(20000));
      expect(_textOf((await store().read(key))!), text);
    });

    test('opens a copy that was saved without compression', () async {
      final key = _key(1, 'session');
      final text = 'word ' * 20000;
      await save(store(), key, text);
      final file = files().single;

      // The same chat, packed the way earlier builds did.
      final bytes = await file.readAsBytes();
      final headerEnd = bytes.indexOf(0x0a);
      final header = ascii.decode(bytes.sublist(0, headerEnd));
      final chatKey = SecretKeyData(
        base64Decode((await secrets.decryptNullable(header))!),
      );
      final cipher = AesGcm.with256bits();
      final json = gzip.decode(
        await cipher.decrypt(
          SecretBox(
            bytes.sublist(headerEnd + 29),
            nonce: bytes.sublist(headerEnd + 1, headerEnd + 13),
            mac: Mac(bytes.sublist(headerEnd + 13, headerEnd + 29)),
          ),
          secretKey: chatKey,
        ),
      );
      final box = await cipher.encrypt(
        GZipCodec(level: 0).encode(json),
        secretKey: chatKey,
      );
      await file.writeAsBytes([
        ...bytes.take(headerEnd + 1),
        ...box.nonce,
        ...box.mac.bytes,
        ...box.cipherText,
      ]);
      expect(file.lengthSync(), greaterThan(json.length));

      expect(_textOf((await store().read(key))!), text);
    });

    test('deletes all that a closed window ran', () async {
      final saved = store();
      await save(saved, _key(1, 'session', bridge: 'closed'));
      await save(saved, _key(1, 'fork', bridge: 'closed'));
      await save(saved, _key(1, 'session', bridge: 'open'));
      await save(saved, _key(12, 'session', bridge: 'closed'));
      await saved.forgetBridge(1, 'closed');
      expect(
        [
          for (final host in [1, 12])
            for (final reopened in await saved.readHost(host).toList())
              (host, reopened.chat.key.bridgeId),
        ],
        [(1, 'open'), (12, 'closed')],
      );
    });

    test('a file it cannot trust is deleted, not shown', () async {
      final key = _key(1, 'session');
      final saved = store();
      await save(saved, key);
      final file = files().single;
      final intact = await file.readAsBytes();

      await file.writeAsBytes([...intact]..last ^= 1);
      expect(await saved.read(key), isNull);
      expect(files(), isEmpty);

      // Another chat's file under this chat's name.
      await save(saved, _key(1, 'other'));
      await files().single.rename(file.path);
      expect(await saved.read(key), isNull);
      expect(files(), isEmpty);

      await file.writeAsBytes(utf8.encode('{"version":1}'));
      expect(await saved.read(key), isNull);
      expect(files(), isEmpty);

      // Left by a save that was cut short.
      await File('${file.path}.tmp').writeAsBytes(intact);
      expect(await saved.readHost(1).toList(), isEmpty);
      expect(files(), isEmpty);
    });

    test('another app key reads nothing', () async {
      final key = _key(1, 'session');
      await save(store(), key);
      secrets = SecretEncryptionService.forTesting();
      expect(await store().read(key), isNull);
    });

    test('failures are reported without what they were about', () async {
      final broken = AcpSavedChatStore(
        secrets,
        baseDirectory: () => throw const FileSystemException('no', '/secret'),
        diagnostics: diagnostics,
      );
      expect(await save(broken, _key(1, 'session')), isFalse);
      expect(await broken.read(_key(1, 'session')), isNull);
      expect(await broken.readHost(1).toList(), isEmpty);
      await broken.forget(_key(1, 'session'));
      final log = diagnostics.exportText();
      expect(log, contains('storage_failed'));
      expect(log, isNot(contains('secret')));
    });
  });
}
