import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_quota.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_quota_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_status_entry.dart';

import '../support/fake_acp_session_manager.dart';

final _now = DateTime.utc(2026, 12, 22, 12);

Widget _app(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: Scaffold(body: child),
);

/// Registers widget tests for the usage limits an agent reports.
void registerWidgetAcpQuotaTests() {
  group('usage limits an agent reports', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('lists every pool in the agent order', (tester) async {
      await tester.pumpWidget(
        _app(
          AcpQuotaView(
            providerLabel: 'Codex',
            now: _now,
            quota: AcpQuotaSnapshot(
              receivedAt: _now,
              pools: [
                AcpQuotaPool(
                  id: 'plan',
                  label: 'Plan usage',
                  state: AcpQuotaPoolState.exhausted,
                  url: Uri.parse('https://example.com/usage'),
                  meters: [
                    AcpQuotaMeter(
                      id: 'five_hour',
                      label: '5-hour limit',
                      usedPercent: 100,
                      resetsAt: _now.add(const Duration(hours: 2)),
                    ),
                  ],
                ),
                const AcpQuotaPool(
                  id: 'credits',
                  label: 'Credits',
                  meters: [
                    AcpQuotaMeter(
                      id: 'balance',
                      remaining: 1240,
                      unit: 'credits',
                    ),
                    AcpQuotaMeter(
                      id: 'daily',
                      remaining: 2,
                      unit: 'credits',
                      exceeded: true,
                    ),
                    AcpQuotaMeter(
                      id: 'spend_cap',
                      label: 'Monthly spend limit',
                      used: 12.4,
                      limit: 50,
                      unit: 'EUR',
                    ),
                  ],
                ),
                const AcpQuotaPool(
                  id: 'extra_usage',
                  label: 'Extra usage',
                  description: 'Disabled by your organization',
                  state: AcpQuotaPoolState.unavailable,
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.text('Codex usage limits'), findsOneWidget);
      expect(find.text('Plan usage · Used up'), findsOneWidget);
      expect(
        find.text('5-hour limit · 0% remaining · Limit reached'),
        findsOneWidget,
      );
      expect(find.textContaining('Resets '), findsOneWidget);
      expect(find.text('Open on example.com'), findsOneWidget);
      expect(find.text('balance · 1240 credits remaining'), findsOneWidget);
      expect(
        find.text('daily · 2 credits remaining · Limit reached'),
        findsOneWidget,
      );
      expect(find.text('EUR 12.40 / EUR 50.00'), findsOneWidget);
      expect(find.text('Extra usage · Not available'), findsOneWidget);
      expect(find.text('Disabled by your organization'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('asks for current figures and follows updates', (tester) async {
      AcpQuotaSnapshot quota(double used) => AcpQuotaSnapshot(
        receivedAt: _now,
        pools: [
          AcpQuotaPool(
            id: 'plan',
            meters: [
              AcpQuotaMeter(id: 'w', label: 'Weekly', usedPercent: used),
            ],
          ),
        ],
      );
      final session = fakeAcpSession().copyWith(quota: quota(10));
      final manager = FakeAcpSessionManager(sessions: [session]);
      addTearDown(manager.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [acpSessionManagerProvider.overrideWithValue(manager)],
          child: _app(
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showAcpQuotaSheet(
                  context,
                  sessionKey: session.key,
                  providerLabel: 'Claude Code',
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(manager.refreshedQuotaKeys, [session.key.value]);
      expect(find.text('Weekly · 90% remaining'), findsOneWidget);
      manager.emit(
        AcpSessionManagerState(sessions: [session.copyWith(quota: quota(25))]),
      );
      await tester.pumpAndSettle();
      expect(find.text('Weekly · 75% remaining'), findsOneWidget);
    });

    testWidgets('an error says which limit it was and when it resets', (
      tester,
    ) async {
      final resetsAt = DateTime.now().toUtc().add(const Duration(days: 2));
      Future<void> show(String message, AcpReachedLimit limit) =>
          tester.pumpWidget(
            _app(
              AcpStatusEntryView(
                entry: AcpStatusEntry(
                  id: 'status-error',
                  message: message,
                  severity: AcpStatusSeverity.error,
                  limit: limit,
                ),
              ),
            ),
          );
      await show(
        'You are out of usage.',
        AcpReachedLimit(
          label: 'Weekly limit',
          resetsAt: resetsAt,
          url: Uri.parse('https://example.com/usage'),
        ),
      );
      expect(find.textContaining('Weekly limit · Resets '), findsOneWidget);
      expect(find.text('Open usage'), findsOneWidget);
      final semantics = tester.ensureSemantics();
      expect(
        tester
            .getSemantics(find.text('Open usage'))
            .getSemanticsData()
            .hasAction(SemanticsAction.tap),
        isTrue,
      );
      semantics.dispose();

      // The agent said it all.
      await show(
        'Weekly limit reached, resets 3pm.',
        AcpReachedLimit(label: 'Weekly limit', resetsAt: resetsAt),
      );
      expect(find.byType(Text), findsOneWidget);
      expect(find.text('Open usage'), findsNothing);
    });
  });
}
