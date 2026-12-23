import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_quota.dart';
import 'package:monkeyssh/domain/models/acp_usage_limit.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';

final _at = DateTime.utc(2026, 12, 22, 12);

AcpQuotaSnapshot _parse(List<Object?> pools) =>
    AcpQuotaSnapshot.tryFromJson({'pools': pools}, receivedAt: _at)!;

/// What `claude-agent-acp` sends for a subscription.
final _claude = _parse([
  {
    'poolId': 'plan',
    'label': 'Plan usage',
    'url': 'https://claude.ai/settings/usage',
    'state': 'exhausted',
    'meters': [
      {
        'meterId': 'five_hour',
        'label': '5-hour limit',
        'usedPercent': 100,
        'window': 'PT5H',
        'resetsAt': '2026-12-22T18:00:00Z',
        'status': 'exceeded',
      },
      {
        'meterId': 'seven_day',
        'label': 'Weekly limit',
        'usedPercent': 64.5,
        'window': 'P7D',
        'status': 'ok',
      },
      {
        'meterId': 'seven_day_overage_included',
        'label': 'Weekly limit (overage included)',
        'usedPercent': 12,
        'window': 'P7D',
      },
    ],
  },
  {
    'poolId': 'seven_day_opus',
    'label': 'Opus weekly',
    'meters': [
      {
        'meterId': 'seven_day',
        'label': 'Weekly limit',
        'usedPercent': 90,
        'window': 'P7D',
      },
    ],
  },
]);

/// Counts how many of its items are read.
class _CountedList extends ListBase<Object?> {
  _CountedList(this.length, this._item);

  @override
  int length;
  final Object? Function(int index) _item;
  int reads = 0;

  @override
  Object? operator [](int index) {
    reads++;
    return _item(index);
  }

  @override
  void operator []=(int index, Object? value) => throw UnsupportedError('');
}

