// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:monkeyssh/domain/models/acp_registry.dart';
import 'package:monkeyssh/domain/services/acp_registry_service.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';

Map<String, Object?> _sampleRegistryJson() => <String, Object?>{
  'version': '1.0.0',
  'agents': <Object?>[
    <String, Object?>{
      'id': 'github-copilot-cli',
      'name': 'GitHub Copilot',
      'version': '1.0.120',
      'description': "GitHub's AI pair programmer",
      'repository': 'https://github.com/github/copilot-cli',
      'website': 'https://github.com/features/copilot/cli/',
      'authors': ['GitHub'],
      'license': 'proprietary',
      'license_url':
          'https://github.com/github/copilot-cli/blob/main/LICENSE.md',
      'icon': 'https://cdn.agentclientprotocol.com/registry/v1/latest/github-copilot-cli.svg',
      'distribution': <String, Object?>{
        'npx': <String, Object?>{
          'package': '@github/copilot@1.0.120',
          'args': ['--acp'],
        },
      },
    },
    <String, Object?>{
      'id': 'fast-agent',
      'name': 'fast-agent',
      'version': '0.10.66',
      'description':
          'Code and build agents with comprehensive multi-provider support',
      'repository': 'https://github.com/evalstate/fast-agent',
      'website': 'https://fast-agent.ai',
      'authors': ['enquiries@fast-agent.ai'],
      'license': 'Apache 2.0',
      'license_url':
          'https://github.com/evalstate/fast-agent/blob/main/LICENSE',
      'icon': 'https://cdn.agentclientprotocol.com/registry/v1/latest/fast-agent.svg',
      'distribution': <String, Object?>{
        'uvx': <String, Object?>{
          'package': 'fast-agent-acp==0.10.66',
          'args': ['-x'],
          'env': <String, Object?>{'FAST_AGENT_MODEL': 'codexplan'},
        },
      },
    },
    <String, Object?>{
      'id': 'claude-acp',
      'name': 'Claude Agent',
      'version': '0.114.0',
      'description': "ACP wrapper for Anthropic's Claude",
      'repository': 'https://github.com/agentclientprotocol/claude-agent-acp',
      'authors': ['Anthropic', 'Zed Industries', 'JetBrains'],
      'license': 'proprietary',
      'license_url': 'https://github.com/agentclientprotocol/claude-agent-acp/blob/main/LICENSE',
      'icon': 'https://cdn.agentclientprotocol.com/registry/v1/latest/claude-acp.svg',
      'distribution': <String, Object?>{
        'binary': <String, Object?>{
          'darwin-aarch64': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-darwin-arm64.zip',
            'cmd': './claude-agent-acp',
            'sha256': 'D4067E15C865A7A1FDD0025BFD1623201378B7EAE678402E2393C5A6A11AA508',
          },
          'linux-x86_64': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-linux-x64.tar.gz',
            'cmd': './claude-agent-acp',
            'sha256': '330fdfdccb85218f0d301589cb0743a40685578092b7fc67e21601bc6a017ad1',
          },
          'linux-aarch64-musl': <String, Object?>{
            'archive': 'https://github.com/agentclientprotocol/claude-agent-acp/releases/download/v0.114.0/claude-agent-acp-linux-arm64-musl.tar.gz',
            'cmd': './bin/claude-agent-acp',
            'args': ['--stdio'],
            'env': <String, Object?>{'ANTHROPIC_API_KEY': ''},
          },
        },
        'npx': <String, Object?>{
          'package': '@agentclientprotocol/claude-agent-acp@0.114.0',
        },
      },
    },
  ],
  'extensions': <Object?>[],
};

class _RecordingDiagnosticsLogger implements DiagnosticsLogger {
  final events =
      <
        ({
          String level,
          String category,
          String message,
          Map<String, Object?> fields,
        })
      >[];

  @override
  void debug(
    String category,
    String message, {
    Map<String, Object?> fields = const <String, Object?>{},
  }) => events.add((
    level: 'debug',
    category: category,
    message: message,
    fields: fields,
  ));

