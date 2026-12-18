import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_usage_limit.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/services/agent_usage_parser.dart';

/// Registers tests from agent_usage_parser_test.dart.
void registerDomainServicesAgentUsageParserTests() {
  group('agent_usage_parser', () {
    final now = DateTime.utc(2026, 9, 10);
    String record(Map<String, Object?> values) =>
        '__monkeyssh_usage__=${jsonEncode(values)}';

    group('budget matching', () {
      AcpResetTarget? match(String provider, String model, String error) {
        final limit = classifyAcpUsageLimit(error, null);
        return limit == null
            ? null
            : acpResetTarget(
                providerId: provider,
                model: AcpActiveModel(id: model, label: model),
                limit: limit,
              );
      }

      test('only hard usage failures qualify', () {
        for (final error in [
          'HTTP 429',
          'Rate limit reached',
          'Token limit reached',
          'Session expired',
          'Context window exceeded',
          'Your limit resets tomorrow',
        ]) {
          expect(classifyAcpUsageLimit(error, null), isNull, reason: error);
        }
        expect(
          classifyAcpUsageLimit('Internal error', {
            'error': {'type': 'usage_limit_reached'},
          }),
          AcpUsageLimit.account,
        );
        expect(
          classifyAcpUsageLimit('You have reached your 5-hour limit.', null),
          AcpUsageLimit.session,
        );
      });
      test('a Fable budget cannot stand in for a different model or weekly allowance', () {
        const claude = AcpBuiltinProviderIds.claudeAgent;
        const fableError = 'You’ve hit your weekly Fable limit';
        final fable = match(claude, 'claude-fable-5-2', fableError)!;
        expect(fable.limit, AcpUsageLimit.fable);
        expect(match(claude, 'sonnet', fableError), isNull);
        expect(match(AcpBuiltinProviderIds.codex, 'gpt', fableError), isNull);
        const scoped = AgentUsage(
          status: AgentUsageStatus.available,
          claudeResetsByAccount: {
            'Claude': [
              ClaudeResetGrant(
                kind: ClaudeResetKind.fable,
                count: 1,
                clears: {'fable'},
                key: 'fable',
              ),
            ],
          },
          windows: [
            AgentUsageWindow(label: 'Weekly', usedPercent: 16),
            AgentUsageWindow(label: 'Weekly · Fable 5.2', usedPercent: 100),
          ],
        );
        const main = AgentUsage(
          status: AgentUsageStatus.available,
          windows: [
            AgentUsageWindow(label: 'Weekly', usedPercent: 100),
            AgentUsageWindow(label: 'Weekly · Fable', usedPercent: 45),
          ],
        );
        expect(
          resetForFailedTurn(fable, scoped, now)?.exhausted?.label,
          'Weekly · Fable 5.2',
        );
        expect(resetForFailedTurn(fable, main, now), isNull);
        final ordinary = match(claude, 'sonnet', 'Weekly limit reached')!;
        expect(resetForFailedTurn(ordinary, scoped, now), isNull);
        final generic = match(claude, 'fable', 'Usage limit reached')!;
        expect(resetForFailedTurn(generic, main, now), isNull);
      });

      test(
        'Fable failures match only the selected version and Hermes provider',
        () {
          const error = 'Weekly Fable limit reached';
          const claude = AcpBuiltinProviderIds.claudeAgent;
          const hermes = AcpBuiltinProviderIds.hermes;
          final version52 = match(claude, 'claude-fable-5-2', error)!;
          final version53 = match(claude, 'claude-fable-5.3', error)!;
          final generic = match(claude, 'fable', error)!;
          const grants = [
            ClaudeResetGrant(
              kind: ClaudeResetKind.fable,
              clears: {'fable'},
              count: 1,
            ),
          ];
          const usage = AgentUsage(
            status: AgentUsageStatus.available,
            windows: [
              AgentUsageWindow(label: 'Weekly · Fable 5.2', usedPercent: 40),
              AgentUsageWindow(label: 'Weekly · Fable 5.3', usedPercent: 100),
              AgentUsageWindow(label: 'Weekly · Fable', usedPercent: 100),
            ],
            claudeResetsByAccount: {'Claude': grants},
          );
          expect(resetForFailedTurn(version52, usage, now), isNull);
          expect(resetForFailedTurn(generic, usage, now), isNull);
          expect(
            resetForFailedTurn(version53, usage, now)?.exhausted?.label,
            'Weekly · Fable 5.3',
          );
          const saved = AgentUsage(
            status: AgentUsageStatus.available,
            windows: [
              AgentUsageWindow(
                label: 'Anthropic · Weekly · Fable 5.2',
                usedPercent: 100,
              ),
              AgentUsageWindow(
                label: 'OpenAI Codex · Weekly',
                usedPercent: 100,
              ),
            ],
            claudeResetsByAccount: {'Anthropic': grants},
            resetCreditsByAccount: {'OpenAI Codex': 1},
          );
          final hermesFable = match(
            hermes,
            'anthropic:claude-fable-5-2',
            error,
          )!;
          final hermesCodex = match(
            hermes,
            'openai-codex:gpt-5.4',
            'Weekly limit reached',
          )!;
          expect(
            resetForFailedTurn(hermesFable, saved, now)?.account,
            'Anthropic',
          );
          expect(
            resetForFailedTurn(hermesCodex, saved, now)?.account,
            'OpenAI Codex',
          );
          expect(
            match(hermes, 'custom:openai-codex/gpt', 'Usage limit reached'),
            isNull,
          );
          expect(
            match(
              AcpBuiltinProviderIds.pi,
              'openai-codex:gpt',
              'Usage limit reached',
            ),
            isNull,
          );
        },
      );

      test('Claude groups matching scope, expires old grants and isolates saved accounts', () {
        final key = 'a' * 64;
        final later = 'b' * 64;
        Map<String, Object?> grant(
          String kind,
          List<String> clears,
          String id,
          int days,
        ) => {
          'kind': kind,
          'clears': clears,
          'key': id,
          'count': 1,
          'expiresAt': now.add(Duration(days: days)).toIso8601String(),
        };
        final grants = [
          grant('session', ['session'], later, 8),
          grant('weekly', ['weekly'], later, 7),
          grant('full', ['session', 'weekly'], later, 4),
          grant('fable', ['fable', 'session'], later, 6),
          grant('fable', ['fable', 'session'], key, 1),
          grant('fable', ['fable', 'session'], key, -1),
          grant('fable', ['weekly'], key, 2),
          grant('unknown', ['fable'], key, 2),
        ];
        final usage = parseAgentUsageOutput(
          record({
            'id': 'claude',
            'status': 'available',
            'claudeResets': grants,
            'windows': [
              {'label': 'Weekly · Fable', 'usedPercent': 100},
              {'label': 'Weekly', 'usedPercent': 30},
              {'label': '5 hours', 'usedPercent': 15},
            ],
          }),
          checkedAt: now,
        )['claude']!;
        final options = agentUsageResets('claude', usage, now);
        expect(options, hasLength(4));
        expect(
          options.where((r) => r.offerNow).single.grant!.kind,
          ClaudeResetKind.fable,
        );
        expect(options.first.countLabel, '2 Fable resets available');
        expect(options.first.key, key);
        expect(options.first.expiresAt, now.add(const Duration(days: 1)));
        final after = agentUsageResets(
          'claude',
          usage,
          now.add(const Duration(days: 2)),
        );
        expect(after.first.countLabel, '1 Fable reset available');
        expect(after.first.key, later);
        final saved = parseAgentUsageOutput(
          record({
            'id': 'opencode',
            'status': 'available',
            'windows': [
              {'label': 'Anthropic · Weekly · Fable', 'usedPercent': 100},
            ],
            'claudeResetsByAccount': {'Anthropic': grants, 'Other': grants},
          }),
          checkedAt: now,
        )['opencode']!;
        expect(saved.claudeResetsByAccount.keys, ['Anthropic']);
        expect(
          saved.claudeResetsByAccount['Anthropic']!.every((g) => g.key == null),
          isTrue,
        );
        final handoff = agentUsageResets('opencode', saved, now).first;
        expect(handoff.credits, 2);
        expect(handoff.key, isNull);
      });

      test('a settings-only grant does not hide a later direct reset', () {
        final soon = now.add(const Duration(hours: 1));
        final later = now.add(const Duration(days: 1));
        final usage = AgentUsage(
          status: AgentUsageStatus.available,
          windows: const [AgentUsageWindow(label: 'Weekly', usedPercent: 42)],
          claudeResetsByAccount: {
            'Claude': [
              ClaudeResetGrant(
                kind: ClaudeResetKind.weekly,
                count: 1,
                clears: const {'weekly'},
                expiresAt: soon,
              ),
              ClaudeResetGrant(
                kind: ClaudeResetKind.weekly,
                count: 1,
                clears: const {'weekly'},
                expiresAt: later,
                key: 'ready',
              ),
              const ClaudeResetGrant(
                kind: ClaudeResetKind.weekly,
                count: 1,
                clears: {'weekly'},
                key: 'last',
              ),
            ],
          },
        );
        final option = agentUsageResets('claude', usage, now).single;
        expect(option.expiresAt, soon);
        expect(option.key, 'ready');
        expect(option.grant!.expiresAt, later);
        expect(option.credits, 3);
      });

      test('Claude failures require a usable reset that clears all blocking main limits', () {
        final target = match(
          AcpBuiltinProviderIds.claudeAgent,
          'sonnet',
          'Weekly limit reached',
        )!;
        const weekly = ClaudeResetGrant(
          kind: ClaudeResetKind.weekly,
          clears: {'weekly'},
          count: 1,
          key: 'weekly',
        );
        const full = ClaudeResetGrant(
          kind: ClaudeResetKind.full,
          clears: {'session', 'weekly'},
          count: 1,
          key: 'full',
        );
        const fable = ClaudeResetGrant(
          kind: ClaudeResetKind.fable,
          clears: {'session', 'fable'},
          count: 1,
          key: 'fable',
        );
        AgentUsage sample(
          List<ClaudeResetGrant>? grants, {
          double session = 15,
        }) => AgentUsage(
          status: AgentUsageStatus.available,
          windows: [
            const AgentUsageWindow(label: 'Weekly', usedPercent: 100),
            AgentUsageWindow(label: '5 hours', usedPercent: session),
          ],
          claudeResetsByAccount: {'Claude': ?grants},
        );
        expect(resetForFailedTurn(target, sample(null), now), isNull);
        expect(resetForFailedTurn(target, sample([]), now), isNull);
        expect(resetForFailedTurn(target, sample([fable]), now), isNull);
        expect(
          resetForFailedTurn(target, sample([full, weekly]), now)?.key,
          'weekly',
        );
        expect(
          resetForFailedTurn(
            target,
            sample([weekly, fable], session: 100),
            now,
          ),
          isNull,
        );
        expect(
          resetForFailedTurn(
            target,
            sample([full, weekly], session: 100),
            now,
          )?.key,
          'full',
        );
      });

      test('the active provider must have a matching spent window and banked reset', () {
        const error = 'Weekly limit reached';
        final target = match(
          AcpBuiltinProviderIds.pi,
          'openai-codex/gpt',
          error,
        )!;
        expect(match(AcpBuiltinProviderIds.pi, 'unknown/gpt', error), isNull);
        expect(match(AcpBuiltinProviderIds.copilotCli, 'gpt', error), isNull);
        expect(
          match(AcpBuiltinProviderIds.codex, 'gpt-5', error)?.tool,
          AgentLaunchTool.codex,
        );
        AgentUsage sample(
          String account,
          int count, {
          String label = 'Weekly',
          DateTime? deadline,
        }) => AgentUsage(
          status: AgentUsageStatus.available,
          resetCreditsByAccount: {account: count},
          windows: [
            AgentUsageWindow(
              label: '$account · $label',
              usedPercent: 100,
              resetsAt: deadline,
            ),
          ],
        );
        expect(
          resetForFailedTurn(target, sample('OpenAI Codex', 1), now)?.offerNow,
          isTrue,
        );
        expect(resetForFailedTurn(target, sample('OpenAI', 1), now), isNull);
        expect(
          resetForFailedTurn(
            target,
            sample('OpenAI Codex · Account 1', 1),
            now,
          ),
          isNull,
        );
        expect(
          resetForFailedTurn(target, sample('OpenAI Codex', 0), now),
          isNull,
        );
        expect(
          resetForFailedTurn(
            target,
            sample('OpenAI Codex', 1, label: '5 hours'),
            now,
          ),
          isNull,
        );
        expect(
          resetForFailedTurn(
            target,
            sample('OpenAI Codex', 1, deadline: now),
            now,
          ),
          isNull,
        );
      });
    });

    test('preserves sanitized Retry-After only for throttled responses', () {
      final held = parseAgentUsageOutput(
        record({
          'id': 'claude',
          'status': 'rateLimited',
          'retryAfterSeconds': 900,
        }),
        checkedAt: now,
      )['claude']!;
      expect(held.retryAt, now.add(const Duration(minutes: 15)));
      expect(held.isRateLimited, isTrue);
      final partial = parseAgentUsageOutput(
        record({
          'id': 'pi',
          'status': 'available',
          'retryAfterSeconds': 1200,
          'windows': [
            {'label': 'Weekly', 'usedPercent': 25},
          ],
          'notices': [
            {'provider': 'Anthropic', 'status': 'rateLimited'},
          ],
        }),
        checkedAt: now,
      )['pi']!;
      expect(partial.retryAt, now.add(const Duration(minutes: 20)));
      expect(partial.windows.single.usedPercent, 25);
      for (final invalid in ['900', -1, 0, null]) {
        expect(
          parseAgentUsageOutput(
            record({
              'id': 'claude',
              'status': 'rateLimited',
              'retryAfterSeconds': invalid,
            }),
            checkedAt: now,
          )['claude']!.retryAt,
          isNull,
        );
      }
      expect(
        parseAgentUsageOutput(
          record({
            'id': 'claude',
            'status': 'unavailable',
            'retryAfterSeconds': 900,
          }),
          checkedAt: now,
        )['claude']!.retryAt,
        isNull,
      );
    });

    test(
      'keeps quota windows, unlimited status, reset time, and earned resets',
      () {
        final result = parseAgentUsageOutput(
          record({
            'id': 'codex',
            'status': 'available',
            'resetCredits': 2,
            'windows': [
              {
                'label': '5 hours',
                'usedPercent': 100,
                'resetsAt': '2026-09-10T13:00:00Z',
              },
              {'label': 'Weekly', 'usedPercent': 42.5},
              {'label': 'Chat', 'unlimited': true},
            ],
          }),
          checkedAt: now,
        )['codex']!;
        expect(result.windows, hasLength(3));
        expect(result.windows.first.resetsAt, DateTime.utc(2026, 9, 10, 13));
        expect(result.windows.last.unlimited, isTrue);
        expect(result.windows.last.usedPercent, isNull);
        expect(result.resetCredits, 2);
        expect(result.checkedAt, now);
      },
    );

    test(
      'reset offers require the right account, valid counts and current limits',
      () {
        final key = 'a' * 64;
        AgentUsage parse(String id, Object count, {String? expires}) =>
            parseAgentUsageOutput(
              record({
                'id': id,
                'status': 'available',
                'resetKey': key,
                'resetExpiresAt': expires,
                'resetCredits': count,
                'resetCreditsByAccount': {
                  'OpenAI · Account 1': 1,
                  'OpenAI · Account 2': 0,
                  'untrusted': 3,
                },
                'windows': [
                  {'label': 'Weekly', 'usedPercent': 100},
                  {'label': 'OpenAI · Account 1 · Weekly', 'usedPercent': 60},
                  {'label': 'OpenAI · Account 2 · Weekly', 'usedPercent': 100},
                ],
              }),
              checkedAt: now,
            )[id]!;
        final usage = parse('codex', 2);
        expect(agentUsageResets('codex', usage, now).single.key, key);
        expect(agentUsageResets('codex', usage, now).single.offerNow, isTrue);
        for (final value in [-1, 1.5, '2', 0]) {
          final invalid = agentUsageResets(
            'codex',
            parse('codex', value),
            now,
          ).single;
          expect(invalid.key, isNull);
          expect(invalid.offerNow, isFalse);
        }
        for (final expires in ['bad', '2026-09-09T00:00:00Z']) {
          final expired = parse('codex', 2, expires: expires);
          expect(agentUsageResets('codex', expired, now).single.key, isNull);
        }
        final pi = parse('pi', 2);
        expect(pi.resetKey, isNull);
        expect(pi.resetCreditsByAccount, hasLength(2));
        final saved = agentUsageResets('pi', pi, now);
        expect(saved.first.countLabel, '1 reset available');
        expect(saved.last.credits, 0);
        expect(saved.any((item) => item.offerNow), isFalse);
        expect(agentUsageResets('copilot', usage, now), isEmpty);
        expect(
          agentUsageResets('claude', parse('claude', 2), now).single.key,
          isNull,
        );
      },
    );

    test('malformed records and unknown fields do not leak into usage', () {
      final result = parseAgentUsageOutput(
        [
          'raw credentials and errors are ignored',
          '__monkeyssh_usage__=broken',
          record({
            'id': 'claude',
            'status': 'available',
            'windows': [
              {'label': 'Bad', 'usedPercent': -5},
              {'label': 'Bad', 'usedPercent': '10'},
              {'label': 'Missing'},
            ],
          }),
          record({'id': 'copilot', 'status': 'rateLimited', 'error': 'secret'}),
        ].join('\n'),
        checkedAt: now,
      );
      expect(result['claude']!.status, AgentUsageStatus.unavailable);
      expect(result['claude']!.windows, isEmpty);
      expect(result['copilot']!.status, AgentUsageStatus.rateLimited);
    });
    test('accepts every supported agent and partial provider status', () {
      for (final id in [
        'claude',
        'codex',
        'copilot',
        'opencode',
        'antigravity',
        'cursor',
        'pi',
        'hermes',
        'openclaw',
        'grok',
      ]) {
        final result = parseAgentUsageOutput(
          record({
            'id': id,
            'status': 'available',
            'windows': [
              {
                'label': 'Account limit',
                'restricted': false,
                'resetsAt': '2026-10-01T00:00:00Z',
              },
              {'label': 'Balance', 'remaining': 12.34, 'unit': 'USD'},
            ],
            'notices': [
              {'provider': 'Anthropic', 'status': 'signInRequired'},
            ],
          }),
          checkedAt: now,
        )[id]!;
        expect(result.windows, hasLength(2));
        expect(result.windows.first.usedPercent, isNull);
        expect(result.windows.first.restricted, isFalse);
        expect(result.windows.last.remaining, 12.34);
        expect(result.windows.last.unit, 'USD');
        expect(result.notices.single.status, AgentUsageStatus.signInRequired);
      }
    });
  });
}
