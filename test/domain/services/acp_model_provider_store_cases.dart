// ignore_for_file: public_member_api_docs

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_model_provider_override.dart';
import 'package:monkeyssh/domain/services/acp_model_provider_store.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

const _route = AcpModelProviderOverride.route(
  providerId: 'main',
  apiType: 'anthropic',
  baseUrl: 'https://gateway.example.com/v1',
  headers: [AcpMcpNameValue(name: 'Authorization', value: 'Bearer s3cret')],
);

/// Registers tests for saved model provider settings and their validation.
void registerDomainServicesAcpModelProviderStoreTests() {
  group('AcpModelProviderValidation.baseUrl', () {
    test('accepts https anywhere', () {
      expect(
        AcpModelProviderValidation.baseUrl('https://api.example.com/v1'),
        isNull,
      );
    });

    test('accepts http only for the host itself or a private network', () {
      for (final url in [
        'http://localhost:11434',
        'http://gpu.localhost',
        'http://127.0.0.1:8000/v1',
        'http://10.1.2.3',
        'http://172.16.0.9',
        'http://172.31.255.1',
        'http://192.168.1.20:8080',
        'http://169.254.10.1',
        'http://100.101.102.103',
        'http://[::1]:8000',
        'http://[fd12:3456::1]',
        'http://[fe80::1]',
        'http://studio.local:1234',
        'http://llm.internal',
        'http://box.home.arpa',
      ]) {
        expect(AcpModelProviderValidation.baseUrl(url), isNull, reason: url);
      }
      for (final url in [
        'http://api.example.com',
        'http://8.8.8.8',
        'http://172.32.0.1',
        'http://100.128.0.1',
        'http://[2001:db8::1]',
        'http://localhost.example.com',
      ]) {
        expect(
          AcpModelProviderValidation.baseUrl(url),
          contains('https://'),
          reason: url,
        );
      }
    });

    test('rejects other schemes, missing hosts, and credentials', () {
      expect(AcpModelProviderValidation.baseUrl(''), 'Enter the base URL.');
      expect(
        AcpModelProviderValidation.baseUrl('ftp://example.com'),
        'Enter an https:// URL.',
      );
      expect(
        AcpModelProviderValidation.baseUrl('https://'),
        'Enter an https:// URL.',
      );
      expect(
        AcpModelProviderValidation.baseUrl('https://user:key@example.com'),
        'Put credentials in a header, not the URL.',
      );
    });
  });

  group('AcpModelProviderValidation.override', () {
    test('checks the API type against the supported list', () {
      expect(
        AcpModelProviderValidation.override(
          _route,
          supported: const ['bedrock'],
        ),
        'This provider does not support that API type.',
      );
      expect(
        AcpModelProviderValidation.override(
          _route,
          supported: const ['anthropic'],
        ),
        isNull,
      );
    });

    test('rejects a repeated or invalid header name', () {
      expect(
        AcpModelProviderValidation.override(
          const AcpModelProviderOverride.route(
            providerId: 'main',
            apiType: 'anthropic',
            baseUrl: 'https://gateway.example.com',
            headers: [
              AcpMcpNameValue(name: 'X-Key', value: 'a'),
              AcpMcpNameValue(name: 'x-key', value: 'b'),
            ],
          ),
        ),
        'Each header name can appear once.',
      );
      expect(
        AcpModelProviderValidation.override(
          const AcpModelProviderOverride.route(
            providerId: 'main',
            apiType: 'anthropic',
            baseUrl: 'https://gateway.example.com',
            headers: [AcpMcpNameValue(name: 'Bad Name', value: 'a')],
          ),
        ),
        'Invalid header name.',
      );
    });

    test('a disabled provider needs only its id', () {
      expect(
        AcpModelProviderValidation.override(
          const AcpModelProviderOverride.disabled('openai'),
        ),
        isNull,
      );
    });

    test('toString never shows the URL or header values', () {
      expect(_route.toString(), isNot(contains('gateway')));
      expect(_route.toString(), isNot(contains('s3cret')));
    });
  });

  group('AcpModelProviderStore', () {
    late AppDatabase database;
    late SettingsService settings;
    late AcpModelProviderStore store;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(database);
      store = AcpModelProviderStore(
        settings,
        SecretEncryptionService.forTesting(),
      );
    });

    tearDown(() => database.close());

    String rowKey(int hostId, String agentId) =>
        '${SettingKeys.acpModelProvidersPrefix}[$hostId,"$agentId"]';

    test('saves header values encrypted and reads them back', () async {
      await store.save(1, 'builtin:claude-code', _route);

      final raw = await settings.getString(rowKey(1, 'builtin:claude-code'));
      expect(raw, isNotNull);
      expect(raw, isNot(contains('s3cret')));
      expect(raw, contains('ENCv1:'));
      expect(raw, contains('https://gateway.example.com/v1'));

      final read = await store.read(1, 'builtin:claude-code');
      expect(read, [_route]);
      expect(read.single.headerMap, {'Authorization': 'Bearer s3cret'});
      expect(await store.read(1, 'builtin:claude-code', strict: true), [
        _route,
      ]);
    });

    test('only strict reads reject damaged routing instead of treating it as absent', () async {
      expect(await store.read(1, 'agent', strict: true), isEmpty);
      for (final raw in ['[', '[{}]', '[{"providerId":"main","headers":[]}]']) {
        await settings.setString(rowKey(1, 'agent'), raw);
        expect(await store.read(1, 'agent'), isEmpty);
        await expectLater(
          store.read(1, 'agent', strict: true),
          throwsA(anything),
        );
      }
    });

    test('keeps settings apart per host and agent', () async {
      await store.save(1, 'builtin:claude-code', _route);
      await store.save(
        2,
        'builtin:claude-code',
        const AcpModelProviderOverride.disabled('main'),
      );

      expect(await store.read(1, 'builtin:codex'), isEmpty);
      expect(await store.read(1, 'builtin:claude-code'), [_route]);
      expect(await store.read(2, 'builtin:claude-code'), [
        const AcpModelProviderOverride.disabled('main'),
      ]);
    });

    test('replaces a provider and forgets it', () async {
      await store.save(1, 'agent', _route);
      await store.save(
        1,
        'agent',
        const AcpModelProviderOverride.disabled('main'),
      );
      expect(await store.read(1, 'agent'), [
        const AcpModelProviderOverride.disabled('main'),
      ]);

      await store.remove(1, 'agent', 'main');
      expect(await store.read(1, 'agent'), isEmpty);
      expect(await settings.getString(rowKey(1, 'agent')), isNull);
    });

    test('refuses an invalid setting without writing it', () async {
      await expectLater(
        store.save(
          1,
          'agent',
          const AcpModelProviderOverride.route(
            providerId: 'main',
            apiType: 'anthropic',
            baseUrl: 'http://api.example.com',
          ),
        ),
        throwsA(isA<AcpModelProviderException>()),
      );
      expect(await settings.getString(rowKey(1, 'agent')), isNull);
    });

    test('flags a header value this device cannot decrypt', () async {
      await store.save(1, 'agent', _route);
      final otherDevice = AcpModelProviderStore(
        settings,
        SecretEncryptionService.forTesting(),
      );

      final read = (await otherDevice.read(1, 'agent')).single;
      expect(read.hasUnreadableSecrets, isTrue);
      expect(read.headers.single.value, isEmpty);
      expect(read.baseUrl, 'https://gateway.example.com/v1');
    });
  });
}
