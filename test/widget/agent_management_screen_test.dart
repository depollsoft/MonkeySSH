// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/agent_changelog.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/agent_changelog_service.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/agent_management_screen.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';

class _MockAgentManagementService extends Mock
    implements AgentManagementService {}

class _FakeChangelogs extends Fake implements AgentChangelogService {
  final requests = <AgentRuntimeInfo>[];
  Exception? failure;
  AgentChangelog changelog = const AgentChangelog(releases: []);

  @override
  Future<AgentChangelog> load(AgentRuntimeInfo runtime) async {
    requests.add(runtime);
    if (failure case final failure?) throw failure;
    return changelog;
  }
}

void main() {
  late _MockAgentManagementService service;
  late MockSshSession session;
  late AppDatabase db;
  late List<AgentRuntimeInfo> runtimes;
  late MonetizationState access;
  late MockMonetizationService billing;
  late _FakeChangelogs changelogs;

  setUp(() {
    changelogs = _FakeChangelogs();
    access = const MonetizationState(
      billingAvailability: MonetizationBillingAvailability.available,
      entitlements: MonetizationEntitlements.pro(),
      offers: [],
      debugUnlockAvailable: false,
      debugUnlocked: false,
    );
    billing = MockMonetizationService();
    when(() => billing.currentState).thenAnswer((_) => access);
    when(billing.refreshCatalog).thenAnswer((_) async {});
    when(() => billing.canUseFeature(MonetizationFeature.agentManagement))
        .thenAnswer((_) async => access.isProUnlocked);
    service = _MockAgentManagementService();

    db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    session = MockSshSession();
    when(() => session.hostId).thenReturn(7);
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) async => {});
    runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.updateAvailable,
        installedVersion: '1.0.0',
        latestVersion: '1.1.0',
        executablePath: '/opt/homebrew/bin/claude',
        detectionSource: 'Homebrew',
        managedByPackageManager: true,
      ),
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[1],
        status: AgentRuntimeStatus.notInstalled,
        latestVersion: '1.0.0',
      ),
      AgentRuntimeInfo(
        definition: agentStandaloneAcpRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.0.0',
        executablePath: '/usr/local/bin/copilot',
        detectionSource: 'npm or PATH',
      ),
    ];
    when(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).thenAnswer((_) async => runtimes);
  });

  Future<void> pumpScreen(
    WidgetTester tester, {
    Stream<MonetizationState>? states,
    TextScaler? textScaler,
    bool settle = true,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          monetizationServiceProvider.overrideWithValue(billing),
          monetizationStateProvider.overrideWith(
            (ref) => states ?? Stream.value(access),
          ),
          agentChangelogServiceProvider.overrideWithValue(changelogs),
        ],
        child: MaterialApp(
          builder: textScaler == null
              ? null
              : (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(textScaler: textScaler),
                  child: child!,
                ),
          home: AgentManagementScreen(session: session, service: service),
        ),
      ),
    );
    if (settle) await tester.pumpAndSettle();
  }

  /// Advances frames while indeterminate spinners keep the tree from settling.
  Future<void> pumpFrames(WidgetTester tester, {int count = 8}) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Finder inRow(String id, Finder matching) => find.descendant(
    of: find.byKey(ValueKey('agent-runtime-$id')),
    matching: matching,
  );

  VoidCallback? refreshHandler(WidgetTester tester) => tester
      .widget<IconButton>(
        find.byKey(const ValueKey('agent-management-refresh')),
      )
      .onPressed;

  VoidCallback? recheckHandler(WidgetTester tester, String id) => tester
      .widget<IconButton>(find.byKey(ValueKey('agent-recheck-$id')))
      .onPressed;

  AgentRuntimeInfo installedFrom(AgentRuntimeInfo runtime) => AgentRuntimeInfo(
    definition: runtime.definition,
    status: AgentRuntimeStatus.installed,
    installedVersion: runtime.latestVersion,
    executablePath: runtime.executablePath,
    detectionSource: runtime.detectionSource,
    managedByPackageManager: true,
  );

  AgentRuntimeInfo secondUpdate({bool withMetadata = true}) => AgentRuntimeInfo(
    definition: agentCliRuntimeDefinitions[1],
    status: AgentRuntimeStatus.updateAvailable,
    installedVersion: '2.0.0',
    latestVersion: '2.1.0',
    executablePath: withMetadata ? '/usr/local/bin/copilot' : null,
    detectionSource: withMetadata ? 'npm global' : null,
    managedByPackageManager: true,
  );

  Future<AgentRuntimeActionResult> updateRuntime(AgentRuntimeInfo runtime) =>
      service.installOrUpdate(
        session,
        runtime.definition,
        update: true,
        current: runtime,
        onOutput: any(named: 'onOutput'),
      );

  void replaceRuntime(AgentRuntimeInfo runtime) {
    final index = runtimes.indexWhere(
      (entry) => entry.definition.id == runtime.definition.id,
    );
    runtimes[index] = runtime;
  }

  group('changelog', () {
    const claude = ValueKey('agent-changelog-cli:claude');
    const adapter = ValueKey('agent-changelog-acp:claude');

    AgentChangelogRelease release(String version, {int changes = 1}) =>
        AgentChangelogRelease(
          version: version,
          date: DateTime.utc(2026, 12, 23),
          blocks: [
            '### Fixes',
            for (var n = 1; n <= changes; n++) '- Change $n of $version',
          ],
        );

    Future<void> tapOn(WidgetTester tester, Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    testWidgets('lists what an update adds once it is opened', (tester) async {
      changelogs.changelog = AgentChangelog(
        since: '1.0.0',
        releases: [
          release('1.1.0', changes: 8),
          for (var patch = 6; patch > 0; patch--) release('1.0.$patch'),
        ],
      );
      await pumpScreen(tester);
      expect(find.text('Changes since v1.0.0'), findsOneWidget);
      expect(changelogs.requests, isEmpty);

      await tapOn(tester, find.byKey(claude));
      expect(changelogs.requests.single.definition.id, 'cli:claude');
      expect(find.text('7 releases'), findsOneWidget);
      expect(find.text('v1.1.0'), findsOneWidget);
      expect(find.text('Dec 23, 2026'), findsNWidgets(5));
      expect(find.text('Change 5 of 1.1.0'), findsOneWidget);
      expect(find.text('Change 6 of 1.1.0'), findsNothing);

      await tapOn(tester, find.text('Show 3 more changes'));
      expect(find.text('Change 8 of 1.1.0'), findsOneWidget);
      await tapOn(tester, find.text('Show fewer changes'));
      expect(find.text('Change 8 of 1.1.0'), findsNothing);

      expect(find.text('v1.0.2'), findsNothing);
      await tapOn(tester, find.text('Show 2 older releases'));
      expect(find.text('v1.0.1'), findsOneWidget);
      expect(find.textContaining('older release'), findsNothing);
      expect(find.text('Full changelog'), findsOneWidget);

      await tapOn(tester, find.byKey(claude));
      expect(find.text('v1.1.0'), findsNothing);
      expect(changelogs.requests, hasLength(1));
    });

    testWidgets('asks for the notes again each time it is opened', (
      tester,
    ) async {
      changelogs.changelog = AgentChangelog(
        unpublishedVersion: '1.1.0',
        releases: [release('1.0.0')],
      );
      await pumpScreen(tester);
      await tapOn(tester, find.byKey(claude));
      expect(find.text('v1.1.0 has no release notes yet'), findsOneWidget);
      await tapOn(tester, find.byKey(claude));

      changelogs.changelog = AgentChangelog(
        since: '1.0.0',
        releases: [release('1.1.0')],
      );
      await tapOn(tester, find.byKey(claude));
      expect(changelogs.requests, hasLength(2));
      expect(find.text('v1.1.0 has no release notes yet'), findsNothing);
      expect(find.text('Change 1 of 1.1.0'), findsOneWidget);
      await tapOn(tester, find.byKey(claude));

      // The notes it already has are better than an error.
      changelogs.failure = const AgentChangelogException('offline');
      await tapOn(tester, find.byKey(claude));
      expect(changelogs.requests, hasLength(3));
      expect(find.text('Could not load the changelog.'), findsNothing);
      expect(find.text('Change 1 of 1.1.0'), findsOneWidget);
    });

    testWidgets('offers the latest changes of an agent that is not installed', (
      tester,
    ) async {
      final definition = runtimes[1].definition;
      final details = find.byKey(ValueKey('agent-details-${definition.id}'));
      final toggle = find.byKey(ValueKey('agent-changelog-${definition.id}'));
      replaceRuntime(
        AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.notInstalled,
        ),
      );
      changelogs.changelog = AgentChangelog(releases: [release('3.0.0')]);
      await pumpScreen(tester);
      await tapOn(
        tester,
        find.byKey(const ValueKey('agent-absent-toggle-cli')),
      );
      expect(toggle, findsNothing);
      await tapOn(tester, details);
      expect(inRow(definition.id, find.text('Latest changes')), findsOneWidget);
      await tapOn(tester, toggle);
      expect(find.text('Change 1 of 3.0.0'), findsOneWidget);
    });

    testWidgets('offers the latest changes in the details without an update', (
      tester,
    ) async {
      changelogs.changelog = AgentChangelog(releases: [release('1.0.0')]);
      await pumpScreen(tester);
      expect(find.byKey(adapter), findsNothing);
      await tapOn(
        tester,
        find.byKey(const ValueKey('agent-details-acp:claude')),
      );
      expect(find.text('Latest changes'), findsOneWidget);
      await tapOn(tester, find.byKey(adapter));
      expect(find.text('Change 1 of 1.0.0'), findsOneWidget);

      // Folding the details does not take away what is being read.
      await tapOn(
        tester,
        find.byKey(const ValueKey('agent-details-acp:claude')),
      );
      expect(find.text('Change 1 of 1.0.0'), findsOneWidget);
    });

    testWidgets('says when an update has no notes yet', (tester) async {
      changelogs.changelog = AgentChangelog(
        unpublishedVersion: '1.1.0',
        releases: [release('1.0.0')],
      );
      await pumpScreen(tester);
      await tapOn(tester, find.byKey(claude));
      expect(find.text('v1.1.0 has no release notes yet'), findsOneWidget);
    });

    testWidgets('says when it does not reach the installed version', (
      tester,
    ) async {
      changelogs.changelog = AgentChangelog(
        since: '1.0.0',
        reachesInstalled: false,
        releases: [release('1.1.0')],
      );
      await pumpScreen(tester);
      await tapOn(tester, find.byKey(claude));
      expect(find.text('1+ releases'), findsOneWidget);
    });

    testWidgets('can retry a changelog that did not load', (tester) async {
      changelogs.failure = const AgentChangelogException('offline');
      await pumpScreen(tester);
      await tapOn(tester, find.byKey(claude));
      expect(find.text('Could not load the changelog.'), findsOneWidget);
      expect(find.text('Full changelog'), findsOneWidget);

      changelogs
        ..failure = null
        ..changelog = AgentChangelog(
          since: '1.0.0',
          releases: [release('1.1.0')],
        );
      await tapOn(tester, find.text('Retry'));
      expect(find.text('Could not load the changelog.'), findsNothing);
      expect(find.text('Change 1 of 1.1.0'), findsOneWidget);
    });

    testWidgets('reloads when the update has been installed', (tester) async {
      changelogs.changelog = AgentChangelog(
        since: '1.0.0',
        releases: [release('1.1.0')],
      );
      await pumpScreen(tester);
      await tapOn(tester, find.byKey(claude));
      replaceRuntime(
        AgentRuntimeInfo(
          definition: runtimes.first.definition,
          status: AgentRuntimeStatus.installed,
          installedVersion: '1.1.0',
          latestVersion: '1.1.0',
          executablePath: runtimes.first.executablePath,
          managedByPackageManager: true,
        ),
      );
      changelogs.changelog = AgentChangelog(
        releases: [release('1.1.0'), release('1.0.0')],
      );
      await tapOn(
        tester,
        find.byKey(const ValueKey('agent-management-refresh')),
      );
      expect(find.text('Latest changes'), findsOneWidget);
      expect(find.text('v1.0.0'), findsOneWidget);
      expect(changelogs.requests, hasLength(2));
    });

    testWidgets('is a labelled toggle and fits large text on a small phone', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      changelogs.changelog = AgentChangelog(
        since: '1.0.0',
        releases: [release('1.1.0', changes: 9), release('1.0.1')],
      );
      await pumpScreen(tester, textScaler: const TextScaler.linear(2));
      final toggle = find.bySemanticsLabel('Claude Code: Changes since v1.0.0');
      expect(toggle, findsOneWidget);
      await tapOn(tester, find.byKey(claude));
      expect(tester.takeException(), isNull);
      expect(find.text('v1.1.0'), findsOneWidget);
      semantics.dispose();
    });
  });

  testWidgets('Update all continues after the manager route is dismissed', (
    tester,
  ) async {
    runtimes[1] = secondUpdate();
    final first = runtimes.first;
    final second = runtimes[1];
    final firstResult = Completer<AgentRuntimeActionResult>();
    final secondResult = Completer<AgentRuntimeActionResult>();
    late void Function(String) output;
    when(() => updateRuntime(first)).thenAnswer((invocation) {
      output = invocation.namedArguments[#onOutput] as void Function(String);
      return firstResult.future;
    });
    when(() => updateRuntime(second)).thenAnswer((invocation) {
      output = invocation.namedArguments[#onOutput] as void Function(String);
      return secondResult.future;
    });
    final refreshedAfterDismiss = [first, installedFrom(second), runtimes[2]];
    when(() => service.checkForUpdates(session, forceRefresh: true))
        .thenAnswer((_) async => refreshedAfterDismiss);
    final published = <List<AgentRuntimeInfo>>[];
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          agentManagementServiceProvider.overrideWithValue(service),
          monetizationServiceProvider.overrideWithValue(billing),
          monetizationStateProvider.overrideWith((ref) => Stream.value(access)),
        ],
        child: MaterialApp(
          navigatorKey: navigator,
          home: const Scaffold(body: Text('Terminal')),
        ),
      ),
    );
    unawaited(
      navigator.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => AgentManagementScreen(
            session: session,
            onRuntimesRefreshed: published.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    published.clear();
    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await pumpFrames(tester);
    verify(() => updateRuntime(first)).called(1);
    verifyNever(() => updateRuntime(second));

    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.byType(AgentManagementScreen), findsNothing);
    expect(find.text('Terminal'), findsOneWidget);
    output('output after dismissal');
    firstResult.complete(
      const AgentRuntimeActionResult(succeeded: false, output: 'first failed'),
    );
    await tester.pumpAndSettle();
    verify(() => updateRuntime(second)).called(1);
    output('second update output');
    secondResult.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'done'),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    verify(() => service.checkForUpdates(session, forceRefresh: true))
        .called(1);
    expect(published, [refreshedAfterDismiss]);
    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(1);
  });

  testWidgets(
    'Claude usage offers only a matching Fable reset and confirms the selected kind',
    (tester) async {
      final deadline = DateTime.now().add(const Duration(days: 1));
      var spent = false;
      when(() => service.consumeUsageReset(session, 'claude', 'fable'))
          .thenAnswer((_) async {
            spent = true;
            return AgentResetOutcome.reset;
          });
      when(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).thenAnswer(
        (_) async => {
          'cli:claude': AgentUsage(
            status: AgentUsageStatus.available,
            claudeResetsByAccount: {
              'Claude': [
                const ClaudeResetGrant(
                  kind: ClaudeResetKind.weekly,
                  count: 2,
                  clears: {'weekly'},
                  key: 'weekly',
                ),
                if (!spent)
                  ClaudeResetGrant(
                    kind: ClaudeResetKind.fable,
                    count: 1,
                    clears: {'session', 'fable'},
                    key: 'fable',
                    expiresAt: deadline,
                  ),
              ],
            },
            windows: [
              const AgentUsageWindow(label: 'Weekly', usedPercent: 38),
              AgentUsageWindow(
                label: 'Weekly · Fable',
                usedPercent: spent ? 0 : 100,
              ),
            ],
          ),
        },
      );
      await pumpScreen(tester);
      expect(find.text('1 Fable reset available'), findsOneWidget);
      expect(find.text('2 Weekly resets available'), findsOneWidget);
      expect(find.text('Later'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, 'Use reset'), findsOneWidget);
      await tester.ensureVisible(find.text('Use reset'));
      await tester.tap(find.text('Use reset'));
      await tester.pumpAndSettle();
      expect(find.text('Use a Fable reset?'), findsOneWidget);
      expect(find.textContaining('your last Fable reset'), findsOneWidget);
      expect(find.textContaining('5-hour allowance'), findsOneWidget);
      expect(find.textContaining('Reset expires'), findsOneWidget);
      expect(spent, isFalse);
      await tester.tap(find.text('Use 1 reset'));
      await tester.pumpAndSettle();
      verify(() => service.consumeUsageReset(session, 'claude', 'fable'))
          .called(1);
      expect(find.text('1 Fable reset available'), findsNothing);
      expect(find.text('2 Weekly resets available'), findsOneWidget);
      expect(find.text('Use reset'), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('agent-details-cli:claude')),
      );
      await tester.tap(find.byKey(const ValueKey('agent-details-cli:claude')));
      await tester.pumpAndSettle();
      expect(find.text('Use reset'), findsOneWidget);
    },
  );

  testWidgets(
    'an exhausted account offers a reset, waits for confirmation and re-reads usage',
    (tester) async {
      runtimes = [
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.firstWhere(
            (d) => d.id == 'cli:codex',
          ),
          status: AgentRuntimeStatus.installed,
          executablePath: '/bin/codex',
        ),
      ];
      final pending = Completer<AgentResetOutcome>();
      when(() => service.consumeUsageReset(session, 'codex', 'chosen'))
          .thenAnswer((_) => pending.future);
      when(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).thenAnswer(
        (_) async => {
          'cli:codex': AgentUsage(
            status: AgentUsageStatus.available,
            resetCredits: pending.isCompleted ? 1 : 2,
            resetKey: pending.isCompleted ? null : 'chosen',
            windows: [
              AgentUsageWindow(
                label: 'Weekly',
                usedPercent: pending.isCompleted ? 0 : 100,
                resetsAt: DateTime.now().add(const Duration(days: 1)),
              ),
            ],
          ),
        },
      );
      await pumpScreen(tester);
      expect(find.text('2 resets available'), findsOneWidget);
      await tester.tap(findTooltip('Dismiss reset offer'));
      await tester.pumpAndSettle();
      expect(find.text('2 resets available'), findsOneWidget);
      expect(find.text('Use reset'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('agent-details-cli:codex')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Use reset'));
      await tester.tap(find.text('Use reset'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Scheduled refill'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      verifyNever(() => service.consumeUsageReset(session, 'codex', any()));
      await tester.tap(find.text('Use reset'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use 1 reset'));
      await pumpFrames(tester);
      expect(find.text('Resetting…'), findsOneWidget);
      expect(refreshHandler(tester), isNull);
      pending.complete(AgentResetOutcome.reset);
      await tester.pumpAndSettle();
      verify(() => service.consumeUsageReset(session, 'codex', 'chosen'))
          .called(1);
      expect(find.text('1 reset available'), findsOneWidget);
      expect(find.text('Use reset'), findsNothing);
      expect(find.textContaining('100% remaining'), findsOneWidget);
    },
  );

  testWidgets('usage loads independently and refreshes with runtime checks', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final pending = Completer<Map<String, AgentUsage>>();
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) => pending.future);
    await pumpScreen(tester);
    expect(find.text('Checking usage…'), findsWidgets);
    final announcement = find.byKey(const ValueKey('agent-usage-announcement'));
    expect(
      tester.widget<Semantics>(announcement).properties.liveRegion,
      isTrue,
    );
    expect(
      tester.getSemantics(announcement).label,
      contains('Checking account usage.'),
    );
    expect(refreshHandler(tester), isNotNull);
    pending.complete({
      'cli:claude': AgentUsage(
        status: AgentUsageStatus.available,
        windows: [
          AgentUsageWindow(
            label: '5 hours',
            usedPercent: 100,
            resetsAt: DateTime.now().add(const Duration(hours: 1)),
          ),
        ],
      ),
    });
    await tester.pumpAndSettle();
    expect(find.text('5 hours · 0% remaining · Limit reached'), findsOneWidget);
    expect(
      tester.getSemantics(announcement).label,
      contains('Account usage checks complete.'),
    );
    await tester.tap(find.byKey(const ValueKey('agent-management-refresh')));
    await tester.pumpAndSettle();
    verify(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).called(2);
    semantics.dispose();
  });

  testWidgets('ACP rows show neither usage checks nor usage results', (
    tester,
  ) async {
    final pending = Completer<Map<String, AgentUsage>>();
    List<AgentRuntimeInfo>? requested;
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((call) {
      requested = call.positionalArguments[1] as List<AgentRuntimeInfo>;
      return pending.future;
    });
    await pumpScreen(tester);
    final acpId = runtimes.last.definition.id;
    expect(requested, isNotEmpty);
    expect(
      requested!.every(
        (runtime) => runtime.definition.kind == AgentRuntimeKind.cli,
      ),
      isTrue,
    );
    expect(inRow(acpId, find.text('Checking usage…')), findsNothing);
    expect(inRow('cli:claude', find.text('Checking usage…')), findsOneWidget);
    pending.complete({
      'cli:claude': const AgentUsage(
        status: AgentUsageStatus.available,
        windows: [AgentUsageWindow(label: 'CLI allowance', usedPercent: 25)],
      ),
      acpId: const AgentUsage(
        status: AgentUsageStatus.available,
        windows: [AgentUsageWindow(label: 'ACP allowance', usedPercent: 50)],
      ),
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('CLI allowance'), findsOneWidget);
    expect(find.textContaining('ACP allowance'), findsNothing);
    await tester.tap(find.byKey(ValueKey('agent-details-$acpId')));
    await tester.pumpAndSettle();
    expect(find.textContaining('ACP allowance'), findsNothing);
    expect(inRow(acpId, find.text('Installed version')), findsOneWidget);
  });

  testWidgets('empty usage checks announce completion', (tester) async {
    final semantics = tester.ensureSemantics();
    runtimes = [
      for (final definition in agentCliRuntimeDefinitions)
        AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.notInstalled,
        ),
    ];
    final pending = Completer<Map<String, AgentUsage>>();
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) => pending.future);
    await pumpScreen(tester);
    final announcement = find.byKey(const ValueKey('agent-usage-announcement'));
    expect(
      tester.getSemantics(announcement).label,
      contains('Checking account usage.'),
    );
    pending.complete({});
    await tester.pumpAndSettle();
    expect(
      tester.widget<Semantics>(announcement).properties.liveRegion,
      isTrue,
    );
    expect(
      tester.getSemantics(announcement).label,
      contains('Account usage checks complete.'),
    );
    semantics.dispose();
  });

  for (final id in ['cli:antigravity', 'cli:grok']) {
    testWidgets('$id offers Install and runs the managed action', (
      tester,
    ) async {
      final definition = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == id,
      );
      final missing = AgentRuntimeInfo(
        definition: definition,
        status: AgentRuntimeStatus.notInstalled,
      );
      runtimes = [missing];
      when(
        () => service.installOrUpdate(
          session,
          definition,
          update: false,
          current: missing,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) async {
        runtimes = [
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: '1.2.3',
          ),
        ];
        return const AgentRuntimeActionResult(
          succeeded: true,
          output: 'installed',
        );
      });
      await pumpScreen(tester);
      expect(find.text('Install'), findsOneWidget);
      final action = find.byKey(ValueKey('agent-action-$id'));
      expect(tester.widget<OutlinedButton>(action).onPressed, isNotNull);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(find.text('Installed v1.2.3'), findsOneWidget);
      verify(
        () => service.installOrUpdate(
          session,
          definition,
          update: false,
          current: missing,
          onOutput: any(named: 'onOutput'),
        ),
      ).called(1);
    });
  }

  testWidgets(
    'deprecated Cursor Agent is hidden when absent and shown read-only with migration note when installed',
    (tester) async {
      final cursor = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:cursor',
      );
      final grok = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:grok',
      );
      runtimes = [
        AgentRuntimeInfo(
          definition: cursor,
          status: AgentRuntimeStatus.notInstalled,
          message: cursor.deprecationMessage,
        ),
        AgentRuntimeInfo(
          definition: grok,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0.13',
          executablePath: '/Users/dev/.grok/bin/grok',
        ),
      ];
      await pumpScreen(tester);
      expect(find.text('Grok Build'), findsOneWidget);
      expect(find.text('Cursor Agent'), findsNothing);
      expect(
        find.byKey(const ValueKey('agent-action-cli:cursor')),
        findsNothing,
      );

      runtimes = [
        AgentRuntimeInfo(
          definition: cursor,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2026.12.04-3564be9',
          executablePath: '/Users/dev/.local/bin/cursor-agent',
          detectionSource: 'PATH',
          message: cursor.deprecationMessage,
        ),
        AgentRuntimeInfo(
          definition: grok,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0.13',
          executablePath: '/Users/dev/.grok/bin/grok',
        ),
      ];
      await tester.tap(find.byKey(const ValueKey('agent-management-refresh')));
      await tester.pumpAndSettle();
      expect(find.text('Cursor Agent'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('agent-action-cli:cursor')),
        findsNothing,
      );
      expect(find.textContaining('Grok Build'), findsWidgets);
    },
  );

  testWidgets('free users cannot probe a directly opened manager', (
    tester,
  ) async {
    access = access.copyWith(
      entitlements: const MonetizationEntitlements.free(),
    );
    await pumpScreen(tester);
    expect(find.text('Agent Management requires Pro'), findsOneWidget);
    expect(find.text('Unlock Pro'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent-management-refresh')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
    verifyNever(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    );
    await tester.tap(find.text('Unlock Pro'));
    await tester.pumpAndSettle();
    expect(find.text('Manage remote coding agents'), findsOneWidget);
    verifyNever(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    );
  });

  testWidgets('revoking Pro hides manager controls and blocks stale actions', (
    tester,
  ) async {
    final states = StreamController<MonetizationState>();
    addTearDown(states.close);
    await pumpScreen(tester, states: states.stream);
    final action = tester
        .widget<OutlinedButton>(
          find.byKey(const ValueKey('agent-action-cli:claude')),
        )
        .onPressed!;
    clearInteractions(service);
    access = access.copyWith(
      entitlements: const MonetizationEntitlements.free(),
    );
    action();
    states.add(access);
    await tester.pumpAndSettle();
    expect(find.text('Agent Management requires Pro'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-action-cli:claude')), findsNothing);
    verifyNever(
      () => service.installOrUpdate(
        session,
        runtimes.first.definition,
        update: true,
        current: runtimes.first,
        onOutput: any(named: 'onOutput'),
      ),
    );
    verifyNever(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    );
  });

  testWidgets('store capture redacts executable paths in rows and details', (
    tester,
  ) async {
    const redacted = bool.fromEnvironment('STORE_SCREENSHOT_REDACT_IDENTITIES');
    const path = '/Users/private-owner/.local/bin/claude';
    runtimes = [
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.1.0',
        executablePath: path,
        detectionSource: 'PATH',
      ),
    ];
    await pumpScreen(tester);
    expect(
      find.text(redacted ? 'PATH · claude' : 'PATH · $path'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('agent-details-cli:claude')));
    await tester.pumpAndSettle();
    expect(find.text(redacted ? 'claude' : path), findsOneWidget);
    expect(
      find.textContaining('private-owner'),
      redacted ? findsNothing : findsWidgets,
    );
    expect(find.text('Installed v2.1.0'), findsOneWidget);
  });

  testWidgets('renders CLI and ACP status with source paths', (tester) async {
    await pumpScreen(tester);

    expect(find.text('Agent Management'), findsOneWidget);
    expect(find.text('agent CLIs'), findsOneWidget);
    expect(find.text('ACP adapters'), findsOneWidget);
    expect(find.text('Update v1.0.0 → v1.1.0'), findsOneWidget);
    expect(
      find.text(
        const bool.fromEnvironment('STORE_SCREENSHOT_REDACT_IDENTITIES')
            ? 'Homebrew · claude'
            : 'Homebrew · /opt/homebrew/bin/claude',
      ),
      findsOneWidget,
    );
    expect(find.text('Installed v1.0.0'), findsOneWidget);
    expect(find.text('Not installed · latest v1.0.0'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('agent-absent-toggle-cli')));
    await tester.pumpAndSettle();
    expect(find.text('Not installed · latest v1.0.0'), findsOneWidget);
  });

  testWidgets(
    'hold hides an installed agent and its adapter until unhidden on this host',
    (tester) async {
      await pumpScreen(tester);
      final cli = find.byKey(const ValueKey('agent-runtime-cli:claude'));
      final adapter = find.byKey(const ValueKey('agent-runtime-acp:claude'));
      final fold = find.byKey(const ValueKey('agent-absent-toggle-cli'));
      expect(cli, findsOneWidget);
      expect(adapter, findsOneWidget);
      await tester.longPress(find.text('Claude Code'));
      await tester.pumpAndSettle();
      expect(cli, findsNothing);
      expect(adapter, findsNothing);
      expect(find.text('1 hidden · 1 not installed'), findsOneWidget);
      expect(find.text('1 hidden'), findsOneWidget);
      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('1 update available'), findsNothing);
      expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
      expect(find.text('Claude Code hidden on this host'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('Undo'), findsNothing);
      verifyNever(() => updateRuntime(runtimes.first));

      // Recreate the provider scope to read back the saved setting.
      await tester.pumpWidget(const SizedBox.shrink());
      when(() => session.hostId).thenReturn(8);
      await pumpScreen(tester);
      expect(cli, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      when(() => session.hostId).thenReturn(7);
      await pumpScreen(tester);
      expect(cli, findsNothing);
      await tester.tap(fold);
      await tester.pumpAndSettle();
      expect(
        inRow('cli:claude', find.text('Hidden · Hold to unhide')),
        findsOneWidget,
      );
      expect(
        inRow('cli:claude', find.text('Update v1.0.0 → v1.1.0')),
        findsOneWidget,
      );
      await tester.longPress(cli);
      await tester.pumpAndSettle();
      expect(find.text('Hidden · Hold to unhide'), findsNothing);
      expect(adapter, findsOneWidget);
      expect(find.text('1 update available'), findsOneWidget);
      await tester.tap(fold);
      await tester.pumpAndSettle();
      expect(cli, findsOneWidget);
      expect(
        await SettingsService(db).getJson(SettingKeys.hiddenAgentTools),
        isNull,
      );
    },
  );

  testWidgets('keyboard users can hide and restore an agent from its details', (
    tester,
  ) async {
    runtimes = [installedFrom(runtimes.first)];
    await pumpScreen(tester);

    Future<void> activate(String label, LogicalKeyboardKey key) async {
      final target = find.text(label);
      expect(target, findsOneWidget);
      bool focused() => Focus.of(tester.element(target)).hasPrimaryFocus;
      for (var i = 0; i < 10 && !focused(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(focused(), isTrue, reason: 'Tab should reach $label');
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    final row = find.byKey(const ValueKey('agent-runtime-cli:claude'));
    await activate('Claude Code', LogicalKeyboardKey.enter);
    await activate('Hide agent', LogicalKeyboardKey.space);
    expect(row, findsNothing);
    await activate('1 hidden', LogicalKeyboardKey.enter);
    await activate('Claude Code', LogicalKeyboardKey.space);
    await activate('Unhide agent', LogicalKeyboardKey.enter);
    expect(row, findsOneWidget);
    expect(find.text('1 hidden'), findsNothing);
    expect(find.text('Hidden · Hold to unhide'), findsNothing);
  });

  testWidgets(
    'hiding the only installed agent creates a fold and can be undone',
    (tester) async {
      runtimes = [installedFrom(runtimes.first)];
      await pumpScreen(tester);
      final cli = find.byKey(const ValueKey('agent-runtime-cli:claude'));
      await tester.longPress(cli);
      await tester.pumpAndSettle();
      expect(cli, findsNothing);
      expect(find.text('1 hidden'), findsOneWidget);
      expect(find.textContaining('No agents on this host yet'), findsNothing);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(cli, findsOneWidget);
      expect(find.text('1 hidden'), findsNothing);
    },
  );

  testWidgets(
    'holding a missing agent does nothing and hiding closes an open fold',
    (tester) async {
      await pumpScreen(tester);
      final fold = find.byKey(const ValueKey('agent-absent-toggle-cli'));
      final missing = find.byKey(const ValueKey('agent-runtime-cli:copilot'));
      final installed = find.byKey(const ValueKey('agent-runtime-cli:claude'));
      await tester.tap(fold);
      await tester.pumpAndSettle();
      await tester.longPress(missing);
      await tester.pumpAndSettle();
      expect(missing, findsOneWidget);
      expect(find.text('Undo'), findsNothing);
      await tester.longPress(installed);
      await tester.pumpAndSettle();
      expect(missing, findsNothing);
      expect(installed, findsNothing);
      expect(find.text('1 hidden · 1 not installed'), findsOneWidget);
    },
  );

  testWidgets('folds agents missing from the host behind each section', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    AgentRuntimeDefinition cli(String id) =>
        agentCliRuntimeDefinitions.singleWhere((d) => d.id == id);
    runtimes = [
      AgentRuntimeInfo(
        definition: cli('cli:claude'),
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.1.0',
      ),
      AgentRuntimeInfo(
        definition: cli('cli:copilot'),
        status: AgentRuntimeStatus.notInstalled,
      ),
      AgentRuntimeInfo(
        definition: cli('cli:codex'),
        status: AgentRuntimeStatus.unavailable,
      ),
      AgentRuntimeInfo(
        definition: cli('cli:opencode'),
        status: AgentRuntimeStatus.failed,
        message: 'probe timed out',
      ),
      AgentRuntimeInfo(
        definition: agentStandaloneAcpRuntimeDefinitions.first,
        status: AgentRuntimeStatus.notInstalled,
      ),
    ];
    await pumpScreen(tester);

    final cliToggle = find.byKey(const ValueKey('agent-absent-toggle-cli'));
    final acpToggle = find.byKey(
      const ValueKey('agent-absent-toggle-acpAdapter'),
    );
    bool? toggleExpanded(Finder toggle) => tester
        .widget<Semantics>(
          find.descendant(of: toggle, matching: find.byType(Semantics)).first,
        )
        .properties
        .expanded;

    expect(find.text('Installed versions and account usage'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:claude')),
      findsOneWidget,
    );
    // A failed probe proves nothing about the install, so it stays visible.
    expect(inRow('cli:opencode', find.text('Check failed')), findsOneWidget);
    for (final id in ['cli:copilot', 'cli:codex', 'acp:claude']) {
      expect(find.byKey(ValueKey('agent-runtime-$id')), findsNothing);
    }
    expect(find.text('1/4'), findsOneWidget);
    expect(find.text('0/1'), findsOneWidget);
    expect(find.bySemanticsLabel('1 of 4 installed'), findsOneWidget);
    expect(
      find.descendant(of: cliToggle, matching: find.text('2 not installed')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: cliToggle, matching: find.text('Copilot CLI, Codex')),
      findsOneWidget,
    );
    // The section already says ACP, so the preview drops the suffix.
    expect(
      find.descendant(of: acpToggle, matching: find.text('Claude Code')),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('2 agent CLIs not installed: Copilot CLI, Codex'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('1 ACP adapter not installed: Claude Code'),
      findsOneWidget,
    );
    expect(toggleExpanded(cliToggle), isFalse);
    expect(tester.getSize(cliToggle).height, greaterThanOrEqualTo(48));

    await tester.tap(cliToggle);
    await tester.pumpAndSettle();

    expect(toggleExpanded(cliToggle), isTrue);
    expect(find.text('Copilot CLI, Codex'), findsNothing);
    expect(inRow('cli:copilot', find.text('Not installed')), findsOneWidget);
    expect(inRow('cli:codex', find.text('Unavailable')), findsOneWidget);
    expect(
      tester
          .getTopLeft(find.byKey(const ValueKey('agent-runtime-cli:copilot')))
          .dy,
      greaterThan(tester.getBottomLeft(cliToggle).dy - 1),
    );
    expect(
      find.byKey(const ValueKey('agent-runtime-acp:claude')),
      findsNothing,
    );

    await tester.tap(cliToggle);
    await tester.pumpAndSettle();

    expect(toggleExpanded(cliToggle), isFalse);
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:copilot')),
      findsNothing,
    );

    // Screen readers activate the disclosure through its semantics node.
    tester.semantics.tap(
      find.semantics.byLabel('2 agent CLIs not installed: Copilot CLI, Codex'),
    );
    await tester.pumpAndSettle();
    expect(toggleExpanded(cliToggle), isTrue);
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:copilot')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('an empty host lists every agent and keeps them listed after '
      'the first install', (tester) async {
    final claude = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.first,
      status: AgentRuntimeStatus.notInstalled,
    );
    runtimes = [
      claude,
      AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions[1],
        status: AgentRuntimeStatus.notInstalled,
      ),
      AgentRuntimeInfo(
        definition: agentStandaloneAcpRuntimeDefinitions.first,
        status: AgentRuntimeStatus.notInstalled,
      ),
    ];
    when(
      () => service.installOrUpdate(
        session,
        claude.definition,
        update: false,
        current: claude,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((_) async {
      runtimes[0] = AgentRuntimeInfo(
        definition: claude.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.1.0',
      );
      return const AgentRuntimeActionResult(succeeded: true, output: 'ok');
    });
    await pumpScreen(tester);

    expect(
      find.text('No agents on this host yet. Install one below.'),
      findsOneWidget,
    );
    expect(find.text('0/2'), findsOneWidget);
    for (final id in ['cli:claude', 'cli:copilot', 'acp:claude']) {
      expect(find.byKey(ValueKey('agent-runtime-$id')), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('agent-absent-toggle-cli')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await tester.pumpAndSettle();

    expect(inRow('cli:claude', find.text('Installed v2.1.0')), findsOneWidget);
    expect(find.text('Installed versions and account usage'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    // The rest of the catalog stays open under the new disclosure.
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:copilot')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('agent-runtime-acp:claude')),
      findsOneWidget,
    );
    final toggle = find.byKey(const ValueKey('agent-absent-toggle-cli'));
    expect(
      find.descendant(of: toggle, matching: find.text('1 not installed')),
      findsOneWidget,
    );

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:copilot')),
      findsNothing,
    );
  });

  testWidgets('reduced motion permits usage and detail layout changes', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final pending = Completer<Map<String, AgentUsage>>();
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) => pending.future);
    await pumpScreen(tester);
    pending.complete({
      'cli:claude': const AgentUsage(
        status: AgentUsageStatus.available,
        windows: [
          AgentUsageWindow(label: 'Weekly', usedPercent: 25),
          AgentUsageWindow(label: 'Session', usedPercent: 10),
        ],
      ),
    });
    await tester.pumpAndSettle();
    expect(find.text('Weekly · 75% remaining'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-details-cli:claude')));
    await tester.pumpAndSettle();
    expect(find.text('/opt/homebrew/bin/claude'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens on the cached state and refreshes it in place', (
    tester,
  ) async {
    final usage = {
      'cli:claude': AgentUsage(
        status: AgentUsageStatus.available,
        windows: [
          AgentUsageWindow(
            label: 'Weekly',
            usedPercent: 25,
            resetsAt: DateTime.now().add(const Duration(days: 3)),
          ),
        ],
      ),
    };
    when(() => service.cachedState(session))
        .thenReturn((runtimes: runtimes, usage: usage));
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) async => usage);
    final metadata = Completer<List<AgentRuntimeInfo>>();
    when(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).thenAnswer((invocation) {
      // Discovery knows nothing about registry versions yet.
      (invocation.namedArguments[#onDiscovered]
          as void Function(List<AgentRuntimeInfo>))([
        for (final runtime in runtimes)
          AgentRuntimeInfo(
            definition: runtime.definition,
            status: runtime.hasUpdate
                ? AgentRuntimeStatus.installed
                : runtime.status,
            installedVersion: runtime.installedVersion,
            executablePath: runtime.executablePath,
            detectionSource: runtime.detectionSource,
            managedByPackageManager: runtime.managedByPackageManager,
          ),
      ]);
      return metadata.future;
    });

    await pumpScreen(tester, settle: false);

    expect(find.byKey(const ValueKey('agent-checking-cli')), findsNothing);
    expect(
      inRow('cli:claude', find.text('Update v1.0.0 → v1.1.0')),
      findsOneWidget,
    );
    expect(find.text('Weekly · 75% remaining'), findsOneWidget);
    expect(inRow('cli:claude', find.textContaining('Resets ')), findsOneWidget);
    // A cached probe can arrive before this host's visibility preferences.
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
    Rect at(String key) => tester.getRect(find.byKey(ValueKey(key)));
    final toggle = at('agent-absent-toggle-cli');
    final acp = at('agent-runtime-acp:claude');

    await pumpFrames(tester);
    expect(find.text('Refreshing versions…'), findsOneWidget);
    // Discovery must not turn the known update back into a plain install.
    expect(
      inRow('cli:claude', find.text('Update v1.0.0 → v1.1.0')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('agent-update-all')), findsOneWidget);

    metadata.complete(runtimes);
    await tester.pumpAndSettle();
    expect(find.text('Installed versions and account usage'), findsOneWidget);
    expect(at('agent-absent-toggle-cli'), toggle);
    expect(at('agent-runtime-acp:claude'), acp);
  });

  testWidgets('a single quota fills the checking space without moving rows', (
    tester,
  ) async {
    final pending = Completer<Map<String, AgentUsage>>();
    when(
      () => service.readUsage(
        session,
        any(),
        forceRefresh: any(named: 'forceRefresh'),
        shouldContinue: any(named: 'shouldContinue'),
        onUpdate: any(named: 'onUpdate'),
      ),
    ).thenAnswer((_) => pending.future);
    await pumpScreen(tester);
    final toggle = find.byKey(const ValueKey('agent-absent-toggle-cli'));
    final before = tester.getRect(toggle);
    expect(inRow('cli:claude', find.text('Checking usage…')), findsOneWidget);

    // No reset time: a dated reset line wraps in the square test font.
    pending.complete({
      'cli:claude': const AgentUsage(
        status: AgentUsageStatus.available,
        windows: [AgentUsageWindow(label: 'Weekly', usedPercent: 25)],
      ),
    });
    await tester.pumpAndSettle();

    expect(find.text('Weekly · 75% remaining'), findsOneWidget);
    expect(tester.getRect(toggle), before);
  });

  testWidgets('discovery holds one checking line per section', (tester) async {
    final discovery = Completer<List<AgentRuntimeInfo>>();
    when(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).thenAnswer((_) => discovery.future);
    await pumpScreen(tester, settle: false);
    await pumpFrames(tester);

    expect(
      find.text('Checking ${agentCliRuntimeDefinitions.length} agent CLIs…'),
      findsOneWidget,
    );
    expect(
      find.text(
        'Checking ${agentStandaloneAcpRuntimeDefinitions.length} ACP adapters…',
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:claude')),
      findsNothing,
    );

    discovery.complete(runtimes);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('agent-checking-cli')), findsNothing);
    expect(find.text('Checking installed agents…'), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:claude')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('agent-runtime-cli:copilot')),
      findsNothing,
    );
  });

  testWidgets('compact rows avoid overflow on narrow phones', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    runtimes[0] = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.first,
      status: AgentRuntimeStatus.updateAvailable,
      installedVersion: '2026.08.12345',
      latestVersion: '2026.09.67890',
      executablePath:
          '/Users/developer/.local/share/version-manager/bin/claude-code',
      detectionSource: 'npm global package manager',
      managedByPackageManager: true,
    );

    await pumpScreen(tester);

    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('agent-action-cli:claude')),
      findsOneWidget,
    );
  });

  testWidgets('repairs an agent with skipped install scripts', (tester) async {
    final broken = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.firstWhere(
        (definition) => definition.id == 'cli:opencode',
      ),
      status: AgentRuntimeStatus.needsRepair,
      executablePath: '/usr/local/bin/opencode',
      detectionSource: 'npm global',
      managedByPackageManager: true,
      message: 'Required setup scripts did not run.',
    );
    runtimes[1] = broken;
    when(
      () => service.installOrUpdate(
        session,
        broken.definition,
        update: false,
        current: broken,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((_) async {
      runtimes[1] = AgentRuntimeInfo(
        definition: broken.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '0.5.2',
        executablePath: '/usr/local/bin/opencode',
        detectionSource: 'npm global',
        managedByPackageManager: true,
      );
      return const AgentRuntimeActionResult(
        succeeded: true,
        output: 'repaired',
      );
    });
    await pumpScreen(tester);

    expect(find.text('Needs repair'), findsOneWidget);
    await tester.tap(find.text('Repair'));
    await tester.pumpAndSettle();

    expect(find.text('OpenCode ready'), findsNothing);
    expect(find.text('Needs repair'), findsNothing);
    expect(find.text('Installed v0.5.2'), findsOneWidget);
    verify(
      () => service.installOrUpdate(
        session,
        broken.definition,
        update: false,
        current: broken,
        onOutput: any(named: 'onOutput'),
      ),
    ).called(1);
  });

  testWidgets('pull-to-refresh re-probes all runtimes', (tester) async {
    await pumpScreen(tester);
    clearInteractions(service);

    await tester.drag(
      find.byKey(const ValueKey('agent-management-list')),
      const Offset(0, 320),
    );
    await tester.pumpAndSettle();

    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(1);
  });

  testWidgets('header refresh re-probes all runtimes', (tester) async {
    await pumpScreen(tester);

    await tester.tap(find.byKey(const ValueKey('agent-management-refresh')));
    await tester.pumpAndSettle();

    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(2);
  });

  testWidgets(
    'installed CLI without an available update has no Update action',
    (tester) async {
      runtimes[0] = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        executablePath: '/usr/local/bin/claude',
        detectionSource: 'PATH',
        managedByPackageManager: true,
      );
      await pumpScreen(tester);

      expect(find.text('Check & update'), findsNothing);
      expect(
        find.byKey(const ValueKey('agent-action-cli:claude')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('agent-recheck-cli:claude')),
        findsOneWidget,
      );
    },
  );

  testWidgets('Update all skips hidden CLIs and adapters even when expanded', (
    tester,
  ) async {
    final hidden = runtimes.first;
    final visible = secondUpdate();
    final adapter = AgentRuntimeInfo(
      definition: runtimes.last.definition,
      status: AgentRuntimeStatus.updateAvailable,
      managedByPackageManager: true,
    );
    runtimes = [hidden, visible, adapter];
    for (final runtime in runtimes) {
      when(() => updateRuntime(runtime)).thenAnswer((_) async {
        replaceRuntime(installedFrom(runtime));
        return const AgentRuntimeActionResult(succeeded: true, output: 'ok');
      });
    }
    await pumpScreen(tester);
    expect(find.text('3 updates available'), findsOneWidget);
    await tester.longPress(find.text('Claude Code'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-absent-toggle-cli')));
    await tester.pumpAndSettle();
    expect(find.text('1 update available'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await tester.pumpAndSettle();
    verify(() => updateRuntime(visible)).called(1);
    verifyNever(() => updateRuntime(hidden));
    verifyNever(() => updateRuntime(adapter));
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await tester.pumpAndSettle();
    verify(() => updateRuntime(hidden)).called(1);
    verifyNever(() => updateRuntime(adapter));
  });

  testWidgets('Update all runs every confirmed update', (tester) async {
    final second = secondUpdate();
    runtimes[1] = second;
    final updates = [runtimes.first, second];
    for (final runtime in updates) {
      when(() => updateRuntime(runtime)).thenAnswer((_) async {
        replaceRuntime(installedFrom(runtime));
        return const AgentRuntimeActionResult(
          succeeded: true,
          output: 'updated',
        );
      });
    }
    await pumpScreen(tester);

    expect(find.text('2 updates available'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await tester.pumpAndSettle();

    expect(find.text('All agents updated'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    for (final runtime in updates) {
      verify(() => updateRuntime(runtime)).called(1);
    }
  });

  testWidgets('Update all continues after a failure and refreshes once', (
    tester,
  ) async {
    final first = runtimes.first;
    final second = secondUpdate(withMetadata: false);
    runtimes[1] = second;
    final started = <String>[];
    for (final runtime in [first, second]) {
      when(() => updateRuntime(runtime)).thenAnswer((_) async {
        started.add(runtime.definition.id);
        return AgentRuntimeActionResult(
          succeeded: runtime != first,
          output: 'finished',
        );
      });
    }
    await pumpScreen(tester);
    clearInteractions(service);
    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await tester.pumpAndSettle();
    expect(started, [first.definition.id, second.definition.id]);
    expect(find.text('Some updates failed'), findsOneWidget);
    expect(
      find.text('Could not update ${first.definition.label}.'),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(1);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(refreshHandler(tester), isNotNull);
  });

  testWidgets('action errors clear progress and show a failure dialog', (
    tester,
  ) async {
    when(
      () => service.installOrUpdate(
        session,
        agentCliRuntimeDefinitions.first,
        update: true,
        current: runtimes.first,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenThrow(StateError('connection closed'));
    await pumpScreen(tester);

    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await tester.pumpAndSettle();

    expect(find.text('Claude Code failed'), findsOneWidget);
    expect(
      find.text(
        'The remote command could not be completed. Check the connection and try again.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('connection closed'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-action-cli:claude')),
      findsOneWidget,
    );
  });

  testWidgets('refresh errors show friendly copy without raw exception text', (
    tester,
  ) async {
    when(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).thenThrow(StateError('socket reset by peer'));
    await pumpScreen(tester);

    expect(
      find.text(
        'Could not check installed agents. Check the connection and try again.',
      ),
      findsWidgets,
    );
    expect(find.textContaining('socket reset'), findsNothing);
  });

  testWidgets('successful update refreshes inline without a dialog', (
    tester,
  ) async {
    final current = runtimes.first;
    when(
      () => service.installOrUpdate(
        session,
        agentCliRuntimeDefinitions.first,
        update: true,
        current: current,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((invocation) async {
      final onOutput =
          invocation.namedArguments[#onOutput] as ValueChanged<String>?;
      onOutput?.call('updated package');
      runtimes[0] = AgentRuntimeInfo(
        definition: agentCliRuntimeDefinitions.first,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.1.0',
        executablePath: '/opt/homebrew/bin/claude',
        detectionSource: 'Homebrew',
        managedByPackageManager: true,
      );
      return const AgentRuntimeActionResult(
        succeeded: true,
        output: 'updated package',
        exitCode: 0,
      );
    });
    await pumpScreen(tester);

    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await tester.pumpAndSettle();

    expect(find.text('Claude Code ready'), findsNothing);
    expect(find.text('updated package'), findsNothing);
    expect(find.text('Installed v1.1.0'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);

    verify(
      () => service.installOrUpdate(
        session,
        agentCliRuntimeDefinitions.first,
        update: true,
        current: current,
        onOutput: any(named: 'onOutput'),
      ),
    ).called(1);
    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(2);
  });
  testWidgets('live update output plays in a small terminal', (tester) async {
    tester.view
      ..physicalSize = const Size(400, 548)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    final definition = agentCliRuntimeDefinitions.first;
    final result = Completer<AgentRuntimeActionResult>();
    late ValueChanged<String> output;
    when(
      () => service.installOrUpdate(
        session,
        definition,
        update: true,
        current: runtimes.first,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((invocation) {
      output = invocation.namedArguments[#onOutput] as ValueChanged<String>;
      return result.future;
    });
    await pumpScreen(tester);
    final panel = find.byKey(const ValueKey('agent-output-cli:claude'));

    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await pumpFrames(tester);
    expect(panel, findsNothing);

    for (var i = 1; i <= 20; i++) {
      output('line $i\n');
    }
    output('\x1b[999D\x1b[J◐  Updating');
    output('\x1b[999D\x1b[J◓  Updating.');
    await pumpFrames(tester);
    expect(
      find.descendant(of: panel, matching: find.byType(MonkeyTerminalView)),
      findsOneWidget,
    );
    // Six whole rows and no slack above them, where part of the row that
    // scrolled off would show.
    final view = tester.state<MonkeyTerminalViewState>(
      find.descendant(of: panel, matching: find.byType(MonkeyTerminalView)),
    );
    expect(view.widget.terminal.viewHeight, 6);
    expect(
      tester.getSize(panel).height,
      6 * view.renderTerminal.cellSize.height + 12,
    );
    final node = tester.getSemantics(panel);
    expect(node.label, '${definition.label} output');
    // The terminal's own scroller is hidden from screen readers.
    expect(node.childrenCount, 0);
    expect(node.value, startsWith('line 1\n'));
    expect(node.value, endsWith('line 20\n◓  Updating.'));

    // The panel shows only the newest rows; a drag on it scrolls the page.
    final page = tester.state<ScrollableState>(
      find.ancestor(of: panel, matching: find.byType(Scrollable)).first,
    );
    expect(page.position.maxScrollExtent, greaterThan(0));
    await tester.drag(panel, const Offset(0, -80));
    await pumpFrames(tester);
    expect(page.position.pixels, greaterThan(0));

    result.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'updated'),
    );
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    semantics.dispose();
  });

  testWidgets('live output redraws lines wider than the card in place', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(400, 500)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    final result = Completer<AgentRuntimeActionResult>();
    late ValueChanged<String> output;
    when(
      () => service.installOrUpdate(
        session,
        agentCliRuntimeDefinitions.first,
        update: true,
        current: runtimes.first,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((invocation) {
      output = invocation.namedArguments[#onOutput] as ValueChanged<String>;
      return result.future;
    });
    await pumpScreen(tester);
    await tester.tap(find.byKey(const ValueKey('agent-action-cli:claude')));
    await pumpFrames(tester);

    // Both lines are wider than the card. The status line arrives before the
    // panel lays out, the second progress frame after.
    final status = 'Resolving ${List.filled(5, 'package-name').join(', ')}';
    String bar(int percent) =>
        '[${'#' * (percent ~/ 2)}${'.' * (50 - percent ~/ 2)}] $percent%';
    output('$status\n${bar(10)}');
    await pumpFrames(tester);
    output('\r${bar(20)}');
    // Screen readers get the new text within a second.
    await tester.pump(const Duration(seconds: 1));

    final panel = find.byKey(const ValueKey('agent-output-cli:claude'));
    expect(tester.getSemantics(panel).value, '$status\n${bar(20)}');
    // The panel's top row is where the status line starts.
    final terminal = tester
        .widget<MonkeyTerminalView>(
          find.descendant(of: panel, matching: find.byType(MonkeyTerminalView)),
        )
        .terminal;
    final lines = terminal.lines;
    expect(lines[lines.length - terminal.viewHeight].getText(), status);

    result.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'updated'),
    );
    await tester.pumpAndSettle();
    semantics.dispose();
  });

  for (final returnsFailure in [false, true]) {
    testWidgets(
      'recheck ${returnsFailure ? 'returned failure' : 'exception'} shows an error dialog and restores the row',
      (tester) async {
        final acp = runtimes[2];
        final probe = Completer<AgentRuntimeInfo>();
        when(() => service.inspect(session, acp.definition))
            .thenAnswer((_) => probe.future);
        await pumpScreen(tester);
        clearInteractions(service);
        final recheck = find.byKey(const ValueKey('agent-recheck-acp:claude'));

        await tester.ensureVisible(recheck);
        await tester.pumpAndSettle();
        await tester.tap(recheck);
        await pumpFrames(tester);

        expect(
          inRow('acp:claude', find.byType(CircularProgressIndicator)),
          findsOneWidget,
        );
        expect(inRow('acp:claude', find.text('Checking…')), findsOneWidget);
        expect(refreshHandler(tester), isNull);
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('agent-action-cli:claude')),
              )
              .onPressed,
          isNull,
        );

        if (returnsFailure) {
          probe.complete(
            AgentRuntimeInfo(
              definition: acp.definition,
              status: AgentRuntimeStatus.failed,
              message: 'probe timed out',
            ),
          );
        } else {
          probe.completeError(StateError('probe timed out'));
        }
        await pumpFrames(tester);

        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('Claude Code ACP failed'), findsOneWidget);
        expect(
          find.textContaining('Could not check this agent.'),
          findsOneWidget,
        );
        if (returnsFailure) {
          expect(find.textContaining('probe timed out'), findsOneWidget);
        } else {
          expect(
            find.textContaining('Check the connection and try again.'),
            findsOneWidget,
          );
          expect(find.textContaining('probe timed out'), findsNothing);
        }

        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(
          inRow('acp:claude', find.text('Installed v1.0.0')),
          findsOneWidget,
        );
        expect(recheckHandler(tester, 'acp:claude'), isNotNull);
        expect(refreshHandler(tester), isNotNull);
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('agent-action-cli:claude')),
              )
              .onPressed,
          isNotNull,
        );
        verify(() => service.inspect(session, acp.definition)).called(1);
        verifyNever(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        );

        when(() => service.inspect(session, acp.definition)).thenAnswer(
          (_) async => AgentRuntimeInfo(
            definition: acp.definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: '1.2.0',
            executablePath: acp.executablePath,
            detectionSource: acp.detectionSource,
          ),
        );
        await tester.ensureVisible(recheck);
        await tester.pumpAndSettle();
        await tester.tap(recheck);
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(
          inRow('acp:claude', find.text('Installed v1.2.0')),
          findsOneWidget,
        );
        verify(() => service.inspect(session, acp.definition)).called(1);
      },
    );
  }

  testWidgets('Update all queues later agents and locks competing commands', (
    tester,
  ) async {
    final second = secondUpdate();
    runtimes[1] = second;
    final updates = [runtimes.first, second];
    final started = <String>[];
    final completers = <String, Completer<AgentRuntimeActionResult>>{};
    for (final runtime in updates) {
      final id = runtime.definition.id;
      completers[id] = Completer<AgentRuntimeActionResult>();
      when(() => updateRuntime(runtime)).thenAnswer((_) {
        started.add(id);
        return completers[id]!.future;
      });
    }
    when(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).thenAnswer((_) async => runtimes.toList());
    await pumpScreen(tester);
    expect(find.text('2 updates available'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await pumpFrames(tester);
    clearInteractions(service);

    expect(started, ['cli:claude']);
    expect(find.text('Updating 1 of 2'), findsOneWidget);
    final updateAll = tester.widget<FilledButton>(
      find.byKey(const ValueKey('agent-update-all')),
    );
    expect(updateAll.onPressed, isNull);
    expect(find.widgetWithText(FilledButton, 'Updating…'), findsOneWidget);
    expect(
      inRow('cli:claude', find.byType(CircularProgressIndicator)),
      findsOneWidget,
    );
    expect(inRow('cli:claude', find.text('Updating…')), findsOneWidget);
    expect(inRow('cli:copilot', find.text('Queued')), findsOneWidget);
    expect(inRow('cli:copilot', find.text('Updating…')), findsNothing);
    expect(
      inRow('cli:copilot', find.byType(CircularProgressIndicator)),
      findsNothing,
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-action-cli:claude')), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-action-cli:copilot')),
      findsNothing,
    );
    expect(refreshHandler(tester), isNull);
    expect(recheckHandler(tester, 'acp:claude'), isNull);

    await tester.tap(find.byKey(const ValueKey('agent-management-refresh')));
    await tester.drag(
      find.byKey(const ValueKey('agent-management-list')),
      const Offset(0, 320),
    );
    await pumpFrames(tester, count: 30);
    final recheck = find.byKey(const ValueKey('agent-recheck-acp:claude'));
    await tester.ensureVisible(recheck);
    await pumpFrames(tester);
    await tester.tap(recheck);
    await pumpFrames(tester);
    verifyNever(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    );
    verifyNever(() => service.inspect(session, runtimes[2].definition));
    expect(started, ['cli:claude']);

    replaceRuntime(installedFrom(updates[0]));
    completers['cli:claude']!.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'updated'),
    );
    await pumpFrames(tester);

    expect(started, ['cli:claude', 'cli:copilot']);
    expect(find.text('Updating 2 of 2'), findsOneWidget);
    expect(
      inRow('cli:claude', find.text('Update v1.0.0 → v1.1.0')),
      findsOneWidget,
    );
    expect(
      inRow('cli:claude', find.byType(CircularProgressIndicator)),
      findsNothing,
    );
    expect(
      inRow('cli:copilot', find.byType(CircularProgressIndicator)),
      findsOneWidget,
    );
    expect(find.text('Queued'), findsNothing);
    expect(refreshHandler(tester), isNull);
    expect(recheckHandler(tester, 'acp:claude'), isNull);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const ValueKey('agent-update-all')))
          .onPressed,
      isNull,
    );
    verifyNever(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    );

    replaceRuntime(installedFrom(second));
    completers['cli:copilot']!.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'updated'),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Queued'), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
    expect(inRow('cli:copilot', find.text('Installed v2.1.0')), findsOneWidget);
    expect(refreshHandler(tester), isNotNull);
    expect(recheckHandler(tester, 'acp:claude'), isNotNull);
    verify(
      () =>
          service.refreshAll(session, onDiscovered: any(named: 'onDiscovered')),
    ).called(1);
  });

  testWidgets('revoking Pro mid-queue stops the remaining bulk updates', (
    tester,
  ) async {
    final states = StreamController<MonetizationState>();
    addTearDown(states.close);
    final second = secondUpdate();
    runtimes[1] = second;
    final first = runtimes.first;
    final firstUpdate = Completer<AgentRuntimeActionResult>();
    when(() => updateRuntime(first)).thenAnswer((_) => firstUpdate.future);
    await pumpScreen(tester, states: states.stream);

    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await pumpFrames(tester);
    expect(inRow('cli:copilot', find.text('Queued')), findsOneWidget);

    access = access.copyWith(
      entitlements: const MonetizationEntitlements.free(),
    );
    firstUpdate.complete(
      const AgentRuntimeActionResult(succeeded: true, output: 'updated'),
    );
    states.add(access);
    await tester.pumpAndSettle();

    expect(find.text('Agent Management requires Pro'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    verifyNever(
      () => service.installOrUpdate(
        session,
        second.definition,
        update: any(named: 'update'),
        current: any(named: 'current'),
        onOutput: any(named: 'onOutput'),
      ),
    );
  });

  testWidgets('expanding a row exposes the full path and versions as '
      'selectable text', (tester) async {
    const path =
        '/Users/developer/.local/share/version-manager/installs/'
        'node/22.4.1/lib/node_modules/@anthropic-ai/claude-code/bin/claude';
    runtimes[0] = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions.first,
      status: AgentRuntimeStatus.updateAvailable,
      installedVersion: '1.0.0',
      latestVersion: '1.1.0',
      executablePath: path,
      detectionSource: 'npm global',
      managedByPackageManager: true,
    );
    await pumpScreen(tester);

    const displayPath =
        bool.fromEnvironment('STORE_SCREENSHOT_REDACT_IDENTITIES')
        ? 'claude'
        : path;
    final collapsedSource = find.text('npm global · $displayPath');
    expect(collapsedSource, findsOneWidget);
    expect(
      tester.widget<Text>(collapsedSource).overflow,
      TextOverflow.ellipsis,
    );
    expect(find.byType(SelectableText), findsNothing);
    final material = tester
        .element(find.byKey(const ValueKey('agent-details-cli:claude')))
        .findAncestorWidgetOfExactType<Material>();
    expect(material!.shape, isA<RoundedRectangleBorder>());
    expect(material.clipBehavior, Clip.antiAlias);

    await tester.tap(find.byKey(const ValueKey('agent-details-cli:claude')));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(collapsedSource, findsNothing);
    for (final label in [
      'Installed version',
      'Latest version',
      'Install source',
      'Executable',
    ]) {
      expect(inRow('cli:claude', find.text(label)), findsOneWidget);
    }
    for (final value in ['1.0.0', '1.1.0', 'npm global', displayPath]) {
      final selectable = inRow(
        'cli:claude',
        find.widgetWithText(SelectableText, value),
      );
      expect(selectable, findsOneWidget, reason: '$value should be selectable');
      expect(tester.widget<SelectableText>(selectable).maxLines, isNull);
    }
    expect(inRow('acp:claude', find.byType(SelectableText)), findsNothing);
    expect(
      inRow('cli:claude', find.text('Update v1.0.0 → v1.1.0')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('agent-action-cli:claude')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('agent-details-cli:claude')));
    await tester.pumpAndSettle();

    expect(collapsedSource, findsOneWidget);
    expect(inRow('cli:claude', find.byType(SelectableText)), findsNothing);
  });

  const layouts = <String, Size>{
    'phone portrait': Size(390, 844),
    'phone landscape': Size(844, 390),
    'tablet portrait': Size(820, 1180),
    'tablet landscape': Size(1180, 820),
  };
  for (final layout in layouts.entries) {
    for (final scale in const [1.0, 2.0]) {
      testWidgets('${layout.key} at ${scale}x text has no overflow and keeps '
          'Update all reachable', (tester) async {
        final size = layout.value;
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        runtimes[0] = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.first,
          status: AgentRuntimeStatus.updateAvailable,
          installedVersion: '2026.08.12345',
          latestVersion: '2026.09.67890',
          executablePath:
              '/Users/developer/.local/share/version-manager/installs/'
              'node/22.4.1/lib/node_modules/@anthropic-ai/claude-code/'
              'bin/claude',
          detectionSource: 'npm global package manager',
          managedByPackageManager: true,
        );
        runtimes[1] = AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions[1],
          status: AgentRuntimeStatus.needsRepair,
          executablePath: '/usr/local/bin/copilot',
          detectionSource: 'npm global',
          managedByPackageManager: true,
          message:
              'Required setup scripts did not run because the package '
              'was installed with --ignore-scripts.',
        );
        runtimes.insert(
          2,
          AgentRuntimeInfo(
            definition: agentCliRuntimeDefinitions[2],
            status: AgentRuntimeStatus.notInstalled,
          ),
        );

        await pumpScreen(
          tester,
          textScaler: scale == 1.0 ? null : TextScaler.linear(scale),
        );

        expect(tester.takeException(), isNull);
        final updateAll = find.byKey(const ValueKey('agent-update-all'));
        expect(updateAll, findsOneWidget);
        expect(tester.widget<FilledButton>(updateAll).onPressed, isNotNull);
        final bar = tester.getRect(updateAll);
        expect(bar.top, greaterThanOrEqualTo(0));
        expect(bar.left, greaterThanOrEqualTo(0));
        expect(bar.right, lessThanOrEqualTo(size.width));
        expect(bar.bottom, lessThanOrEqualTo(size.height));
        expect(updateAll.hitTestable(), findsOneWidget);

        final lastRow = find.byKey(const ValueKey('agent-runtime-acp:claude'));
        await tester.scrollUntilVisible(
          lastRow,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        // The center of a tall row need not be visible at large text scales.
        // Check that its actual recheck control is reachable below.
        expect(lastRow, findsOneWidget);
        expect(updateAll.hitTestable(), findsOneWidget);
        final recheck = find.byKey(const ValueKey('agent-recheck-acp:claude'));
        await tester.ensureVisible(recheck);
        await tester.pumpAndSettle();
        expect(recheck.hitTestable(), findsOneWidget);
        expect(updateAll.hitTestable(), findsOneWidget);

        final details = find.byKey(const ValueKey('agent-details-cli:claude'));
        await tester.scrollUntilVisible(
          details,
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(details);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(inRow('cli:claude', find.text('Executable')), findsOneWidget);
        expect(updateAll.hitTestable(), findsOneWidget);
        expect(
          tester.getRect(updateAll).bottom,
          lessThanOrEqualTo(size.height),
        );

        final toggle = find.byKey(const ValueKey('agent-absent-toggle-cli'));
        await tester.scrollUntilVisible(
          toggle,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(toggle.hitTestable(), findsOneWidget);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final revealed = find.byKey(const ValueKey('agent-action-cli:codex'));
        await tester.ensureVisible(revealed);
        await tester.pumpAndSettle();
        expect(revealed.hitTestable(), findsOneWidget);
      });
    }
  }

  testWidgets('Update all skips updates MonkeySSH cannot manage', (
    tester,
  ) async {
    final managed = runtimes.first;
    final unmanaged = AgentRuntimeInfo(
      definition: agentCliRuntimeDefinitions[1],
      status: AgentRuntimeStatus.updateAvailable,
      installedVersion: '2.0.0',
      latestVersion: '2.1.0',
      executablePath: '/opt/copilot/bin/copilot',
      detectionSource: 'manual install',
    );
    const unsupported = AgentRuntimeInfo(
      definition: AgentRuntimeDefinition(
        id: 'cli:unknown',
        label: 'Unknown',
        kind: AgentRuntimeKind.cli,
        executableNames: ['unknown'],
      ),
      status: AgentRuntimeStatus.updateAvailable,
      installedVersion: '0.9.0',
      latestVersion: '1.0.0',
      executablePath: '/usr/local/bin/cursor-agent',
      detectionSource: 'PATH',
    );
    final unavailable = AgentRuntimeInfo(
      definition: agentStandaloneAcpRuntimeDefinitions.first,
      status: AgentRuntimeStatus.unavailable,
      latestVersion: '1.0.0',
      message: 'Requires a supported platform.',
    );
    runtimes
      ..clear()
      ..addAll([managed, unmanaged, unsupported, unavailable]);
    when(
      () => service.installOrUpdate(
        session,
        managed.definition,
        update: true,
        current: managed,
        onOutput: any(named: 'onOutput'),
      ),
    ).thenAnswer((_) async {
      replaceRuntime(installedFrom(managed));
      return const AgentRuntimeActionResult(succeeded: true, output: 'ok');
    });
    await pumpScreen(tester);

    expect(find.byKey(const ValueKey('agent-update-all')), findsOneWidget);
    expect(find.text('3 updates available'), findsOneWidget);
    expect(find.text('2 require a manual update on the host.'), findsOneWidget);
    expect(find.text('Update 1'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent-action-cli:copilot')),
      findsNothing,
    );
    expect(
      find.byKey(ValueKey('agent-action-${unsupported.definition.id}')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('agent-action-acp:claude')), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-recheck-cli:copilot')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('agent-details-cli:copilot')));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Update this installation on the host, then re-check its version.',
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('agent-update-all')));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(inRow('cli:claude', find.text('Installed v1.1.0')), findsOneWidget);
    expect(find.text('2 updates available'), findsOneWidget);
    expect(find.text('2 require a manual update on the host.'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-update-all')), findsNothing);
    expect(
      inRow('cli:copilot', find.text('Update v2.0.0 → v2.1.0')),
      findsOneWidget,
    );
    verify(
      () => service.installOrUpdate(
        session,
        managed.definition,
        update: true,
        current: managed,
        onOutput: any(named: 'onOutput'),
      ),
    ).called(1);
    for (final excluded in [unmanaged, unsupported, unavailable]) {
      verifyNever(
        () => service.installOrUpdate(
          session,
          excluded.definition,
          update: any(named: 'update'),
          current: any(named: 'current'),
          onOutput: any(named: 'onOutput'),
        ),
      );
    }
  });

  testWidgets('failed row recheck keeps agent order instead of dropping rows', (
    tester,
  ) async {
    final cliDefs = agentCliRuntimeDefinitions.take(3).toList();
    runtimes = [
      for (final def in cliDefs)
        AgentRuntimeInfo(
          definition: def,
          status: AgentRuntimeStatus.failed,
          message: 'The host did not run the check. Try again.',
        ),
    ];
    when(() => service.inspect(session, cliDefs.first)).thenAnswer(
      (_) async => AgentRuntimeInfo(
        definition: cliDefs.first,
        status: AgentRuntimeStatus.failed,
        message: 'The host did not run the check. Try again.',
      ),
    );
    await pumpScreen(tester);

    double rowTop(String id) =>
        tester.getTopLeft(find.byKey(ValueKey('agent-runtime-$id'))).dy;

    expect(rowTop(cliDefs[0].id), lessThan(rowTop(cliDefs[1].id)));
    expect(rowTop(cliDefs[1].id), lessThan(rowTop(cliDefs[2].id)));

    await tester.tap(find.byKey(ValueKey('agent-recheck-${cliDefs.first.id}')));
    await pumpFrames(tester);

    expect(find.text('${cliDefs.first.label} failed'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('agent-absent-toggle-cli')), findsNothing);
    expect(rowTop(cliDefs[0].id), lessThan(rowTop(cliDefs[1].id)));
    expect(rowTop(cliDefs[1].id), lessThan(rowTop(cliDefs[2].id)));
  });

  testWidgets(
    'cached open keeps actions, Update all, and Refresh interactive during background refresh',
    (tester) async {
      final pending = Completer<List<AgentRuntimeInfo>>();
      when(() => service.cachedState(session))
          .thenReturn((runtimes: runtimes, usage: const {}));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pending.future);

      await pumpScreen(tester, settle: false);
      await pumpFrames(tester);

      expect(find.text('Refreshing versions…'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('agent-management-refresh')),
            )
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('agent-update-all')),
            )
            .onPressed,
        isNotNull,
      );

      pending.complete(runtimes);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'progressive discovery renders discovered rows alongside one compact checking row',
    (tester) async {
      final progress = StreamController<List<AgentRuntimeInfo>>();
      addTearDown(progress.close);
      final pending = Completer<List<AgentRuntimeInfo>>();
      when(() => service.watchDiscoveryProgress(session))
          .thenAnswer((_) => progress.stream);
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pending.future);

      await pumpScreen(tester, settle: false);
      await pumpFrames(tester);
      expect(find.byKey(const ValueKey('agent-checking-cli')), findsOneWidget);

      progress.add([
        AgentRuntimeInfo(
          definition: agentCliRuntimeDefinitions.first,
          status: AgentRuntimeStatus.installed,
          installedVersion: '1.2.3',
          executablePath: '/usr/local/bin/claude',
        ),
        for (final def in agentRuntimeDefinitions.skip(1))
          AgentRuntimeInfo(
            definition: def,
            status: AgentRuntimeStatus.checking,
          ),
      ]);
      await pumpFrames(tester);

      expect(
        inRow('cli:claude', find.text('Installed v1.2.3')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('agent-checking-cli')), findsOneWidget);
      expect(
        find.text(
          'Checking ${agentCliRuntimeDefinitions.length - 1} agent CLIs…',
        ),
        findsOneWidget,
      );

      pending.complete(runtimes);
      await tester.pumpAndSettle();
    },
  );
}
