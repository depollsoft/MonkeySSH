import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_runtime_info.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/agent_management_presentation.dart';
import 'package:monkeyssh/presentation/view_models/agent_management_view_model.dart';

class _Service extends Mock implements AgentManagementService {}

class _Session extends Mock implements SshSession {}

/// Registers tests from agent_management_view_model_test.dart.
void registerPresentationViewModelsAgentManagementViewModelTests() {
  group('agent_management_view_model', () {
    late _Service service;
    late _Session session;
    late AgentManagementViewModel model;
    late List<AgentRuntimeInfo> runtimes;
    late bool permitted;
    late int providerRefreshes;
    late List<List<AgentRuntimeInfo>> publishedRuntimes;
    late List<String> failures;
    late List<String> bulkFailures;
    setUp(() {
      service = _Service();
      session = _Session();
      permitted = true;
      providerRefreshes = 0;
      publishedRuntimes = [];
      failures = [];
      bulkFailures = [];
      runtimes = [
        for (final definition in agentCliRuntimeDefinitions.take(2))
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.updateAvailable,
            installedVersion: '1.0',
            latestVersion: '2.0',
            managedByPackageManager: true,
          ),
      ];
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) async => runtimes);
      when(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).thenAnswer((_) async => {});
      model = AgentManagementViewModel(
        session: () {
          expect(
            model.mounted,
            isTrue,
            reason: 'Do not read the dismissed screen',
          );
          return session;
        },
        service: () {
          expect(
            model.mounted,
            isTrue,
            reason: 'Do not read the dismissed screen',
          );
          return service;
        },
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      // refresh() initializes the data without starting the UI's periodic clock.
    });
    tearDown(() {
      if (model.mounted) model.dispose();
    });

    test('only a requested refresh forces a usage read', () async {
      model.initialize();
      await pumpEventQueue();
      verify(
        () => service.readUsage(
          session,
          any(),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).called(1);
      await model.refresh();
      await pumpEventQueue();
      verify(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: true,
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).called(1);
    });

    test('a refresh that fails outright keeps the rows on screen', () async {
      await model.refresh();
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer(
        (_) async => [
          for (final runtime in runtimes)
            AgentRuntimeInfo(
              definition: runtime.definition,
              status: AgentRuntimeStatus.failed,
              message: 'The host took too long to answer.',
            ),
        ],
      );
      await model.refresh();
      expect(model.runtimes, runtimes);
      expect(model.refreshError, 'The host took too long to answer.');
      expect(model.refreshing, isFalse);
    });

    test(
      'usage starts on discovery before version metadata completes',
      () async {
        final metadata = Completer<List<AgentRuntimeInfo>>();
        final usageStarted = Completer<void>();
        when(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        ).thenAnswer((invocation) {
          (invocation.namedArguments[#onDiscovered]
              as void Function(List<AgentRuntimeInfo>))(runtimes);
          return metadata.future;
        });
        when(
          () => service.readUsage(
            session,
            any(),
            forceRefresh: any(named: 'forceRefresh'),
            shouldContinue: any(named: 'shouldContinue'),
            onUpdate: any(named: 'onUpdate'),
          ),
        ).thenAnswer((_) async {
          usageStarted.complete();
          return {
            runtimes.first.definition.id: const AgentUsage(
              status: AgentUsageStatus.available,
            ),
          };
        });
        final refresh = model.refresh();
        await usageStarted.future;
        expect(metadata.isCompleted, isFalse);
        expect(model.refreshing, isTrue);
        metadata.complete(runtimes);
        await refresh;
        expect(
          model.usage[runtimes.first.definition.id]?.status,
          AgentUsageStatus.available,
        );
        expect(model.refreshing, isFalse);
        verify(
          () => service.readUsage(
            session,
            any(),
            forceRefresh: any(named: 'forceRefresh'),
            shouldContinue: any(named: 'shouldContinue'),
            onUpdate: any(named: 'onUpdate'),
          ),
        ).called(1);
      },
    );

    test(
      'opens on the cached probe and quotas instead of placeholders',
      () async {
        final usage = {
          runtimes.first.definition.id: const AgentUsage(
            status: AgentUsageStatus.available,
          ),
        };
        final pending = Completer<List<AgentRuntimeInfo>>();
        when(() => service.cachedState(session))
            .thenReturn((runtimes: runtimes, usage: usage));
        when(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        ).thenAnswer((_) => pending.future);

        model.initialize();

        expect(model.runtimes, runtimes);
        expect(model.runtimes, isNot(same(runtimes)));
        expect(model.usage, usage);
        pending.complete(runtimes);
        await pumpEventQueue();
      },
    );

    test('a cached probe that failed everywhere is not shown', () async {
      when(() => service.cachedState(session)).thenReturn((
        runtimes: [
          for (final runtime in runtimes)
            AgentRuntimeInfo(
              definition: runtime.definition,
              status: AgentRuntimeStatus.failed,
            ),
        ],
        usage: const {},
      ));
      final pending = Completer<List<AgentRuntimeInfo>>();
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pending.future);

      model.initialize();

      expect(
        model.runtimes.map((runtime) => runtime.status),
        everyElement(AgentRuntimeStatus.checking),
      );
      pending.complete(runtimes);
      await pumpEventQueue();
    });

    test('discovery keeps known updates until the full result replaces them', () async {
      await model.refresh();
      final unchanged = runtimes.first;
      final changed = runtimes[1];
      final metadata = Completer<List<AgentRuntimeInfo>>();
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((invocation) {
        (invocation.namedArguments[#onDiscovered]
            as void Function(List<AgentRuntimeInfo>))([
          // Registry metadata is not known yet, so discovery says "installed".
          AgentRuntimeInfo(
            definition: unchanged.definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: unchanged.installedVersion,
          ),
          AgentRuntimeInfo(
            definition: changed.definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: '2.0',
          ),
        ]);
        return metadata.future;
      });

      final refresh = model.refresh();
      await pumpEventQueue();

      expect(model.runtimes.first, same(unchanged));
      expect(model.runtimes[1].installedVersion, '2.0');
      expect(model.runtimes[1].hasUpdate, isFalse);

      final result = [
        AgentRuntimeInfo(
          definition: unchanged.definition,
          status: AgentRuntimeStatus.installed,
          installedVersion: unchanged.installedVersion,
        ),
        model.runtimes[1],
      ];
      metadata.complete(result);
      await refresh;
      // The full result is authoritative, even when it drops a known update.
      expect(model.runtimes, result);
    });

    test(
      'recheck replaces the list instead of mutating the service copy',
      () async {
        await model.refresh();
        final before = model.runtimes;
        final updated = AgentRuntimeInfo(
          definition: runtimes.first.definition,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0',
        );
        when(() => service.inspect(session, runtimes.first.definition))
            .thenAnswer((_) async => updated);

        await model.recheck(runtimes.first);

        expect(model.runtimes.first, same(updated));
        expect(model.runtimes, isNot(same(before)));
        expect(before.first, isNot(same(updated)));
      },
    );

    test('re-check releases a background update before probing', () async {
      await model.refresh();
      final runtime = runtimes.first;
      // The background helper may still be replacing the launcher.
      final midSwap = AgentRuntimeInfo(
        definition: runtime.definition,
        status: AgentRuntimeStatus.notInstalled,
      );
      when(() => service.inspect(session, runtime.definition))
          .thenAnswer((_) async => midSwap);

      await model.recheck(runtime);

      verifyInOrder([
        () => service.releaseBackgroundUpdate(session, runtime.definition),
        () => service.inspect(session, runtime.definition),
      ]);
      expect(model.runtimes.first, same(midSwap));
    });

    test('revoked access prevents probing and stale actions', () async {
      await model.refresh();
      permitted = false;
      clearInteractions(service);
      await model.refresh();
      await model.runAction(runtimes.first);
      await model.updateAll();
      verifyZeroInteractions(service);
    });

    test('disposing during discovery suppresses state publication', () async {
      final metadata = Completer<List<AgentRuntimeInfo>>();
      final started = Completer<void>();
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) {
        started.complete();
        return metadata.future;
      });
      final refresh = model.refresh();
      await started.future;
      var changes = 0;
      model
        ..addListener(() => changes++)
        ..dispose();
      metadata.complete(runtimes);
      await refresh;
      expect(changes, 0);
      verifyNever(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      );
    });

    test(
      'bulk updates continue after an action throws and clear queue state',
      () async {
        await model.refresh();
        final calls = <String>[];
        for (final runtime in runtimes) {
          when(
            () => service.installOrUpdate(
              session,
              runtime.definition,
              update: true,
              current: runtime,
              onOutput: any(named: 'onOutput'),
            ),
          ).thenAnswer((_) async {
            calls.add(runtime.definition.id);
            if (runtime == runtimes.first) throw StateError('failed command');
            return const AgentRuntimeActionResult(
              succeeded: true,
              output: 'done',
            );
          });
        }
        await model.updateAll();
        expect(calls, runtimes.map((runtime) => runtime.definition.id));
        expect(bulkFailures, [runtimes.first.definition.label]);
        expect(model.completedUpdates, 2);
        expect(model.runningActions, isEmpty);
        expect(model.queuedActions, isEmpty);
        expect(model.busy, isFalse);
      },
    );

    for (final outcome in ['success', 'failure', 'access revoked']) {
      test(
        'dismissed bulk updates preserve the queue and access checks: $outcome',
        () async {
          await model.refresh();
          publishedRuntimes.clear();
          final refreshedRuntimes = [
            for (final runtime in runtimes)
              AgentRuntimeInfo(
                definition: runtime.definition,
                status: AgentRuntimeStatus.installed,
                installedVersion: '2.0',
                managedByPackageManager: true,
              ),
          ];
          when(() => service.checkForUpdates(session, forceRefresh: true))
              .thenAnswer((_) async => refreshedRuntimes);
          final firstStarted = Completer<void>();
          final firstResult = Completer<AgentRuntimeActionResult>();
          final calls = <String>[];
          late void Function(String) output;
          for (final runtime in runtimes) {
            when(
              () => service.installOrUpdate(
                session,
                runtime.definition,
                update: true,
                current: runtime,
                onOutput: any(named: 'onOutput'),
              ),
            ).thenAnswer((invocation) {
              calls.add(runtime.definition.id);
              output =
                  invocation.namedArguments[#onOutput] as void Function(String);
              if (runtime == runtimes.first) {
                firstStarted.complete();
                return firstResult.future;
              }
              output('second update output');
              return Future.value(
                const AgentRuntimeActionResult(succeeded: true, output: 'done'),
              );
            });
          }
          final batch = model.updateAll();
          await firstStarted.future;
          var notifications = 0;
          model
            ..addListener(() => notifications++)
            ..dispose();
          output('output after dismissal');
          if (outcome == 'access revoked') permitted = false;
          if (outcome == 'failure') {
            firstResult.completeError(StateError('failed command'));
          } else {
            firstResult.complete(
              const AgentRuntimeActionResult(succeeded: true, output: 'done'),
            );
          }
          await batch;
          expect(
            calls,
            (outcome == 'access revoked' ? runtimes.take(1) : runtimes).map(
              (runtime) => runtime.definition.id,
            ),
          );
          expect(notifications, 0);
          expect(failures, isEmpty);
          expect(bulkFailures, isEmpty);
          // Dismissal stops UI probes and dialogs, not the remote commands, and
          // publishes refreshed update status when access remains valid.
          verify(
            () => service.refreshAll(
              session,
              onDiscovered: any(named: 'onDiscovered'),
            ),
          ).called(1);
          if (outcome == 'access revoked') {
            verifyNever(
              () => service.checkForUpdates(session, forceRefresh: true),
            );
            expect(publishedRuntimes, isEmpty);
          } else {
            verify(() => service.checkForUpdates(session, forceRefresh: true))
                .called(1);
            expect(publishedRuntimes, [refreshedRuntimes]);
          }
        },
      );
    }

    test('dismissed verified bulk updates publish runtimes in place without re-probing', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final providerRefreshesBefore = providerRefreshes;
      final firstStarted = Completer<void>();
      final firstResult = Completer<AgentRuntimeActionResult>();
      final verifiedFirst = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final verifiedSecond = AgentRuntimeInfo(
        definition: runtimes[1].definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          runtimes.first.definition,
          update: true,
          current: runtimes.first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) {
        firstStarted.complete();
        return firstResult.future;
      });
      when(
        () => service.installOrUpdate(
          session,
          runtimes[1].definition,
          update: true,
          current: runtimes[1],
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedSecond,
        ),
      );

      final batch = model.updateAll();
      await firstStarted.future;
      var notifications = 0;
      model
        ..addListener(() => notifications++)
        ..dispose();
      firstResult.complete(
        AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedFirst,
        ),
      );
      await batch;

      expect(notifications, 0);
      expect(publishedRuntimes, [
        [verifiedFirst, verifiedSecond],
      ]);
      expect(providerRefreshes, providerRefreshesBefore + 1);
      verifyNever(() => service.checkForUpdates(session, forceRefresh: true));
      verify(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).called(1);
    });

    test('dismissed verified single update publishes runtime in place without re-probing', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final providerRefreshesBefore = providerRefreshes;
      final runtime = runtimes.first;
      final started = Completer<void>();
      final result = Completer<AgentRuntimeActionResult>();
      final verified = AgentRuntimeInfo(
        definition: runtime.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          runtime.definition,
          update: true,
          current: runtime,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) {
        started.complete();
        return result.future;
      });

      final action = model.runAction(runtime);
      await started.future;
      var notifications = 0;
      model
        ..addListener(() => notifications++)
        ..dispose();
      result.complete(
        AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verified,
        ),
      );
      await action;

      expect(notifications, 0);
      expect(publishedRuntimes, [
        [verified, runtimes[1]],
      ]);
      expect(providerRefreshes, providerRefreshesBefore + 1);
      verifyNever(() => service.checkForUpdates(session, forceRefresh: true));
    });

    test('dismissed unverified single update probes and publishes refreshed runtimes', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final providerRefreshesBefore = providerRefreshes;
      final runtime = runtimes.first;
      final started = Completer<void>();
      final result = Completer<AgentRuntimeActionResult>();
      final refreshed = [
        AgentRuntimeInfo(
          definition: runtime.definition,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0',
          managedByPackageManager: true,
        ),
        runtimes[1],
      ];
      when(
        () => service.installOrUpdate(
          session,
          runtime.definition,
          update: true,
          current: runtime,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) {
        started.complete();
        return result.future;
      });
      when(() => service.checkForUpdates(session, forceRefresh: true))
          .thenAnswer((_) async => refreshed);

      final action = model.runAction(runtime);
      await started.future;
      var notifications = 0;
      model
        ..addListener(() => notifications++)
        ..dispose();
      result.complete(
        const AgentRuntimeActionResult(succeeded: true, output: 'done'),
      );
      await action;

      expect(notifications, 0);
      expect(publishedRuntimes, [refreshed]);
      expect(providerRefreshes, providerRefreshesBefore + 1);
      verify(() => service.checkForUpdates(session, forceRefresh: true))
          .called(1);
    });

    test(
      'disposing during post-action refresh still publishes refreshed runtimes',
      () async {
        await model.refresh();
        publishedRuntimes.clear();
        final providerRefreshesBefore = providerRefreshes;
        final runtime = runtimes.first;
        final postRefreshStarted = Completer<void>();
        final postRefresh = Completer<List<AgentRuntimeInfo>>();
        final refreshed = [
          AgentRuntimeInfo(
            definition: runtime.definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: '2.0',
            managedByPackageManager: true,
          ),
          runtimes[1],
        ];
        when(
          () => service.installOrUpdate(
            session,
            runtime.definition,
            update: true,
            current: runtime,
            onOutput: any(named: 'onOutput'),
          ),
        ).thenAnswer(
          (_) async =>
              const AgentRuntimeActionResult(succeeded: true, output: 'done'),
        );
        when(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        ).thenAnswer((_) {
          postRefreshStarted.complete();
          return postRefresh.future;
        });

        final action = model.runAction(runtime);
        await postRefreshStarted.future;
        var notifications = 0;
        model
          ..addListener(() => notifications++)
          ..dispose();
        postRefresh.complete(refreshed);
        await action;

        expect(notifications, 0);
        expect(publishedRuntimes, [refreshed]);
        expect(providerRefreshes, providerRefreshesBefore + 1);
      },
    );

    test('dismissed recheck publishes the updated runtime', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final providerRefreshesBefore = providerRefreshes;
      final runtime = runtimes.first;
      final started = Completer<void>();
      final inspectResult = Completer<AgentRuntimeInfo>();
      final updated = AgentRuntimeInfo(
        definition: runtime.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        managedByPackageManager: true,
      );
      when(() => service.inspect(session, runtime.definition)).thenAnswer((_) {
        started.complete();
        return inspectResult.future;
      });

      final recheck = model.recheck(runtime);
      await started.future;
      var notifications = 0;
      model
        ..addListener(() => notifications++)
        ..dispose();
      inspectResult.complete(updated);
      await recheck;

      expect(notifications, 0);
      expect(publishedRuntimes, [
        [updated, runtimes[1]],
      ]);
      expect(providerRefreshes, providerRefreshesBefore + 1);
    });

    test('dismissed verified update merges into newer session state instead of restoring another agent update', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final first = runtimes.first;
      final second = runtimes[1];
      final firstStarted = Completer<void>();
      final firstResult = Completer<AgentRuntimeActionResult>();
      final verifiedFirst = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final verifiedSecond = AgentRuntimeInfo(
        definition: second.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) {
        firstStarted.complete();
        return firstResult.future;
      });
      when(
        () => service.installOrUpdate(
          session,
          second.definition,
          update: true,
          current: second,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedSecond,
        ),
      );

      final firstAction = model.runAction(first);
      await firstStarted.future;
      model.dispose();

      // Reopen Agent Management and finish updating B before A finishes.
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      await reopened.refresh();
      publishedRuntimes.clear();
      await reopened.runAction(second);
      expect(publishedRuntimes.last, [first, verifiedSecond]);

      // Now A finishes in the disposed view model and must preserve B.
      firstResult.complete(
        AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedFirst,
        ),
      );
      await firstAction;

      expect(publishedRuntimes.last, [verifiedFirst, verifiedSecond]);
      expect(
        publishedRuntimes.last.any((runtime) => runtime.hasUpdate),
        isFalse,
      );
    });

    test('superseded dismissed probe does not overwrite newer session state', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final first = runtimes.first;
      final second = runtimes[1];
      final firstStarted = Completer<void>();
      final firstResult = Completer<AgentRuntimeActionResult>();
      final probeStarted = Completer<void>();
      final staleProbe = Completer<List<AgentRuntimeInfo>>();
      final verifiedFirst = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final verifiedSecond = AgentRuntimeInfo(
        definition: second.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((_) {
        firstStarted.complete();
        return firstResult.future;
      });
      when(
        () => service.installOrUpdate(
          session,
          second.definition,
          update: true,
          current: second,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedSecond,
        ),
      );
      when(() => service.checkForUpdates(session, forceRefresh: true))
          .thenAnswer((_) {
            probeStarted.complete();
            return staleProbe.future;
          });

      final firstAction = model.runAction(first);
      await firstStarted.future;
      model.dispose();
      firstResult.complete(
        const AgentRuntimeActionResult(succeeded: true, output: 'done'),
      );
      await probeStarted.future;

      // Reopened manager finishes updating B while the dismissed probe is in flight.
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) async => [verifiedFirst, second]);
      await reopened.refresh();
      await reopened.runAction(second);
      expect(publishedRuntimes.last, [verifiedFirst, verifiedSecond]);
      final countBeforeStaleProbe = publishedRuntimes.length;

      // The earlier dismissed probe returns stale B state and must be ignored.
      staleProbe.complete([verifiedFirst, second]);
      await firstAction;

      expect(publishedRuntimes, hasLength(countBeforeStaleProbe));
      expect(publishedRuntimes.last, [verifiedFirst, verifiedSecond]);
    });

    test('superseded dismissed post-action refresh does not overwrite newer session state', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final first = runtimes.first;
      final second = runtimes[1];
      final postRefreshStarted = Completer<void>();
      final staleRefresh = Completer<List<AgentRuntimeInfo>>();
      final verifiedFirst = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final verifiedSecond = AgentRuntimeInfo(
        definition: second.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async =>
            const AgentRuntimeActionResult(succeeded: true, output: 'done'),
      );
      when(
        () => service.installOrUpdate(
          session,
          second.definition,
          update: true,
          current: second,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedSecond,
        ),
      );
      var refreshCalls = 0;
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) {
        refreshCalls++;
        if (refreshCalls == 1) {
          postRefreshStarted.complete();
          return staleRefresh.future;
        }
        return Future.value([verifiedFirst, second]);
      });

      final firstAction = model.runAction(first);
      await postRefreshStarted.future;
      model.dispose();

      // Reopened manager finishes updating B before the dismissed post-action refresh ends.
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      await reopened.refresh();
      await reopened.runAction(second);
      expect(publishedRuntimes.last, [verifiedFirst, verifiedSecond]);
      final countBeforeStaleRefresh = publishedRuntimes.length;

      staleRefresh.complete([verifiedFirst, second]);
      await firstAction;

      expect(publishedRuntimes, hasLength(countBeforeStaleRefresh));
      expect(publishedRuntimes.last, [verifiedFirst, verifiedSecond]);
    });

    test('updating an agent after progressive discovery finds another agent updated preserves the discovered row', () async {
      // Seed the session snapshot with both agents needing updates.
      await model.refresh();
      model.dispose();

      final first = runtimes.first;
      final second = runtimes[1];
      final discoveredSecond = AgentRuntimeInfo(
        definition: second.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        executablePath: second.executablePath,
        managedByPackageManager: true,
      );
      final verifiedFirst = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final progressController = StreamController<List<AgentRuntimeInfo>>();
      addTearDown(progressController.close);
      final pendingRefresh = Completer<List<AgentRuntimeInfo>>();
      when(() => service.cachedState(session))
          .thenReturn((runtimes: runtimes, usage: const {}));
      when(() => service.watchDiscoveryProgress(session))
          .thenAnswer((_) => progressController.stream);
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pendingRefresh.future);
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedFirst,
        ),
      );

      publishedRuntimes.clear();
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      reopened.initialize();
      await pumpEventQueue();

      // Progressive discovery reports B is already updated before the full
      // refresh completes.
      progressController.add([
        AgentRuntimeInfo(
          definition: first.definition,
          status: AgentRuntimeStatus.checking,
        ),
        discoveredSecond,
      ]);
      await pumpEventQueue();
      expect(reopened.runtimes[1], discoveredSecond);

      // Updating A invalidates the in-flight refresh and must keep B updated.
      await reopened.runAction(first);
      expect(reopened.runtimes, [verifiedFirst, discoveredSecond]);
      expect(publishedRuntimes.last, [verifiedFirst, discoveredSecond]);
      expect(
        publishedRuntimes.last.any((runtime) => runtime.hasUpdate),
        isFalse,
      );
    });

    test('updating an agent after cachedState loads a newer row preserves the cached row', () async {
      // Earlier screen left both agents outdated in the shared session state.
      await model.refresh();
      model.dispose();

      final first = runtimes.first;
      final second = runtimes[1];
      final cachedSecond = AgentRuntimeInfo(
        definition: second.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final verifiedFirst = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final pendingRefresh = Completer<List<AgentRuntimeInfo>>();
      when(() => service.cachedState(session))
          .thenReturn((runtimes: [first, cachedSecond], usage: const {}));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pendingRefresh.future);
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: verifiedFirst,
        ),
      );

      publishedRuntimes.clear();
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      reopened.initialize();
      await pumpEventQueue();

      await reopened.runAction(first);
      expect(reopened.runtimes, [verifiedFirst, cachedSecond]);
      expect(publishedRuntimes.last, [verifiedFirst, cachedSecond]);
      expect(
        publishedRuntimes.last.any((runtime) => runtime.hasUpdate),
        isFalse,
      );
    });

    test('superseded dismissed recheck is discarded before merging over a newer update', () async {
      await model.refresh();
      publishedRuntimes.clear();
      final first = runtimes.first;
      final second = runtimes[1];
      final inspectStarted = Completer<void>();
      final staleInspect = Completer<AgentRuntimeInfo>();
      final staleV1 = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.updateAvailable,
        installedVersion: '1.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      final updatedV2 = AgentRuntimeInfo(
        definition: first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0',
        latestVersion: '2.0',
        managedByPackageManager: true,
      );
      when(() => service.inspect(session, first.definition)).thenAnswer((_) {
        inspectStarted.complete();
        return staleInspect.future;
      });
      when(
        () => service.installOrUpdate(
          session,
          first.definition,
          update: true,
          current: first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'done',
          verifiedRuntime: updatedV2,
        ),
      );

      final recheck = model.recheck(first);
      await inspectStarted.future;
      model.dispose();

      // Reopen Agent Management and update A to v2 while the old re-check is
      // still waiting on metadata.
      final reopened = AgentManagementViewModel(
        session: () => session,
        service: () => service,
        canManageAgents: () async => permitted,
        onRuntimesRefreshed: publishedRuntimes.add,
        onProvidersRefreshed: () => providerRefreshes++,
        showActionResult: (_, result) async => failures.add(result.output),
        showBulkFailures: (labels) async => bulkFailures.addAll(labels),
      );
      addTearDown(() {
        if (reopened.mounted) reopened.dispose();
      });
      await reopened.refresh();
      await reopened.runAction(first);
      expect(publishedRuntimes.last, [updatedV2, second]);
      final countBeforeStaleRecheck = publishedRuntimes.length;

      // Stale v1 re-check completes and must be discarded before merging.
      staleInspect.complete(staleV1);
      await recheck;

      expect(publishedRuntimes, hasLength(countBeforeStaleRecheck));
      expect(publishedRuntimes.last, [updatedV2, second]);
    });

    test(
      'a single update finishes without UI callbacks after dismissal',
      () async {
        await model.refresh();
        final runtime = runtimes.first;
        final started = Completer<void>();
        final result = Completer<AgentRuntimeActionResult>();
        late void Function(String) output;
        when(
          () => service.installOrUpdate(
            session,
            runtime.definition,
            update: true,
            current: runtime,
            onOutput: any(named: 'onOutput'),
          ),
        ).thenAnswer((invocation) {
          output =
              invocation.namedArguments[#onOutput] as void Function(String);
          started.complete();
          return result.future;
        });
        final action = model.runAction(runtime);
        await started.future;
        var notifications = 0;
        model
          ..addListener(() => notifications++)
          ..dispose();
        output('late output');
        result.complete(
          const AgentRuntimeActionResult(succeeded: false, output: 'failed'),
        );
        await action;
        expect(notifications, 0);
        expect(failures, isEmpty);
        expect(bulkFailures, isEmpty);
        verify(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        ).called(1);
      },
    );

    test('live output redraws in place until the action ends', () async {
      await model.refresh();
      final runtime = runtimes.first;
      final started = Completer<void>();
      final result = Completer<AgentRuntimeActionResult>();
      late void Function(String) output;
      when(
        () => service.installOrUpdate(
          session,
          runtime.definition,
          update: true,
          current: runtime,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer((invocation) {
        output = invocation.namedArguments[#onOutput] as void Function(String);
        started.complete();
        return result.future;
      });
      final action = model.runAction(runtime);
      await started.future;
      var notifications = 0;
      model.addListener(() => notifications++);
      // The frames of the spinner OpenCode's upgrade draws without a TTY.
      output('\x1b[999D\x1b[J◐  Upgrading');
      output('\x1b[999D\x1b[J◓  Upgrading.');
      expect(model.actionOutput[runtime.definition.id]?.text, '◓  Upgrading.');
      // Only the first text changes the row; the terminal view repaints the
      // frames after it.
      expect(notifications, 1);

      result.complete(
        const AgentRuntimeActionResult(succeeded: true, output: 'done'),
      );
      await action;
      expect(model.actionOutput, isEmpty);
      expect(failures, isEmpty);
      expect(model.busy, isFalse);
    });

    test('presentation keeps version fallbacks and source paths', () {
      final scheme = ColorScheme.fromSeed(seedColor: Colors.blue);
      final installed = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.installed,
        executablePath: '/opt/bin/agent',
        detectionSource: 'PATH',
      );
      expect(agentStatusPresentation(installed, scheme).label, 'Installed');
      expect(agentSourceLine(installed), 'PATH · /opt/bin/agent');
      expect(displayAgentExecutablePath('/opt/bin/agent'), '/opt/bin/agent');
      expect(agentSourceLine(runtimes.first), isNull);
      expect(
        agentStatusPresentation(runtimes.first, scheme).label,
        'Update v1.0 → v2.0',
      );
      final unknown = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.updateAvailable,
      );
      expect(agentStatusPresentation(unknown, scheme).label, 'Update v? → v?');
    });

    test('streaming usage updates clear checking state per agent', () async {
      final usageCompleter = Completer<Map<String, AgentUsage>>();
      late void Function(Map<String, AgentUsage>) onUpdate;
      late bool Function() shouldContinue;
      when(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).thenAnswer((invocation) {
        onUpdate =
            invocation.namedArguments[#onUpdate]
                as void Function(Map<String, AgentUsage>);
        shouldContinue =
            invocation.namedArguments[#shouldContinue] as bool Function();
        return usageCompleter.future;
      });

      await model.refresh();
      final firstId = runtimes.first.definition.id;
      final secondId = runtimes[1].definition.id;
      expect(model.checkingUsage, isTrue);
      expect(shouldContinue(), isTrue);
      expect(model.isCheckingUsage(firstId), isTrue);
      expect(model.isCheckingUsage(secondId), isTrue);

      onUpdate({firstId: const AgentUsage(status: AgentUsageStatus.available)});
      expect(model.usage[firstId]?.status, AgentUsageStatus.available);
      expect(model.isCheckingUsage(firstId), isFalse);
      expect(model.isCheckingUsage(secondId), isTrue);

      // Once all tracked rows have streamed in, none should flip back to
      // checking even while the outer probe future is still finishing.
      onUpdate({
        secondId: const AgentUsage(status: AgentUsageStatus.notReported),
      });
      expect(model.checkingUsage, isTrue);
      expect(model.isCheckingUsage(firstId), isFalse);
      expect(model.isCheckingUsage(secondId), isFalse);

      usageCompleter.complete({
        firstId: const AgentUsage(status: AgentUsageStatus.available),
        secondId: const AgentUsage(status: AgentUsageStatus.notReported),
      });
      await pumpEventQueue();
      expect(model.checkingUsage, isFalse);
      expect(model.isCheckingUsage(secondId), isFalse);
      expect(model.usage[secondId]?.status, AgentUsageStatus.notReported);

      model.dispose();
      expect(shouldContinue(), isFalse);
    });

    test('explicit refresh and recheck invalidate cached resolved PATH while initialize preserves it', () async {
      model.initialize();
      await pumpEventQueue();
      verifyNever(() => service.invalidateResolvedPath(session));

      await model.refresh();
      verify(() => service.invalidateResolvedPath(session)).called(1);

      final target = runtimes.first;
      when(() => service.inspect(session, target.definition))
          .thenAnswer((_) async => target);
      await model.recheck(target);
      verify(() => service.invalidateResolvedPath(session)).called(1);
    });

    test(
      'runAction applies verifiedRuntime in place without refreshAll',
      () async {
        await model.refresh();
        clearInteractions(service);
        final target = runtimes.first;
        final verified = AgentRuntimeInfo(
          definition: target.definition,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0',
          latestVersion: '2.0',
          executablePath: '/usr/local/bin/claude',
          detectionSource: 'npm global',
          managedByPackageManager: true,
        );
        when(
          () => service.installOrUpdate(
            session,
            target.definition,
            update: true,
            current: target,
            onOutput: any(named: 'onOutput'),
          ),
        ).thenAnswer(
          (_) async => AgentRuntimeActionResult(
            succeeded: true,
            output: 'updated',
            verifiedRuntime: verified,
          ),
        );

        await model.runAction(target);

        expect(model.runtimes.first, same(verified));
        expect(model.busy, isFalse);
        verifyNever(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        );
      },
    );

    test('failed recheck keeps runtime status and row order intact', () async {
      final failedRows = [
        for (final definition in agentCliRuntimeDefinitions.take(3))
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.failed,
            message: 'The host did not run the check. Try again.',
          ),
      ];
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) async => failedRows);
      await model.refresh();
      final providerRefreshesBefore = providerRefreshes;
      final beforeIds = model.runtimes.map((r) => r.definition.id).toList();
      when(() => service.inspect(session, failedRows.first.definition))
          .thenAnswer((_) async => failedRows.first);

      await model.recheck(failedRows.first);

      expect(model.runtimes.map((r) => r.definition.id), beforeIds);
      expect(model.runtimes.first.status, AgentRuntimeStatus.failed);
      expect(providerRefreshes, providerRefreshesBefore);
      expect(failures, hasLength(1));
    });

    test('cached open refreshes in the background without locking and lets user actions supersede it', () async {
      final cachedUsage = {
        runtimes.first.definition.id: const AgentUsage(
          status: AgentUsageStatus.available,
        ),
      };
      final backgroundRefresh = Completer<List<AgentRuntimeInfo>>();
      when(() => service.cachedState(session))
          .thenReturn((runtimes: runtimes, usage: cachedUsage));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => backgroundRefresh.future);

      model.initialize();
      await pumpEventQueue();

      expect(model.refreshing, isFalse);
      expect(model.backgroundRefreshing, isTrue);
      expect(model.isRefreshing, isTrue);

      final target = runtimes.first;
      final verified = AgentRuntimeInfo(
        definition: target.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.1.0',
        executablePath: target.executablePath,
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          target.definition,
          update: true,
          current: target,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'updated',
          verifiedRuntime: verified,
        ),
      );

      await model.runAction(target);
      expect(model.runtimes.first.installedVersion, '1.1.0');
      expect(model.backgroundRefreshing, isFalse);

      // Stale background refresh completing later must not clobber the action.
      backgroundRefresh.complete(runtimes);
      await pumpEventQueue();
      expect(model.runtimes.first.installedVersion, '1.1.0');
    });

    test(
      'hydrates from disk cache and applies progressive discovery updates',
      () async {
        final diskLoaded = Completer<void>();
        final progressController = StreamController<List<AgentRuntimeInfo>>();
        addTearDown(progressController.close);
        final pendingRefresh = Completer<List<AgentRuntimeInfo>>();
        var hydrated = false;
        when(() => service.cachedState(session)).thenAnswer(
          (_) => hydrated ? (runtimes: runtimes, usage: const {}) : null,
        );
        when(() => service.ensureDiskCacheLoaded()).thenAnswer((_) async {
          await diskLoaded.future;
          hydrated = true;
        });
        when(() => service.watchDiscoveryProgress(session))
            .thenAnswer((_) => progressController.stream);
        when(
          () => service.refreshAll(
            session,
            onDiscovered: any(named: 'onDiscovered'),
          ),
        ).thenAnswer((_) => pendingRefresh.future);

        model.initialize();
        expect(
          model.runtimes.every((r) => r.status == AgentRuntimeStatus.checking),
          isTrue,
        );

        diskLoaded.complete();
        await pumpEventQueue();
        expect(model.runtimes, runtimes);
        expect(model.refreshing, isFalse);
        expect(model.backgroundRefreshing, isTrue);

        final partial = [
          AgentRuntimeInfo(
            definition: runtimes.first.definition,
            status: AgentRuntimeStatus.installed,
            installedVersion: '2.0.0',
            executablePath: '/usr/local/bin/claude',
          ),
          for (final rest in runtimes.skip(1))
            AgentRuntimeInfo(
              definition: rest.definition,
              status: AgentRuntimeStatus.checking,
            ),
        ];
        progressController.add(partial);
        await pumpEventQueue();
        expect(model.runtimes.first.installedVersion, '2.0.0');
        // Unresolved checking slots preserve already-hydrated cached rows.
        expect(model.runtimes[1], runtimes[1]);

        pendingRefresh.complete(runtimes);
        await pumpEventQueue();
      },
    );

    test('merges persisted snapshot into unresolved slots when progress arrives before disk hydration', () async {
      final threeRuntimes = [
        for (final definition in agentCliRuntimeDefinitions.take(3))
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.updateAvailable,
            installedVersion: '1.0',
            latestVersion: '2.0',
            managedByPackageManager: true,
          ),
      ];
      final diskLoaded = Completer<void>();
      final progressController = StreamController<List<AgentRuntimeInfo>>();
      addTearDown(progressController.close);
      final pendingRefresh = Completer<List<AgentRuntimeInfo>>();
      var hydrated = false;
      when(() => service.cachedState(session)).thenAnswer(
        (_) => hydrated ? (runtimes: threeRuntimes, usage: const {}) : null,
      );
      when(() => service.ensureDiskCacheLoaded()).thenAnswer((_) async {
        await diskLoaded.future;
        hydrated = true;
      });
      when(() => service.watchDiscoveryProgress(session))
          .thenAnswer((_) => progressController.stream);
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) => pendingRefresh.future);

      model.initialize();
      await pumpEventQueue();
      expect(model.refreshing, isTrue);
      expect(model.backgroundRefreshing, isFalse);

      // Fast installed and absent agents stream before disk hydration completes.
      final discoveredFirst = AgentRuntimeInfo(
        definition: threeRuntimes[0].definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '2.0.0',
        executablePath: '/usr/local/bin/claude',
      );
      final discoveredSecond = AgentRuntimeInfo(
        definition: threeRuntimes[1].definition,
        status: AgentRuntimeStatus.notInstalled,
      );
      progressController.add([
        discoveredFirst,
        discoveredSecond,
        AgentRuntimeInfo(
          definition: threeRuntimes[2].definition,
          status: AgentRuntimeStatus.checking,
        ),
      ]);
      await pumpEventQueue();
      expect(model.runtimes[0], discoveredFirst);
      expect(model.runtimes[1], discoveredSecond);
      expect(model.runtimes[2].status, AgentRuntimeStatus.checking);
      expect(model.refreshing, isTrue);

      // Disk hydration fills the unresolved slot without clobbering the
      // discovered rows, and unlocks controls by switching to background refresh.
      diskLoaded.complete();
      await pumpEventQueue();
      expect(model.runtimes[0], discoveredFirst);
      expect(model.runtimes[1], discoveredSecond);
      expect(model.runtimes[2], threeRuntimes[2]);
      expect(model.refreshing, isFalse);
      expect(model.backgroundRefreshing, isTrue);

      pendingRefresh.complete(threeRuntimes);
      await pumpEventQueue();
    });

    test('re-runs usage when discovery finds a newer version at the same executable path', () async {
      final opencodeDef = agentCliRuntimeDefinitions.singleWhere(
        (d) => d.id == 'cli:opencode',
      );
      final cachedV1 = [
        AgentRuntimeInfo(
          definition: opencodeDef,
          status: AgentRuntimeStatus.installed,
          installedVersion: '1.2.0',
          executablePath: '/usr/local/bin/opencode',
        ),
      ];
      final discoveredV2 = [
        AgentRuntimeInfo(
          definition: opencodeDef,
          status: AgentRuntimeStatus.installed,
          installedVersion: '2.0.0',
          executablePath: '/usr/local/bin/opencode',
        ),
      ];
      when(() => service.cachedState(session))
          .thenReturn((runtimes: cachedV1, usage: const {}));
      final metadata = Completer<List<AgentRuntimeInfo>>();
      final readVersions = <String?>[];
      when(
        () => service.readUsage(
          session,
          any(),
          forceRefresh: any(named: 'forceRefresh'),
          shouldContinue: any(named: 'shouldContinue'),
          onUpdate: any(named: 'onUpdate'),
        ),
      ).thenAnswer((invocation) async {
        final passed =
            invocation.positionalArguments[1] as List<AgentRuntimeInfo>;
        readVersions.add(passed.single.installedVersion);
        return {
          opencodeDef.id: const AgentUsage(status: AgentUsageStatus.available),
        };
      });
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((invocation) async {
        (invocation.namedArguments[#onDiscovered]
            as void Function(List<AgentRuntimeInfo>))(discoveredV2);
        return metadata.future;
      });

      model.initialize();
      await pumpEventQueue();
      metadata.complete(discoveredV2);
      await pumpEventQueue();

      expect(readVersions, ['1.2.0', '2.0.0']);
    });

    test('resumes background discovery when runAction verifies in place while checking rows remain', () async {
      final partialCached = [
        runtimes.first,
        AgentRuntimeInfo(
          definition: runtimes[1].definition,
          status: AgentRuntimeStatus.checking,
        ),
      ];
      final firstRefresh = Completer<List<AgentRuntimeInfo>>();
      final resumedRefresh = Completer<List<AgentRuntimeInfo>>();
      var refreshCalls = 0;
      when(() => service.cachedState(session))
          .thenReturn((runtimes: partialCached, usage: const {}));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) {
        refreshCalls++;
        return refreshCalls == 1 ? firstRefresh.future : resumedRefresh.future;
      });

      model.initialize();
      await pumpEventQueue();
      expect(refreshCalls, 1);
      expect(model.backgroundRefreshing, isTrue);

      final verified = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.1.0',
        executablePath: runtimes.first.executablePath,
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          runtimes.first.definition,
          update: true,
          current: runtimes.first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'updated',
          verifiedRuntime: verified,
        ),
      );

      await model.runAction(runtimes.first);
      await pumpEventQueue();

      expect(model.runtimes.first, verified);
      expect(refreshCalls, 2);
      expect(model.busy, isFalse);
      expect(model.refreshing, isFalse);
      expect(model.backgroundRefreshing, isTrue);

      // Stale first refresh completing must be ignored.
      firstRefresh.complete(runtimes);
      await pumpEventQueue();
      expect(model.runtimes.first, verified);
      expect(model.runtimes[1].status, AgentRuntimeStatus.checking);

      // Resumed refresh resolves the remaining checking row.
      final resolved = [
        verified,
        AgentRuntimeInfo(
          definition: runtimes[1].definition,
          status: AgentRuntimeStatus.notInstalled,
        ),
      ];
      resumedRefresh.complete(resolved);
      await pumpEventQueue();

      expect(model.runtimes, resolved);
      expect(model.backgroundRefreshing, isFalse);
    });

    test('resumes background discovery when updateAll or recheck finishes with checking rows remaining', () async {
      final partialCached = [
        runtimes.first,
        AgentRuntimeInfo(
          definition: runtimes[1].definition,
          status: AgentRuntimeStatus.checking,
        ),
      ];
      final firstRefresh = Completer<List<AgentRuntimeInfo>>();
      final afterUpdateAll = Completer<List<AgentRuntimeInfo>>();
      final afterRecheck = Completer<List<AgentRuntimeInfo>>();
      var refreshCalls = 0;
      when(() => service.cachedState(session))
          .thenReturn((runtimes: partialCached, usage: const {}));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer((_) {
        refreshCalls++;
        return switch (refreshCalls) {
          1 => firstRefresh.future,
          2 => afterUpdateAll.future,
          _ => afterRecheck.future,
        };
      });

      model.initialize();
      await pumpEventQueue();
      expect(refreshCalls, 1);

      final verified = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.1.0',
        executablePath: runtimes.first.executablePath,
        managedByPackageManager: true,
      );
      when(
        () => service.installOrUpdate(
          session,
          runtimes.first.definition,
          update: true,
          current: runtimes.first,
          onOutput: any(named: 'onOutput'),
        ),
      ).thenAnswer(
        (_) async => AgentRuntimeActionResult(
          succeeded: true,
          output: 'updated',
          verifiedRuntime: verified,
        ),
      );

      await model.updateAll();
      await pumpEventQueue();
      expect(refreshCalls, 2);
      expect(model.backgroundRefreshing, isTrue);

      // Supersede the resumed refresh with recheck before it completes.
      final rechecked = AgentRuntimeInfo(
        definition: runtimes.first.definition,
        status: AgentRuntimeStatus.installed,
        installedVersion: '1.1.1',
        executablePath: runtimes.first.executablePath,
        managedByPackageManager: true,
      );
      when(() => service.inspect(session, runtimes.first.definition))
          .thenAnswer((_) async => rechecked);

      await model.recheck(verified);
      await pumpEventQueue();
      expect(refreshCalls, 3);
      expect(model.backgroundRefreshing, isTrue);
      expect(model.runtimes.first, rechecked);

      final resolved = [
        rechecked,
        AgentRuntimeInfo(
          definition: runtimes[1].definition,
          status: AgentRuntimeStatus.notInstalled,
        ),
      ];
      afterRecheck.complete(resolved);
      await pumpEventQueue();

      expect(model.runtimes, resolved);
      expect(model.backgroundRefreshing, isFalse);
    });

    test('failed refresh converts unresolved checking rows to failed while preserving known rows', () async {
      final partialCached = [
        runtimes.first,
        AgentRuntimeInfo(
          definition: runtimes[1].definition,
          status: AgentRuntimeStatus.checking,
        ),
      ];
      when(() => service.cachedState(session))
          .thenReturn((runtimes: partialCached, usage: const {}));
      when(
        () => service.refreshAll(
          session,
          onDiscovered: any(named: 'onDiscovered'),
        ),
      ).thenAnswer(
        (_) async => [
          for (final runtime in partialCached)
            AgentRuntimeInfo(
              definition: runtime.definition,
              status: AgentRuntimeStatus.failed,
              message: 'Host offline.',
            ),
        ],
      );

      model.initialize();
      await pumpEventQueue();

      expect(model.refreshError, 'Host offline.');
      expect(model.runtimes.first, runtimes.first);
      expect(model.runtimes[1].status, AgentRuntimeStatus.failed);
      expect(model.runtimes[1].message, 'Host offline.');
      expect(model.isRefreshing, isFalse);
    });
  });
}
