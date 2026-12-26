// ignore_for_file: public_member_api_docs, avoid_positional_boolean_parameters
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/routes.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_quota.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/agent_usage_rings.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/agent_usage_rings_provider.dart';
import 'package:monkeyssh/presentation/widgets/agent_usage_rings.dart';
import 'package:monkeyssh/presentation/widgets/agent_usage_rings_menu_item.dart';
import 'package:monkeyssh/presentation/widgets/premium_badge.dart';

MonetizationState access(bool pro) => MonetizationState(
  billingAvailability: MonetizationBillingAvailability.unavailable,
  entitlements: pro
      ? const MonetizationEntitlements.pro()
      : const MonetizationEntitlements.free(),
  offers: const [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

class Session extends Fake implements SshSession {
  @override
  int get connectionId => 7;
  @override
  int get hostId => 1;
}

/// What a chat's agent reports about its limits.
class ChatQuota extends Notifier<AcpQuotaSnapshot?> {
  @override
  AcpQuotaSnapshot? build() => null;
  // ignore: use_setters_to_change_properties
  void report(AcpQuotaSnapshot? quota) => state = quota;
}

final chatQuota = NotifierProvider<ChatQuota, AcpQuotaSnapshot?>(ChatQuota.new);

class Connections extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => {7: SshConnectionState.connected};
  void markDisconnected() => state = {7: SshConnectionState.disconnected};
}

class Billing extends Fake implements MonetizationService {
  Billing(this.pro);
  bool pro;
  @override
  MonetizationState get currentState => access(pro);
  @override
  Future<bool> canUseFeature(MonetizationFeature feature) async => pro;
}

class Preference extends BooleanSettingsNotifier {
  Preference(this.enabled)
    : super(SettingKeys.showUsageRings, defaultValue: true);
  bool enabled;
  @override
  bool build() => enabled;
  @override
  Future<bool> initializedValue() async => state;
  @override
  Future<void> setEnabled({required bool enabled}) async =>
      state = this.enabled = enabled;
}

class DelayedPreference extends Preference {
  DelayedPreference() : super(true);
  final loaded = Completer<bool>();
  final writes = <bool>[];
  @override
  Future<bool> initializedValue() => loaded.future;
  @override
  Future<void> setEnabled({required bool enabled}) async {
    writes.add(enabled);
    await super.setEnabled(enabled: enabled);
  }
}

class Reader extends Fake implements AgentManagementService {
  int calls = 0;
  DateTime? resetAt;
  @override
  bool usagePredatesReset(
    SshSession session,
    AgentLaunchTool tool,
    DateTime reportedAt,
  ) => resetAt != null && !reportedAt.isAfter(resetAt!);
  int? resetCredits;
  final requestedTools = <AgentLaunchTool>[];
  DateTime now = DateTime.utc(2026, 9, 8);
  Completer<AgentUsage?>? pending;
  final pendingByTool = <AgentLaunchTool, Completer<AgentUsage?>>{};
  DateTime? reset;
  DateTime? retryAt;
  AgentUsageStatus status = AgentUsageStatus.available;
  List<AgentUsageWindow>? reportedWindows;
  @override
  Future<AgentUsage?> readUsageForTool(
    SshSession session,
    AgentLaunchTool tool, {
    bool Function()? shouldContinue,
    bool forceRefresh = false,
  }) async {
    calls++;
    requestedTools.add(tool);
    if (pendingByTool[tool] case final pending?) return pending.future;
    if (pending != null) return pending!.future;
    return AgentUsage(
      status: status,
      resetCredits: resetCredits,
      resetKey: resetCredits == null ? null : 'preview',
      checkedAt: now,
      retryAt: retryAt,
      windows:
          reportedWindows ??
          [
            AgentUsageWindow(
              label: '5 hours',
              usedPercent: tool == AgentLaunchTool.codex ? 70 : 42,
              resetsAt: reset,
            ),
            const AgentUsageWindow(label: 'Weekly', usedPercent: 18),
          ],
    );
  }
}

class RecordingRingCanvas extends Fake implements Canvas {
  final arcs =
      <({double start, double sweep, double strokeWidth, Color color})>[];

  @override
  void drawArc(
    Rect rect,
    double startAngle,
    double sweepAngle,
    bool useCenter,
    Paint paint,
  ) {
    arcs.add((
      start: startAngle,
      sweep: sweepAngle,
      strokeWidth: paint.strokeWidth,
      color: paint.color,
    ));
  }
}

/// Registers tests from agent_usage_rings_test.dart.
void registerWidgetAgentUsageRingsTests() {
  group('agent_usage_rings', () {
    testWidgets(
      'capacity tracks meet contrast and stay distinct from remaining quota',
      (tester) async {
        for (final theme in [FluttyTheme.light, FluttyTheme.dark]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: const Center(
                child: SplitUsageRing(
                  rings: AgentUsageRings(shortTerm: 50, weekly: 50),
                  agentLabel: 'Agent',
                  child: Icon(Icons.code, size: 16),
                ),
              ),
            ),
          );
          final painter = tester
              .widget<CustomPaint>(
                find.byKey(const ValueKey('split-usage-ring')),
              )
              .painter!;
          final canvas = RecordingRingCanvas();
          painter.paint(canvas, const Size(28, 28));
          for (final index in [0, 2]) {
            final track = canvas.arcs[index];
            final fill = canvas.arcs[index + 1];
            expect(track.color.a, 1);
            expect(track.strokeWidth, lessThan(fill.strokeWidth));
            expect(track.color, isNot(fill.color));
            for (final background in [
              theme.colorScheme.surface,
              theme.colorScheme.surfaceContainerHighest,
            ]) {
              final a = track.color.computeLuminance();
              final b = background.computeLuminance();
              expect(
                (math.max(a, b) + .05) / (math.min(a, b) + .05),
                greaterThanOrEqualTo(3),
              );
            }
          }
        }
      },
    );
    Future<RecordingRingCanvas> draw(
      WidgetTester tester,
      AgentUsageRings rings,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SplitUsageRing(
              rings: rings,
              agentLabel: 'Agent',
              child: const Icon(Icons.code, size: 16),
            ),
          ),
        ),
      );
      final painter = tester
          .widget<CustomPaint>(find.byKey(const ValueKey('split-usage-ring')))
          .painter!;
      final canvas = RecordingRingCanvas();
      painter.paint(canvas, const Size(28, 28));
      return canvas;
    }

    testWidgets(
      'one known quota starts full and drains across the whole circle',
      (tester) async {
        for (final weekly in [true, false]) {
          for (final remaining in [100.0, 77.0, 25.0, 0.0]) {
            final rings = AgentUsageRings(
              shortTerm: weekly ? null : remaining,
              weekly: weekly ? remaining : null,
            );
            final canvas = await draw(tester, rings);
            expect(canvas.arcs, hasLength(remaining == 0 ? 1 : 2));
            expect(canvas.arcs.first.start, closeTo(-math.pi / 2, 0.00001));
            expect(canvas.arcs.first.sweep, closeTo(math.pi * 2, 0.00001));
            if (remaining > 0) {
              expect(
                canvas.arcs.last.sweep,
                closeTo(math.pi * 2 * remaining / 100, 0.00001),
              );
            }
            final semantics = tester.ensureSemantics();
            try {
              expect(
                tester.getSemantics(find.byType(SplitUsageRing)).value,
                '${weekly ? 'weekly' : '5-hour'}: ${remaining.round()} percent remaining',
              );
            } finally {
              semantics.dispose();
            }
          }
        }
      },
    );

    testWidgets(
      'two reported quotas retain independently draining top and bottom halves',
      (tester) async {
        const sweep = math.pi - 2 * math.pi / 22.5;
        for (final remaining in [100.0, 77.0, 25.0, 0.0]) {
          final canvas = await draw(
            tester,
            AgentUsageRings(shortTerm: remaining, weekly: remaining),
          );
          for (final top in [true, false]) {
            final arcs = canvas.arcs
                .where((arc) => top ? arc.start < 0 : arc.start > 0)
                .toList();
            expect(arcs, hasLength(remaining == 0 ? 1 : 2));
            expect(arcs.first.sweep, closeTo(sweep, 0.00001));
            if (remaining > 0) {
              expect(
                arcs.last.sweep,
                closeTo(sweep * remaining / 100, 0.00001),
              );
            }
          }
        }
      },
    );

    testWidgets(
      'provider groups use independent segments with their own quota labels',
      (tester) async {
        final canvas = await draw(
          tester,
          const AgentUsageRings(
            segments: [
              (label: 'Fast', remaining: 100),
              (label: 'Pro', remaining: 50),
              (label: 'Thinking', remaining: 0),
            ],
          ),
        );
        expect(canvas.arcs, hasLength(5));
        expect(canvas.arcs[1].sweep, closeTo(canvas.arcs[0].sweep, 0.00001));
        expect(
          canvas.arcs[3].sweep,
          closeTo(canvas.arcs[2].sweep * .5, 0.00001),
        );
        expect(canvas.arcs[4].start, greaterThan(canvas.arcs[2].start));
        final semantics = tester.ensureSemantics();
        try {
          expect(
            tester.getSemantics(find.byType(SplitUsageRing)).value,
            'Fast: 100 percent remaining; Pro: 50 percent remaining; Thinking: 0 percent remaining',
          );
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets('split ring stays non-interactive and fits the existing bar', (
      tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: GestureDetector(
              onTap: () => taps++,
              child: const SizedBox(
                height: 44,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SplitUsageRing(
                      rings: AgentUsageRings(shortTerm: 0, weekly: 82),
                      agentLabel: 'Claude Code',
                      child: Icon(Icons.code, size: 16),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('split-usage-ring'))),
        const Size(28, 28),
      );
      await tester.tap(find.byKey(const ValueKey('split-usage-ring')));
      expect(taps, 1);
      final semantics = tester.ensureSemantics();
      try {
        expect(
          tester.getSemantics(find.byType(SplitUsageRing)).value,
          '5-hour: 0 percent remaining; weekly: 82 percent remaining',
        );
      } finally {
        semantics.dispose();
      }
      expect(tester.takeException(), isNull);
    });

    Future<ProviderContainer> pumpIcon(
      WidgetTester tester,
      Reader reader,
      Billing billing,
      Preference preference, {
      Stream<MonetizationState>? changes,
      Widget? body,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            agentManagementServiceProvider.overrideWithValue(reader),
            monetizationServiceProvider.overrideWithValue(billing),
            monetizationStateProvider.overrideWith(
              (ref) => changes ?? Stream.value(billing.currentState),
            ),
            showUsageRingsNotifierProvider.overrideWith(() => preference),
            activeSessionsProvider.overrideWith(Connections.new),
            agentUsageRingsClockProvider.overrideWithValue(() => reader.now),
            chatQuotaProvider.overrideWith((ref, _) => ref.watch(chatQuota)),
          ],
          child: MaterialApp(
            home: Scaffold(
              body:
                  body ??
                  AgentUsageRingIcon(
                    session: Session(),
                    tool: AgentLaunchTool.claudeCode,
                    child: const Icon(Icons.code, size: 16),
                  ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
    }

    testWidgets('depleted usage rings alone never prompt for a reset', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(400, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final reader = Reader()
        ..resetCredits = 1
        ..reportedWindows = const [
          AgentUsageWindow(label: 'Weekly', usedPercent: 100),
        ];
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: AgentUsageRingIcon(
          session: Session(),
          tool: AgentLaunchTool.codex,
          child: const Icon(Icons.code),
        ),
      );
      expect(find.byType(SplitUsageRing), findsOneWidget);
      expect(find.text('Review'), findsNothing);
      expect(find.textContaining('reset available'), findsNothing);
      await tester.pump(const Duration(minutes: 5));
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
    });

    group('with a chat that reports its limits', () {
      AcpQuotaSnapshot report(
        DateTime at, {
        required double weekly,
        double? fiveHours,
        bool fiveHoursUnknown = false,
      }) => AcpQuotaSnapshot(
        receivedAt: at,
        pools: [
          AcpQuotaPool(
            id: 'plan',
            meters: [
              if (fiveHours != null || fiveHoursUnknown)
                AcpQuotaMeter(
                  id: 'five_hour',
                  window: 'PT5H',
                  usedPercent: fiveHours,
                ),
              AcpQuotaMeter(
                id: 'seven_day',
                window: 'P7D',
                usedPercent: weekly,
              ),
            ],
          ),
        ],
      );
      AgentUsageRings shown(WidgetTester tester) =>
          tester.widget<SplitUsageRing>(find.byType(SplitUsageRing)).rings;

      testWidgets('rings follow it and ask the host less', (tester) async {
        final reader = Reader();
        final container = await pumpIcon(
          tester,
          reader,
          Billing(true),
          Preference(true),
        );
        expect(reader.calls, 1);
        expect((shown(tester).shortTerm, shown(tester).weekly), (58, 82));

        final chat = container.read(chatQuota.notifier);
        for (var turn = 1; turn <= 3; turn++) {
          reader.now = reader.now.add(const Duration(minutes: 6));
          await tester.pump(const Duration(minutes: 6));
          chat.report(
            report(reader.now, fiveHours: 50.0 + turn, weekly: 20.0 + turn),
          );
          await tester.pumpAndSettle();
          expect(shown(tester).shortTerm, 50 - turn);
          expect(shown(tester).weekly, 80 - turn);
        }
        expect(reader.calls, 1);

        // Once it stops reporting, the host is asked again.
        reader.now = reader.now.add(const Duration(minutes: 10));
        await tester.pump(const Duration(minutes: 10));
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        expect(shown(tester).shortTerm, 58);
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('a report beats a host read that was already under way', (
        tester,
      ) async {
        final reader = Reader();
        final slow = reader.pending = Completer<AgentUsage?>();
        final container = await pumpIcon(
          tester,
          reader,
          Billing(true),
          Preference(true),
        );
        expect(find.byType(SplitUsageRing), findsNothing);
        container
            .read(chatQuota.notifier)
            .report(report(reader.now, fiveHours: 90, weekly: 30));
        await tester.pumpAndSettle();
        expect(shown(tester).shortTerm, 10);
        slow.complete(
          AgentUsage(
            status: AgentUsageStatus.available,
            checkedAt: reader.now,
            windows: const [AgentUsageWindow(label: '5 hours', usedPercent: 1)],
          ),
        );
        await tester.pumpAndSettle();
        expect(shown(tester).shortTerm, 10);
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('a report that lacks a window or predates a reset is not '
          'used', (tester) async {
        final reader = Reader();
        final container = await pumpIcon(
          tester,
          reader,
          Billing(true),
          Preference(true),
        );
        final chat = container.read(chatQuota.notifier)
          ..report(report(reader.now, weekly: 99));
        await tester.pumpAndSettle();
        expect((shown(tester).shortTerm, shown(tester).weekly), (58, 82));

        // The agent knows of the window, but not how much of it is used.
        chat.report(report(reader.now, fiveHoursUnknown: true, weekly: 99));
        await tester.pumpAndSettle();
        expect((shown(tester).shortTerm, shown(tester).weekly), (58, 82));

        reader.resetAt = reader.now.add(const Duration(seconds: 1));
        chat.report(report(reader.now, fiveHours: 99, weekly: 99));
        await tester.pumpAndSettle();
        expect((shown(tester).shortTerm, shown(tester).weekly), (58, 82));
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('shows nothing without Pro', (tester) async {
        final reader = Reader();
        final container = await pumpIcon(
          tester,
          reader,
          Billing(false),
          Preference(true),
        );
        container
            .read(chatQuota.notifier)
            .report(report(reader.now, fiveHours: 90, weekly: 30));
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsNothing);
        expect(reader.calls, 0);
      });
    });

    testWidgets('Pi rings follow provider changes and hide while unknown', (
      tester,
    ) async {
      final reader = Reader()
        ..reportedWindows = const [
          AgentUsageWindow(label: 'Anthropic · Weekly', usedPercent: 20),
          AgentUsageWindow(label: 'OpenAI Codex · Weekly', usedPercent: 70),
        ];
      final session = Session();
      final selected = ValueNotifier<String?>('anthropic');
      addTearDown(selected.dispose);
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: ValueListenableBuilder<String?>(
          valueListenable: selected,
          builder: (context, provider, child) => AgentUsageRingIcon(
            session: session,
            tool: AgentLaunchTool.pi,
            modelProvider: provider,
            child: const Icon(Icons.code),
          ),
        ),
      );
      expect(
        tester.widget<SplitUsageRing>(find.byType(SplitUsageRing)).rings.weekly,
        80,
      );
      expect(
        tester.widget<SplitUsageRing>(find.byType(SplitUsageRing)).agentLabel,
        'Pi',
      );
      selected.value = 'openai-codex';
      await tester.pumpAndSettle();
      expect(
        tester.widget<SplitUsageRing>(find.byType(SplitUsageRing)).rings.weekly,
        30,
      );
      expect(reader.requestedTools, [AgentLaunchTool.pi, AgentLaunchTool.pi]);
      selected.value = null;
      await tester.pumpAndSettle();
      expect(find.byType(SplitUsageRing), findsNothing);
      final calls = reader.calls;
      await tester.pump(const Duration(minutes: 10));
      expect(reader.calls, calls);
    });

    testWidgets('Pi waits for a supported provider before reading quotas', (
      tester,
    ) async {
      final reader = Reader();
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: AgentUsageRingIcon(
          session: Session(),
          tool: AgentLaunchTool.pi,
          modelProvider: 'custom',
          child: const Icon(Icons.code),
        ),
      );
      expect(reader.calls, 0);
      expect(find.byType(SplitUsageRing), findsNothing);
    });

    for (final pro in [false, true]) {
      testWidgets('no remote reads when ${pro ? 'disabled' : 'free'}', (
        tester,
      ) async {
        final reader = Reader();
        await pumpIcon(tester, reader, Billing(pro), Preference(!pro));
        expect(reader.calls, 0);
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pump(const Duration(minutes: 10));
        expect(reader.calls, 0);
      });
    }
    testWidgets(
      'foreground refresh, opt-out, background, and reconnect stop reads',
      (tester) async {
        final reader = Reader();
        final preference = Preference(true);
        final container = await pumpIcon(
          tester,
          reader,
          Billing(true),
          preference,
        );
        expect(reader.calls, 1);
        expect(find.byType(SplitUsageRing), findsOneWidget);
        reader.now = reader.now.add(const Duration(minutes: 10));
        await tester.pump(const Duration(minutes: 10));
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        // Paused Flutter apps do not render frames; polling must stop without a rebuild.
        await tester.pump(const Duration(minutes: 10));
        expect(reader.calls, 2);
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        expect(reader.calls, 3);
        await preference.setEnabled(enabled: false);
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pump(const Duration(minutes: 10));
        expect(reader.calls, 3);
        await preference.setEnabled(enabled: true);
        await tester.pumpAndSettle();
        expect(reader.calls, 4);
        (container.read(activeSessionsProvider.notifier) as Connections)
            .markDisconnected();
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pump(const Duration(minutes: 10));
        expect(reader.calls, 4);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
    testWidgets('revoked Pro cancels polling and ignores a late response', (
      tester,
    ) async {
      final reader = Reader()..pending = Completer<AgentUsage?>();
      final changes = StreamController<MonetizationState>();
      final billing = Billing(true);
      await pumpIcon(
        tester,
        reader,
        billing,
        Preference(true),
        changes: changes.stream,
      );
      expect(reader.calls, 1);
      billing.pro = false;
      changes.add(access(false));
      await tester.pumpAndSettle();
      reader.pending!.complete(
        AgentUsage(
          status: AgentUsageStatus.available,
          checkedAt: reader.now,
          windows: const [AgentUsageWindow(label: '5 hours', usedPercent: 42)],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SplitUsageRing), findsNothing);
      await tester.pump(const Duration(minutes: 10));
      expect(reader.calls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      unawaited(changes.close());
    });
    for (final tool in [
      AgentLaunchTool.antigravity,
      AgentLaunchTool.grokBuild,
    ]) {
      testWidgets(
        '${tool.name} uses its own quota categories and refreshes on reset',
        (tester) async {
          final reader = Reader();
          reader.reportedWindows = [
            AgentUsageWindow(
              label: tool == AgentLaunchTool.grokBuild
                  ? 'Included credits'
                  : 'Thinking · Pro',
              usedPercent: 0,
              resetsAt: reader.now.add(const Duration(seconds: 30)),
            ),
          ];
          await pumpIcon(
            tester,
            reader,
            Billing(true),
            Preference(true),
            body: AgentUsageRingIcon(
              session: Session(),
              tool: tool,
              child: const Icon(Icons.code),
            ),
          );
          expect(reader.calls, 1);
          expect(
            tester
                .widget<SplitUsageRing>(find.byType(SplitUsageRing))
                .rings
                .segments
                .single
                .remaining,
            100,
          );
          reader.now = reader.now.add(const Duration(seconds: 30));
          await tester.pump(const Duration(seconds: 30));
          await tester.pumpAndSettle();
          expect(reader.calls, 2);
          expect(find.byType(SplitUsageRing), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
    testWidgets(
      'Claude keeps its last fresh meter during a scheduled read but hides a throttle',
      (tester) async {
        final reader = Reader();
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        reader
          ..pending = Completer<AgentUsage?>()
          ..now = reader.now.add(const Duration(minutes: 10, seconds: 1));
        await tester.pump(const Duration(minutes: 10, seconds: 1));
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        expect(find.byType(SplitUsageRing), findsOneWidget);
        reader.pending!.complete(
          AgentUsage(
            status: AgentUsageStatus.rateLimited,
            checkedAt: reader.now,
            retryAt: reader.now.add(const Duration(minutes: 15)),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'pending refresh expires the displayed snapshot without another read',
      (tester) async {
        final reader = Reader();
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        reader
          ..pending = Completer<AgentUsage?>()
          ..now = reader.now.add(const Duration(minutes: 10, seconds: 1));
        await tester.pump(const Duration(minutes: 10, seconds: 1));
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsOneWidget);
        expect(reader.calls, 2);
        reader.now = reader.now.add(const Duration(seconds: 59));
        await tester.pump(const Duration(seconds: 59));
        await tester.pumpAndSettle();
        expect(find.byType(SplitUsageRing), findsNothing);
        expect(reader.calls, 2);
        reader.pending!.complete(
          AgentUsage(
            status: AgentUsageStatus.available,
            checkedAt: reader.now,
            windows: const [AgentUsageWindow(label: 'Weekly', usedPercent: 25)],
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<SplitUsageRing>(find.byType(SplitUsageRing))
              .rings
              .weekly,
          75,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('a fresh response replaces the prior snapshot expiry timer', (
      tester,
    ) async {
      final reader = Reader();
      await pumpIcon(tester, reader, Billing(true), Preference(true));
      reader.now = reader.now.add(const Duration(minutes: 10));
      await tester.pump(const Duration(minutes: 10));
      await tester.pumpAndSettle();
      expect(reader.calls, 2);
      reader.now = reader.now.add(const Duration(minutes: 1));
      await tester.pump(const Duration(minutes: 1));
      await tester.pumpAndSettle();
      expect(find.byType(SplitUsageRing), findsOneWidget);
      expect(reader.calls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('Claude normal polling waits ten minutes rather than five', (
      tester,
    ) async {
      final reader = Reader();
      await pumpIcon(tester, reader, Billing(true), Preference(true));
      reader.now = reader.now.add(const Duration(minutes: 5));
      await tester.pump(const Duration(minutes: 5));
      expect(reader.calls, 1);
      reader.now = reader.now.add(const Duration(minutes: 5));
      await tester.pump(const Duration(minutes: 5));
      await tester.pumpAndSettle();
      expect(reader.calls, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'ring timer respects a server deadline longer than the polling interval',
      (tester) async {
        final reader = Reader()..status = AgentUsageStatus.rateLimited;
        reader.retryAt = reader.now.add(const Duration(minutes: 15));
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        expect(reader.calls, 1);
        reader.now = reader.now.add(const Duration(minutes: 5));
        await tester.pump(const Duration(minutes: 5));
        expect(reader.calls, 1);
        reader.now = reader.now.add(const Duration(minutes: 10));
        await tester.pump(const Duration(minutes: 10));
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('probe: two visible consumers share one remote request', (
      tester,
    ) async {
      final reader = Reader();
      final session = Session();
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: Row(
          children: [
            for (var i = 0; i < 2; i++)
              AgentUsageRingIcon(
                session: session,
                tool: AgentLaunchTool.claudeCode,
                child: const Icon(Icons.code),
              ),
          ],
        ),
      );
      expect(reader.calls, 1);
      expect(find.byType(SplitUsageRing), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
    });
    testWidgets('probe: switching tools ignores the old window response', (
      tester,
    ) async {
      final reader = Reader();
      final old = Completer<AgentUsage?>();
      reader.pendingByTool[AgentLaunchTool.claudeCode] = old;
      final session = Session();
      var tool = AgentLaunchTool.claudeCode;
      late StateSetter update;
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: StatefulBuilder(
          builder: (_, setState) {
            update = setState;
            return AgentUsageRingIcon(
              session: session,
              tool: tool,
              child: const Icon(Icons.code),
            );
          },
        ),
      );
      expect(reader.calls, 1);
      update(() => tool = AgentLaunchTool.codex);
      await tester.pumpAndSettle();
      expect(reader.calls, 2);
      expect(
        tester
            .widget<SplitUsageRing>(find.byType(SplitUsageRing))
            .rings
            .shortTerm,
        30,
      );
      old.complete(
        AgentUsage(
          status: AgentUsageStatus.available,
          checkedAt: reader.now,
          windows: const [AgentUsageWindow(label: '5 hours', usedPercent: 1)],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SplitUsageRing>(find.byType(SplitUsageRing))
            .rings
            .shortTerm,
        30,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
    testWidgets(
      'probe: passed resets refresh once without refilling or looping',
      (tester) async {
        final reader = Reader();
        reader.reset = reader.now.add(const Duration(seconds: 30));
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        expect(reader.calls, 1);
        reader.now = reader.now.add(const Duration(seconds: 30));
        await tester.pump(const Duration(seconds: 30));
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        final rings = tester
            .widget<SplitUsageRing>(find.byType(SplitUsageRing))
            .rings;
        expect(rings.shortTerm, isNull);
        expect(rings.weekly, 82);
        await tester.pump(const Duration(seconds: 60));
        expect(reader.calls, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
    testWidgets(
      'probe: provider throttling does not retry at an earlier reset',
      (tester) async {
        final reader = Reader()..status = AgentUsageStatus.rateLimited;
        reader.reset = reader.now.add(const Duration(seconds: 30));
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        reader.now = reader.now.add(const Duration(seconds: 30));
        await tester.pump(const Duration(seconds: 30));
        expect(reader.calls, 1);
        expect(find.byType(SplitUsageRing), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
    testWidgets('offstage ticker does not subscribe to remote usage', (
      tester,
    ) async {
      final reader = Reader();
      await pumpIcon(
        tester,
        reader,
        Billing(true),
        Preference(true),
        body: TickerMode(
          enabled: false,
          child: AgentUsageRingIcon(
            session: Session(),
            tool: AgentLaunchTool.claudeCode,
            child: const Icon(Icons.code),
          ),
        ),
      );
      expect(reader.calls, 0);
    });
    testWidgets(
      'covered terminal route stops polling until it becomes current again',
      (tester) async {
        final reader = Reader();
        await pumpIcon(tester, reader, Billing(true), Preference(true));
        final navigator = Navigator.of(
          tester.element(find.byType(AgentUsageRingIcon)),
        );
        unawaited(
          navigator.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Other screen')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        reader.now = reader.now.add(const Duration(minutes: 10));
        await tester.pump(const Duration(minutes: 10));
        expect(reader.calls, 1);
        navigator.pop();
        await tester.pumpAndSettle();
        expect(reader.calls, 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
    testWidgets(
      'loading checkbox persists the selected value instead of inverting the later default',
      (tester) async {
        final preference = DelayedPreference();
        await pumpIcon(
          tester,
          Reader(),
          Billing(true),
          preference,
          body: const AgentUsageRingsMenuItem(),
        );
        expect(
          tester
              .widget<CheckboxMenuButton>(find.byType(CheckboxMenuButton))
              .value,
          isFalse,
        );
        await tester.tap(find.text('Show usage rings'));
        await tester.pumpAndSettle();
        expect(preference.writes, [true]);
        preference.loaded.complete(true);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<CheckboxMenuButton>(find.byType(CheckboxMenuButton))
              .value,
          isTrue,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('dismissed Options submenu still applies its checkbox action', (
      tester,
    ) async {
      final preference = Preference(true);
      await pumpIcon(
        tester,
        Reader(),
        Billing(true),
        preference,
        body: MenuAnchor(
          menuChildren: const [
            SubmenuButton(
              menuChildren: [AgentUsageRingsMenuItem()],
              child: Text('Options'),
            ),
          ],
          builder: (_, controller, _) => TextButton(
            onPressed: controller.open,
            child: const Text('Open menu'),
          ),
        ),
      );
      await tester.tap(find.text('Open menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show usage rings'));
      await tester.pumpAndSettle();
      expect(preference.enabled, isFalse);
      expect(tester.takeException(), isNull);
    });
    testWidgets(
      'Pro options checkbox toggles the actual persisted preference',
      (tester) async {
        final preference = Preference(true);
        await pumpIcon(
          tester,
          Reader(),
          Billing(true),
          preference,
          body: const AgentUsageRingsMenuItem(),
        );
        expect(find.text('Show usage rings'), findsOneWidget);
        expect(find.byType(PremiumBadge), findsNothing);
        expect(
          tester
              .widget<CheckboxMenuButton>(find.byType(CheckboxMenuButton))
              .value,
          isTrue,
        );
        await tester.tap(find.text('Show usage rings'));
        await tester.pumpAndSettle();
        expect(preference.enabled, isFalse);
        expect(
          tester
              .widget<CheckboxMenuButton>(find.byType(CheckboxMenuButton))
              .value,
          isFalse,
        );
      },
    );
    testWidgets(
      'free option shows Pro and routes to the correct upgrade feature',
      (tester) async {
        final preference = Preference(true);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) =>
                  const Scaffold(body: AgentUsageRingsMenuItem()),
            ),
            GoRoute(
              path: '/upgrade',
              name: Routes.upgrade,
              builder: (_, state) => Scaffold(
                body: Text('Upgrade ${state.uri.queryParameters['feature']}'),
              ),
            ),
          ],
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              monetizationServiceProvider.overrideWithValue(Billing(false)),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(access(false)),
              ),
              showUsageRingsNotifierProvider.overrideWith(() => preference),
            ],
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(PremiumBadge), findsOneWidget);
        expect(
          tester
              .widget<CheckboxMenuButton>(find.byType(CheckboxMenuButton))
              .value,
          isFalse,
        );
        await tester.tap(find.text('Show usage rings'));
        await tester.pumpAndSettle();
        expect(find.text('Upgrade agentUsageRings'), findsOneWidget);
        expect(preference.enabled, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        router.dispose();
      },
    );
  });
}