  @override
  void info(
    String category,
    String message, {
    Map<String, Object?> fields = const <String, Object?>{},
  }) => events.add((
    level: 'info',
    category: category,
    message: message,
    fields: fields,
  ));

  @override
  void warning(
    String category,
    String message, {
    Map<String, Object?> fields = const <String, Object?>{},
  }) => events.add((
    level: 'warning',
    category: category,
    message: message,
    fields: fields,
  ));

  @override
  void error(
    String category,
    String message, {
    Map<String, Object?> fields = const <String, Object?>{},
  }) => events.add((
    level: 'error',
    category: category,
    message: message,
    fields: fields,
  ));
}

void main() {
  group('AcpRegistry models & validation', () {
    test('parses live registry.json schema faithfully', () {
      final catalog = AcpRegistryCatalog.fromJson(_sampleRegistryJson());
      expect(catalog.version, '1.0.0');
      expect(catalog.agents, hasLength(3));

      final copilot = catalog.agents[0];
      expect(copilot.id, 'github-copilot-cli');
      expect(copilot.name, 'GitHub Copilot');
      expect(copilot.version, '1.0.120');
      expect(copilot.authors, ['GitHub']);
      expect(copilot.license, 'proprietary');
      expect(
        copilot.licenseUrl,
        'https://github.com/github/copilot-cli/blob/main/LICENSE.md',
      );
      expect(
        copilot.iconUrl,
        'https://cdn.agentclientprotocol.com/registry/v1/latest/github-copilot-cli.svg',
      );
      expect(copilot.distribution.npx?.package, '@github/copilot@1.0.120');
      expect(copilot.distribution.npx?.args, ['--acp']);
      expect(copilot.distribution.uvx, isNull);
      expect(copilot.distribution.binaries, isEmpty);

      final fastAgent = catalog.agents[1];
      expect(fastAgent.distribution.uvx?.package, 'fast-agent-acp==0.10.66');
      expect(fastAgent.distribution.uvx?.args, ['-x']);
      expect(fastAgent.distribution.uvx?.env, {
        'FAST_AGENT_MODEL': 'codexplan',
      });

      final claude = catalog.agents[2];
      expect(
        claude.distribution.npx?.package,
        '@agentclientprotocol/claude-agent-acp@0.114.0',
      );
      expect(
        claude.distribution.binaries.keys,
        containsAll(['darwin-aarch64', 'linux-x86_64', 'linux-aarch64-musl']),
      );
      expect(
        claude.distribution.binaries['darwin-aarch64']?.sha256,
        'd4067e15c865a7a1fdd0025bfd1623201378b7eae678402e2393c5a6a11aa508',
      );
      expect(claude.distribution.hasVerifiedBinary, isTrue);
    });

    test('enforces https-only URLs and rejects unsafe schemes', () {
      expect(
        isValidAcpRegistryHttpsUrl('https://example.com/a.tar.gz'),
        isTrue,
      );
      for (final badUrl in const [
        'http://example.com/a.tar.gz',
        'file:///etc/passwd',
        'javascript:alert(1)',
        'https://user:pass@example.com/a.tar.gz',
        'https://example.com/with space',
        'https://',
        '',
      ]) {
        expect(isValidAcpRegistryHttpsUrl(badUrl), isFalse, reason: badUrl);
        expect(
          () => AcpRegistryBinaryTarget.fromJson(<String, Object?>{
            'archive': badUrl,
            'cmd': './agent',
          }),
          throwsFormatException,
          reason: badUrl,
        );
      }

      for (final field in const [
        'repository',
        'website',
        'icon',
        'license_url',
      ]) {
        final raw = <String, Object?>{
          'id': 'safe-agent',
          'name': 'Safe Agent',
          'version': '1.0.0',
          'description': 'Test',
          field: 'http://insecure.example.com/resource',
          'distribution': <String, Object?>{
            'npx': <String, Object?>{'package': 'safe-agent@1.0.0'},
          },
        };
        expect(
          () => AcpRegistryAgent.fromJson(raw),
          throwsFormatException,
          reason: field,
        );
      }
    });

    test('rejects shell metacharacters and traversal in id, version, cmd, and sha256', () {
      for (final badId in const [
        'bad;rm -rf /',
        r'bad$(whoami)',
        'bad`id`',
        '../escape',
        'a/b',
        'has space',
        '',
      ]) {
        expect(() => validateAcpRegistryId(badId), throwsFormatException);
      }

      for (final badVersion in const [
        '1.0.0;id',
        '1.0.0|cat',
        '../1.0.0',
        '1.0.0/extra',
        '1.0.0 test',
      ]) {
        expect(
          () => validateAcpRegistryVersion(badVersion),
          throwsFormatException,
        );
      }

      for (final badSha in ['short', 'g' * 64, 'a' * 63, 'a' * 65, '']) {
        expect(() => validateAcpRegistrySha256(badSha), throwsFormatException);
      }

      expect(
        validateAcpRegistryBinaryCmd('./claude-agent-acp'),
        'claude-agent-acp',
      );
      expect(validateAcpRegistryBinaryCmd('./bin/agent'), 'bin/agent');
      for (final badCmd in const [
        '/usr/bin/agent',
        '~/agent',
        r'C:\agent.exe',
        '../escape',
        'bin/../../escape',
        'bin//agent',
        './',
        '',
      ]) {
        expect(
          () => validateAcpRegistryBinaryCmd(badCmd),
          throwsFormatException,
          reason: badCmd,
        );
      }
    });

    test('maps OS and architecture to ACP Registry platform keys', () {
      expect(
        resolveAcpRegistryPlatformKey('Darwin', 'arm64'),
        'darwin-aarch64',
      );
      expect(
        resolveAcpRegistryPlatformKey('macOS', 'aarch64'),
        'darwin-aarch64',
      );
      expect(
        resolveAcpRegistryPlatformKey('Darwin', 'x86_64'),
        'darwin-x86_64',
      );
      expect(
        resolveAcpRegistryPlatformKey('Linux', 'aarch64'),
        'linux-aarch64',
      );
      expect(resolveAcpRegistryPlatformKey('Linux', 'amd64'), 'linux-x86_64');
      expect(
        resolveAcpRegistryPlatformKey('Linux', 'x86_64', musl: true),
        'linux-x86_64-musl',
      );
      expect(
        resolveAcpRegistryPlatformKey('Linux', 'arm64', musl: true),
        'linux-aarch64-musl',
      );
      expect(
        resolveAcpRegistryPlatformKey('Windows', 'amd64'),
        'windows-x86_64',
      );
      expect(
        resolveAcpRegistryPlatformKey('Windows', 'arm64'),
        'windows-aarch64',
      );
      expect(resolveAcpRegistryPlatformKey('FreeBSD', 'x86_64'), isNull);
      expect(resolveAcpRegistryPlatformKey('Linux', 'riscv64'), isNull);

      final catalog = AcpRegistryCatalog.fromJson(_sampleRegistryJson());
      final claude = catalog.agents[2];
      expect(
        claude.distribution.binaryTargetForPlatform('Darwin', 'arm64'),
        isNotNull,
      );
      // Non-musl linux-aarch64 falls back to static linux-aarch64-musl target.
      expect(
        claude.distribution
            .binaryTargetForPlatform('Linux', 'arm64')
            ?.normalizedRelativeCmd,
        'bin/claude-agent-acp',
      );
    });

    test(
      'converts npx, uvx, and binary agents into unapproved custom definitions',
      () {
        final catalog = AcpRegistryCatalog.fromJson(_sampleRegistryJson());

        final copilotDef = catalog.agents[0].toCustomProviderDefinition(
          distributionKind: AcpRegistryDistributionKind.npx,
        );
        expect(copilotDef.id, 'registry-github-copilot-cli');
        expect(copilotDef.label, 'GitHub Copilot');
        expect(copilotDef.launchCommand.executable, 'npx');
        expect(copilotDef.launchCommand.arguments, [
          '--yes',
          '@github/copilot@1.0.120',
          '--acp',
        ]);
        expect(copilotDef.isCommandApproved, isFalse);

        final fastAgentDef = catalog.agents[1].toCustomProviderDefinition(
          distributionKind: AcpRegistryDistributionKind.uvx,
          takenIds: const {'registry-fast-agent'},
        );
        expect(fastAgentDef.id, 'registry-fast-agent-2');
        expect(fastAgentDef.launchCommand.executable, 'uvx');
        expect(fastAgentDef.launchCommand.arguments, [
          'fast-agent-acp==0.10.66',
          '-x',
        ]);
        expect(fastAgentDef.environmentVariableNames, ['FAST_AGENT_MODEL']);
        expect(fastAgentDef.isCommandApproved, isFalse);

        final claudeBinaryDef = catalog.agents[2].toCustomProviderDefinition(
          distributionKind: AcpRegistryDistributionKind.binary,
          platformKey: 'linux-aarch64-musl',
          installedBinaryPath: '/home/dev/.local/share/monkeyssh/acp-registry/claude-acp/0.114.0/bin/claude-agent-acp',
        );
        expect(claudeBinaryDef.id, 'registry-claude-acp');
        expect(
          claudeBinaryDef.launchCommand.executable,
          '/home/dev/.local/share/monkeyssh/acp-registry/claude-acp/0.114.0/bin/claude-agent-acp',
        );
        expect(claudeBinaryDef.launchCommand.arguments, ['--stdio']);
        expect(claudeBinaryDef.environmentVariableNames, ['ANTHROPIC_API_KEY']);
        expect(claudeBinaryDef.isCommandApproved, isFalse);
      },
    );

    test('builds safe POSIX-quoted binary install commands with fail-closed checksum & containment checks', () {
      final catalog = AcpRegistryCatalog.fromJson(_sampleRegistryJson());
      final claude = catalog.agents[2];

      final zipCommand = buildAcpRegistryBinaryInstallCommand(
        agent: claude,
        target: claude.distribution.binaries['darwin-aarch64']!,
      );
      expect(zipCommand, startsWith('(\nset -eu\n'));
      expect(zipCommand, endsWith('\n)'));
      expect(zipCommand, contains(r'curl -fsSL -o "$tmp" '));
      expect(
        zipCommand,
        contains(
          "expected='d4067e15c865a7a1fdd0025bfd1623201378b7eae678402e2393c5a6a11aa508'",
        ),
      );
      expect(zipCommand, contains('sha256sum'));
      expect(zipCommand, contains('shasum -a 256'));
      expect(zipCommand, contains('Archive SHA-256 checksum mismatch.'));
      expect(zipCommand, contains(r'unzip -oq "$tmp" -d "$dest"'));
      expect(zipCommand, contains('.local/share/monkeyssh/acp-registry/'));
      expect(zipCommand, contains("'claude-acp'/'0.114.0'"));
      expect(
        zipCommand,
        contains('Extracted executable escapes install directory.'),
      );
      expect(zipCommand, contains(r'if [ -L "$resolved" ]; then'));
      expect(zipCommand, contains(r'chmod +x "$resolved"'));
      expect(zipCommand, contains(r'''printf '%s\n' "$resolved"'''));

      final tarCommand = buildAcpRegistryBinaryInstallCommand(
        agent: claude,
        target: claude.distribution.binaries['linux-x86_64']!,
      );
      expect(tarCommand, contains(r'tar -xzf "$tmp" -C "$dest"'));
      expect(tarCommand, contains('sha256sum'));

      final unsignedCommand = buildAcpRegistryBinaryInstallCommand(
        agent: claude,
        target: claude.distribution.binaries['linux-aarch64-musl']!,
      );
      expect(unsignedCommand, contains(r'tar -xzf "$tmp" -C "$dest"'));
      expect(unsignedCommand, isNot(contains('expected=')));
      expect(unsignedCommand, contains("cmd_rel='bin/claude-agent-acp'"));

      final unsupportedArchiveTarget = AcpRegistryBinaryTarget(
        archive: 'https://example.com/release/agent.tar.xz',
        cmd: './agent',
      );
      expect(
        () => buildAcpRegistryBinaryInstallCommand(
          agent: claude,
          target: unsupportedArchiveTarget,
        ),
        throwsFormatException,
      );
    });

    test('searches across name, id, description, and authors and detects configured agents', () {
      final catalog = AcpRegistryCatalog.fromJson(_sampleRegistryJson());
      expect(catalog.search('anthropic').map((a) => a.id), ['claude-acp']);
      expect(catalog.search('pair programmer').map((a) => a.id), [
        'github-copilot-cli',
      ]);
      expect(catalog.search('fast-agent evalstate'), isEmpty);
      expect(catalog.search('fast-agent apache'), isEmpty);
      expect(catalog.search('fast-agent multi-provider').map((a) => a.id), [
        'fast-agent',
      ]);

      final configuredDef = catalog.agents[0].toCustomProviderDefinition(
        distributionKind: AcpRegistryDistributionKind.npx,
      );
      expect(
        isAcpRegistryAgentConfigured(catalog.agents[0], [configuredDef]),
        isTrue,
      );
      expect(
        isAcpRegistryAgentConfigured(catalog.agents[1], [configuredDef]),
        isFalse,
      );
    });
  });

  group('AcpRegistryService', () {
    test('fetches catalog, caches within TTL, refreshes on expiry and forceRefresh', () async {
      var now = DateTime.utc(2026, 4, 1, 12);
      var requestCount = 0;
      final diagnostics = _RecordingDiagnosticsLogger();
      final client = MockClient((request) async {
        requestCount += 1;
        expect(request.url, defaultAcpRegistryUri);
        expect(request.headers['Accept'], 'application/json');
        return http.Response(jsonEncode(_sampleRegistryJson()), 200);
      });
      final service = AcpRegistryService(
        client: client,
        clock: () => now,
        diagnostics: diagnostics,
      );

      final first = await service.fetchCatalog();
      expect(first.agents, hasLength(3));
      expect(requestCount, 1);

      // Within 15-minute TTL -> served from cache.
      now = now.add(const Duration(minutes: 14));
      final cached = await service.fetchCatalog();
      expect(cached.agents, hasLength(3));
      expect(requestCount, 1);

      // Force refresh bypasses TTL.
      final forced = await service.fetchCatalog(forceRefresh: true);
      expect(forced.agents, hasLength(3));
      expect(requestCount, 2);

      // Past 15-minute TTL -> re-fetches automatically.
      now = now.add(const Duration(minutes: 16));
      await service.fetchCatalog();
      expect(requestCount, 3);

      // Diagnostics contain only safe metadata (no URLs or agent names).
      final serializedEvents = diagnostics.events
          .map((e) => '${e.category}:${e.message}:${e.fields}')
          .join('\n');
      expect(serializedEvents, contains('fetch_succeeded'));
      expect(serializedEvents, contains('agentCount: 3'));
      expect(serializedEvents, isNot(contains('cdn.agentclientprotocol.com')));
      expect(serializedEvents, isNot(contains('GitHub Copilot')));
      expect(serializedEvents, isNot(contains('FAST_AGENT_MODEL')));
    });

    test('deduplicates concurrent in-flight fetches', () async {
      var requestCount = 0;
      final gate = Completer<void>();
      final client = MockClient((request) async {
        requestCount += 1;
        await gate.future;
        return http.Response(jsonEncode(_sampleRegistryJson()), 200);
      });
      final service = AcpRegistryService(client: client);

      final futureA = service.fetchCatalog();
      final futureB = service.fetchCatalog();
      gate.complete();

      final results = await Future.wait([futureA, futureB]);
      expect(requestCount, 1);
      expect(results[0].agents, hasLength(3));
      expect(results[1].agents, hasLength(3));
    });

    test('skips invalid entries in live catalog while rejecting completely invalid catalogs', () async {
      final mixedPayload = <String, Object?>{
        'version': '1.0.0',
        'agents': <Object?>[
          (_sampleRegistryJson()['agents']! as List<Object?>).first,
          <String, Object?>{
            'id': 'evil;rm -rf /',
            'name': 'Bad Agent',
            'version': '1.0.0',
            'description': 'Unsafe id',
            'distribution': <String, Object?>{
              'npx': <String, Object?>{'package': 'bad@1.0.0'},
            },
          },
          <String, Object?>{
            'id': 'http-agent',
            'name': 'HTTP Agent',
            'version': '1.0.0',
            'description': 'Insecure archive',
            'distribution': <String, Object?>{
              'binary': <String, Object?>{
                'linux-x86_64': <String, Object?>{
                  'archive': 'http://insecure.example.com/agent.tar.gz',
                  'cmd': './agent',
                },
              },
            },
          },
        ],
      };

      final service = AcpRegistryService(
        client: MockClient(
          (_) async => http.Response(jsonEncode(mixedPayload), 200),
        ),
      );
      final catalog = await service.fetchCatalog();
      expect(catalog.agents.map((a) => a.id), ['github-copilot-cli']);
      expect(catalog.skippedAgentCount, 2);

      final allInvalidService = AcpRegistryService(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'version': '1.0.0',
              'agents': <Object?>[
                <String, Object?>{
                  'id': 'bad',
                  'name': 'Bad',
                  'version': '1.0.0',
                  'repository': 'javascript:alert(1)',
                  'distribution': <String, Object?>{
                    'npx': <String, Object?>{'package': 'bad@1.0.0'},
                  },
                },
              ],
            }),
            200,
          ),
        ),
      );
      await expectLater(
        allInvalidService.fetchCatalog(),
        throwsA(isA<AcpRegistryFetchException>()),
      );
    });

    test(
      'enforces maxResponseBytes for both declared and streamed responses',
      () async {
        final oversizedJson = jsonEncode(_sampleRegistryJson());
        final declaredService = AcpRegistryService(
          maxResponseBytes: 64,
          client: MockClient(
            (_) async => http.Response(
              oversizedJson,
              200,
              headers: <String, String>{
                'content-length': '${oversizedJson.length}',
              },
            ),
          ),
        );
        await expectLater(
          declaredService.fetchCatalog(),
          throwsA(
            isA<AcpRegistryFetchException>().having(
              (e) => e.message,
              'message',
              contains('maximum allowed size'),
            ),
          ),
        );

        final streamedService = AcpRegistryService(
          maxResponseBytes: 64,
          client: MockClient.streaming(
            (request, _) async => http.StreamedResponse(
              Stream<List<int>>.fromIterable([
                utf8.encode(oversizedJson.substring(0, 40)),
                utf8.encode(oversizedJson.substring(40)),
              ]),
              200,
            ),
          ),
        );
        await expectLater(
          streamedService.fetchCatalog(),
          throwsA(
            isA<AcpRegistryFetchException>().having(
              (e) => e.message,
              'message',
              contains('maximum allowed size'),
            ),
          ),
        );
      },
    );

    test('handles HTTP errors, invalid JSON, network failures, timeouts, and non-HTTPS URIs', () async {
      expect(
        () => AcpRegistryService(
          registryUri: Uri.parse(
            'http://cdn.agentclientprotocol.com/registry.json',
          ),
        ),
        throwsFormatException,
      );

      final http503 = AcpRegistryService(
        client: MockClient((_) async => http.Response('unavailable', 503)),
      );
      await expectLater(
        http503.fetchCatalog(),
        throwsA(
          isA<AcpRegistryFetchException>().having(
            (e) => e.statusCode,
            'statusCode',
            503,
          ),
        ),
      );

      final badJson = AcpRegistryService(
        client: MockClient((_) async => http.Response('{not-json', 200)),
      );
      await expectLater(
        badJson.fetchCatalog(),
        throwsA(isA<AcpRegistryFetchException>()),
      );

      final networkFailure = AcpRegistryService(
        client: MockClient((_) async => throw http.ClientException('offline')),
      );
      await expectLater(
        networkFailure.fetchCatalog(),
        throwsA(isA<AcpRegistryFetchException>()),
      );

      final timedOut = AcpRegistryService(
        timeout: const Duration(milliseconds: 30),
        client: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          return http.Response(jsonEncode(_sampleRegistryJson()), 200);
        }),
      );
      await expectLater(
        timedOut.fetchCatalog(),
        throwsA(
          isA<AcpRegistryFetchException>().having(
            (e) => e.isTimeout,
            'isTimeout',
            isTrue,
          ),
        ),
      );
    });
  });
}