/// Registers tests for the usage limits an agent reports.
void registerDomainModelsAcpQuotaTests() {
  group('AcpQuotaSnapshot', () {
    test('keeps only what the agent reported', () {
      final pool = _parse([
        {
          'poolId': 'credits',
          'label': null,
          'state': '_paused',
          'url': 'http://example.com/usage',
          'meters': [
            {'meterId': 'balance', 'unit': 'credits', 'remaining': 1240},
            {'meterId': 'empty', 'usedPercent': -1, 'resetsAt': 'soon'},
            {'label': 'No id'},
            'junk',
          ],
        },
        {'label': 'No id'},
      ]).pools.single;
      expect(pool.title, 'credits');
      // A client must take a state it does not know for unavailable.
      expect(pool.state, AcpQuotaPoolState.unavailable);
      expect(pool.url, isNull);
      final [balance, empty] = pool.meters;
      final window = balance.toUsageWindow(balance.title);
      expect((window.remaining, window.unit), (1240, 'credits'));
      expect(window.usedPercent, isNull);
      expect(empty.toUsageWindow('empty').usedPercent, isNull);
      expect(empty.resetsAt, isNull);
    });

    test('reads no more pools and meters than it keeps', () {
      final meters = _CountedList(
        5000,
        (i) => {'meterId': 'meter-$i', 'usedPercent': 1},
      );
      final pools = _CountedList(
        5000,
        (i) => {'poolId': 'pool-$i', if (i == 0) 'meters': meters},
      );
      final snapshot = _parse(pools);
      expect(snapshot.pools, hasLength(32));
      expect(snapshot.pools.first.meters, hasLength(16));
      expect(pools.reads, lessThan(40));
      expect(meters.reads, lessThan(40));
    });

    test('is not made from anything without a list of pools', () {
      for (final json in [
        <String, Object?>{},
        <String, Object?>{'pools': null},
        <String, Object?>{'pools': <String, Object?>{}},
      ]) {
        expect(AcpQuotaSnapshot.tryFromJson(json, receivedAt: _at), isNull);
      }
      expect(_parse([]).pools, isEmpty);
    });

    test('works out a share only from a used amount and its limit', () {
      double? percent(Map<String, Object?> meter) =>
          AcpQuotaMeter.fromJson({'meterId': 'm', ...meter})
              .toUsageWindow('m')
              .usedPercent;
      expect(percent({'used': 12.4, 'limit': 50}), closeTo(24.8, 0.001));
      expect(percent({'used': 3}), isNull);
      expect(percent({'used': 3, 'limit': 0}), isNull);
      expect(percent({'status': 'exceeded'}), 100);
      expect(percent({'status': 'exceeded', 'remaining': 0}), isNull);
    });

    test('keeps that a limit was reached, whatever is left', () {
      bool? reached(Map<String, Object?> meter) =>
          AcpQuotaMeter.fromJson({'meterId': 'm', ...meter})
              .toUsageWindow('m')
              .restricted;
      expect(reached({'status': 'exceeded', 'usedPercent': 99.6}), isTrue);
      expect(reached({'status': 'exceeded', 'remaining': 2}), isTrue);
      expect(reached({'status': 'ok', 'usedPercent': 99.6}), isNull);
      expect(reached({'usedPercent': 99.6}), isNull);
    });

    test('names a window the agent left without a label', () {
      String title(String? window) =>
          AcpQuotaMeter(id: 'primary_window', window: window).title;
      expect(title('PT5H'), '5-hour limit');
      expect(title('P7D'), 'Weekly limit');
      expect(title('P3D'), 'primary window');
      expect(title(null), 'primary window');
    });

    test('fills the rings of Claude and Codex by window length', () {
      final claude = _claude.ringUsage(AgentLaunchTool.claudeCode)!;
      expect(claude.checkedAt, _at);
      expect(
        [for (final w in claude.windows) (w.label, w.usedPercent)],
        [('5 hours', 100), ('Weekly', 64.5)],
      );

      final codex = _parse([
        {
          'poolId': 'codex',
          'meters': [
            {'meterId': 'primary', 'window': 'P7D', 'usedPercent': 30},
          ],
        },
      ]);
      expect(
        [
          for (final w in codex.ringUsage(AgentLaunchTool.codex)!.windows)
            (w.label, w.usedPercent),
        ],
        [('Weekly', 30)],
      );
      expect(codex.ringUsage(AgentLaunchTool.claudeCode), isNull);
      expect(_claude.ringUsage(AgentLaunchTool.openCode), isNull);
      expect(_parse([]).ringUsage(AgentLaunchTool.codex), isNull);
    });
  });

  group('AcpReachedLimit', () {
    test('finds the pool and the meter the error names', () {
      final limit = AcpReachedLimit.fromErrorData(const {
        'poolId': 'plan',
        'meterId': 'five_hour',
      }, _claude);
      expect(limit.label, '5-hour limit');
      expect(limit.resetsAt, DateTime.utc(2026, 12, 22, 18));
      expect(limit.url, Uri.parse('https://claude.ai/settings/usage'));
      expect(limit.kind, AcpUsageLimit.session);
    });

    test('names the limit of one model after its pool', () {
      final limit = AcpReachedLimit.fromErrorData(const {
        'poolId': 'seven_day_opus',
        'meterId': 'seven_day',
        'resetsAt': '2026-12-25T09:00:00+01:00',
      }, _claude);
      expect(limit.label, 'Opus weekly');
      expect(limit.resetsAt, DateTime.utc(2026, 12, 25, 8));
      expect(limit.kind, AcpUsageLimit.opus);
    });

    test('goes by the words only for what the error does not name', () {
      AcpUsageLimit? kind(Object? data, AcpUsageLimit? said) =>
          AcpReachedLimit.fromErrorData(data, _claude).resolveKind(said);
      const account = AcpUsageLimit.account;
      const weekly = AcpUsageLimit.weekly;

      expect(kind(null, account), account);
      expect(kind(null, null), isNull);
      expect(kind({'poolId': 'plan'}, weekly), weekly);
      expect(kind({'poolId': 'plan'}, null), account);
      // A refill of the account would not help with these.
      expect(kind({'poolId': 'seven_day_opus'}, account), AcpUsageLimit.opus);
      expect(kind({'poolId': 'code_review'}, account), isNull);
      expect(
        kind({'poolId': 'plan', 'meterId': 'five_hour'}, account),
        AcpUsageLimit.session,
      );
    });

    test('works without a snapshot and without data', () {
      final limit = AcpReachedLimit.fromErrorData(const {
        'poolId': 'plan',
        'resetsAt': '2026-12-22T18:00:00Z',
      }, null);
      expect(limit.label, isNull);
      expect(limit.resetsAt, DateTime.utc(2026, 12, 22, 18));
      expect(limit.kind, AcpUsageLimit.account);
      for (final data in [null, 'text', 3, <String, Object?>{}]) {
        expect(
          AcpReachedLimit.fromErrorData(data, _claude),
          const AcpReachedLimit(),
        );
      }
    });
  });
}
