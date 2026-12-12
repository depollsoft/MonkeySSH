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
          match(kAgentAnyProviderId, 'codex/gpt', error)?.tool,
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
