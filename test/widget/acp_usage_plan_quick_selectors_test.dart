// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_model_change_entry.dart';
import 'package:monkeyssh/presentation/widgets/acp_plan.dart';
import 'package:monkeyssh/presentation/widgets/acp_usage.dart';

import '../helpers/tooltip_finder.dart';

Widget _wrap(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  group('AcpUsageView', () {
    testWidgets('renders context window, cost, and full turn token breakdown', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _wrap(
          const AcpUsageView(
            usage: AcpUsage(
              contextWindow: 200000,
              contextUsedTokens: 53000,
              costAmount: 0.04,
              currency: 'USD',
              turnTotalTokens: 53000,
              inputTokens: 35000,
              outputTokens: 12000,
              cachedReadTokens: 5000,
              cachedWriteTokens: 1000,
              thoughtTokens: 5000,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('53k / 200k context'), findsOneWidget);
      expect(find.text('27%'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(
        find.text(
          'Last turn: 35k in · 12k out · 5k cached · 1k cache write · 5k thought',
        ),
        findsOneWidget,
      );
      expect(
        tester.getTopLeft(find.textContaining('Last turn:')).dx,
        moreOrLessEquals(tester.getTopLeft(find.text('53k / 200k context')).dx),
      );
      final label = tester.getSemantics(find.byType(AcpUsageView)).label;
      expect(label, contains('context 27 percent'));
      expect(label, contains('Last turn: 35k in · 12k out'));
      semantics.dispose();
    });

    testWidgets('omits zero cached and thought token segments', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const AcpUsageView(
            usage: AcpUsage(
              turnTotalTokens: 47000,
              inputTokens: 35000,
              outputTokens: 12000,
              cachedReadTokens: 0,
              cachedWriteTokens: 0,
              thoughtTokens: 0,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('Last turn: 35k in · 12k out'), findsOneWidget);
      expect(find.textContaining('cached'), findsNothing);
      expect(find.textContaining('thought'), findsNothing);
    });

    testWidgets(
      'renders turn-only usage safely without context window and keeps trailing widget',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            const AcpUsageView(
              usage: AcpUsage(
                turnTotalTokens: 1500,
                inputTokens: 1000,
                outputTokens: 500,
              ),
              trailing: Text('LIVE'),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(find.text('Last turn: 1k in · 500 out'), findsOneWidget);
        expect(find.text('LIVE'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'falls back to total tokens when input and output are omitted',
      (tester) async {
        await tester.pumpWidget(
          _wrap(const AcpUsageView(usage: AcpUsage(turnTotalTokens: 53000))),
        );
        await tester.pump();

        expect(find.text('Last turn: 53k tokens'), findsOneWidget);
      },
    );

    testWidgets(
      'keeps turn-only icon aligned with line 1 and wraps cleanly at narrow width',
      (tester) async {
        const usage = AcpUsage(
          turnTotalTokens: 53000,
          inputTokens: 35000,
          outputTokens: 12000,
          cachedReadTokens: 5000,
          cachedWriteTokens: 1000,
          thoughtTokens: 5000,
        );
        const summary =
            'Last turn: 35k in · 12k out · 5k cached · 1k cache write · 5k thought';
        for (final trailing in [null, const Text('LIVE')]) {
          await tester.pumpWidget(
            _wrap(
              SizedBox(
                width: 220,
                child: AcpUsageView(usage: usage, trailing: trailing),
              ),
            ),
          );
          await tester.pump();

          expect(tester.takeException(), isNull);
          expect(find.text(summary), findsOneWidget);
          final iconRect = tester.getRect(
            find.byIcon(Icons.data_usage_rounded),
          );
          final textRect = tester.getRect(find.text(summary));
          expect(iconRect.right, lessThanOrEqualTo(textRect.left));
          expect((iconRect.top - textRect.top).abs(), lessThanOrEqualTo(4));
          expect(textRect.right, lessThanOrEqualTo(220.1));
          if (trailing != null) {
            expect(find.text('LIVE'), findsOneWidget);
            expect(
              tester.getRect(find.text('LIVE')).right,
              lessThanOrEqualTo(220.1),
            );
          }
        }
      },
    );

    testWidgets(
      'renders active model label alongside context metrics and semantics',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(
          _wrap(
            const AcpUsageView(
              usage: AcpUsage(
                contextWindow: 872000,
                contextUsedTokens: 667000,
                modelLabel: 'Claude Opus 4.6',
              ),
              trailing: Text('LIVE'),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('667k / 872k context'), findsOneWidget);
        expect(find.text('76%'), findsOneWidget);
        expect(find.text('Claude Opus 4.6'), findsOneWidget);
        expect(find.text('LIVE'), findsOneWidget);

        final modelRect = tester.getRect(find.text('Claude Opus 4.6'));
        final trailingRect = tester.getRect(find.text('LIVE'));
        expect(trailingRect.left, greaterThan(modelRect.right));
        expect(
          (trailingRect.center.dy - modelRect.center.dy).abs(),
          lessThanOrEqualTo(2),
        );

        final label = tester.getSemantics(find.byType(AcpUsageView)).label;
        expect(label, contains('model Claude Opus 4.6'));
        expect(label, contains('context 76 percent'));
        semantics.dispose();
      },
    );

    testWidgets(
      'renders model on primary row for turn-only usage and stays safe when narrow',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            const SizedBox(
              width: 220,
              child: AcpUsageView(
                usage: AcpUsage(
                  modelLabel: 'Claude Sonnet 4.6 (1M context window)',
                  turnTotalTokens: 47000,
                  inputTokens: 35000,
                  outputTokens: 12000,
                ),
                trailing: Text('LIVE'),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(
          find.text('Claude Sonnet 4.6 (1M context window)'),
          findsOneWidget,
        );
        expect(find.text('Last turn: 35k in · 12k out'), findsOneWidget);
        expect(find.text('LIVE'), findsOneWidget);
        final iconRect = tester.getRect(find.byIcon(Icons.data_usage_rounded));
        final modelRect = tester.getRect(
          find.text('Claude Sonnet 4.6 (1M context window)'),
        );
        final turnRect = tester.getRect(
          find.text('Last turn: 35k in · 12k out'),
        );
        expect(iconRect.right, lessThanOrEqualTo(modelRect.left));
        expect(turnRect.top, greaterThan(modelRect.bottom));
        expect(
          tester.getRect(find.text('LIVE')).right,
          lessThanOrEqualTo(220.1),
        );
      },
    );

    testWidgets('renders nothing when only modelLabel is provided', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(const AcpUsageView(usage: AcpUsage(modelLabel: 'GPT-5.4'))),
      );
      await tester.pump();

      expect(find.text('GPT-5.4'), findsNothing);
      expect(find.byIcon(Icons.data_usage_rounded), findsNothing);
    });
  });

  group('AcpModelChangeView', () {
    testWidgets(
      'renders subtle italic model transition with accessible semantics and safe wrapping',
      (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(
          _wrap(
            const SizedBox(
              width: 220,
              child: AcpModelChangeView(
                entry: AcpModelChangeEntry(
                  id: 'model-change-2',
                  previousModelLabel: 'Claude Opus 4.6',
                  modelLabel: 'Claude Sonnet 4.6',
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        final textFinder = find.text('Claude Opus 4.6 → Claude Sonnet 4.6');
        expect(textFinder, findsOneWidget);
        final textWidget = tester.widget<Text>(textFinder);
        expect(textWidget.style?.fontStyle, FontStyle.italic);
        expect(tester.getRect(textFinder).right, lessThanOrEqualTo(220.1));

        final label = tester
            .getSemantics(find.byType(AcpModelChangeView))
            .label;
        expect(
          label,
          'Model changed from Claude Opus 4.6 to Claude Sonnet 4.6',
        );
        semantics.dispose();
      },
    );
  });

  group('AcpPlanView priority indicators', () {
    testWidgets(
      'renders High and Low priority cues while leaving Medium and null unbadged',
      (tester) async {
        final semantics = tester.ensureSemantics();
        for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
          await tester.pumpWidget(
            _wrap(
              AcpPlanView(
                key: ValueKey(theme.brightness),
                plan: AcpPlan(
                  items: const [
                    AcpPlanItem(
                      title: 'Fix auth regression',
                      status: AcpPlanItemStatus.inProgress,
                      priority: AcpPlanPriority.high,
                    ),
                    AcpPlanItem(
                      title: 'Run tests',
                      priority: AcpPlanPriority.medium,
                    ),
                    AcpPlanItem(title: 'Default item'),
                    AcpPlanItem(
                      title: 'Polish comments',
                      priority: AcpPlanPriority.low,
                    ),
                    AcpPlanItem(
                      title: 'Done urgent step',
                      status: AcpPlanItemStatus.completed,
                      priority: AcpPlanPriority.high,
                    ),
                  ],
                ),
              ),
              theme: theme,
            ),
          );
          await tester.pump();

          expect(find.text('High'), findsNWidgets(2));
          expect(find.text('Low'), findsOneWidget);
          expect(find.text('Medium'), findsNothing);
          expect(findTooltip('High priority'), findsNWidgets(2));
          expect(findTooltip('Low priority'), findsOneWidget);

          expect(
            find.bySemanticsLabel(
              'In progress, high priority, Fix auth regression',
            ),
            findsOneWidget,
          );
          expect(find.bySemanticsLabel('Pending, Run tests'), findsOneWidget);
          expect(
            find.bySemanticsLabel('Pending, Default item'),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('Pending, low priority, Polish comments'),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('Completed, high priority, Done urgent step'),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
        semantics.dispose();
      },
    );
  });
}
