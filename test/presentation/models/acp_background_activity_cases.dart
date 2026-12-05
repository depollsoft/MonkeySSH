// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_session_presentation.dart';

import '../../helpers/acp_background_probe.dart';

final _started = DateTime(2026, 11, 29, 12);

AcpSessionState _session(
  AcpTimeline timeline, {
  AcpBackgroundWork? work,
  Map<String, AcpLiveTool> liveTools = const {},
}) => AcpSessionState(
  key: AcpSessionKey.of(
    hostId: 1,
    providerId: 'claude',
    bridgeId: 'bridge',
    acpSessionId: 'root',
  ),
  providerLabel: 'Claude Code',
  cwd: '/repo',
  status: AcpConnectionStatus.ready,
  createdAt: _started,
  lastActivityAt: _started,
  timeline: timeline,
  liveTools: liveTools,
  backgroundWork: work ?? AcpBackgroundWork.none,
);

AcpTimeline _timeline(List<Map<String, Object?>> updates, {DateTime? exitAt}) {
  var now = _started;
  final builder = AcpTimelineBuilder(clock: () => now);
  for (final update in updates) {
    builder.apply(AcpSessionUpdate.fromJson(update));
    now = now.add(const Duration(seconds: 1));
  }
  if (exitAt != null) {
    now = exitAt;
    builder.apply(AcpSessionUpdate.fromJson(probeBackgroundBashExit()));
  }
  return builder.snapshot();
}

const _liveCommand = AcpLiveBackgroundCommand(
  sessionId: 'root',
  title: 'sleep 20; echo done',
  description: 'Sleep 20s then print a marker',
  command: 'sleep 20; echo done',
  taskId: 'bk1',
  outputPath: probeOutputPath,
);

p.AcpToolCall _card(AcpSessionState session) =>
    mapAcpSessionTimeline(session)
        .whereType<p.AcpToolCallEntry>()
        .single
        .toolCall;

void registerAcpBackgroundActivityTests() {
  group('acp background activity', () {
    test('a live background command maps to a running card that names its '
        'output file', () {
      final timeline = _timeline(probeBackgroundBash());
      final running = _card(
        _session(
          timeline,
          work: AcpBackgroundWork(commands: const {'toolu_bg': _liveCommand}),
        ),
      );
      expect(running.status, p.AcpToolStatus.running);
      expect(running.isStreaming, isTrue);
      expect(running.completedAt, isNull);
      final presentation =
          running.presentation! as p.AcpCommandToolPresentation;
      expect(presentation.runsInBackground, isTrue);
      expect(presentation.outputPath, probeOutputPath);

      // Not confirmed live, as after a reload: the call's own status.
      final unconfirmed = _card(_session(timeline));
      expect(unconfirmed.status, p.AcpToolStatus.completed);
      expect(
        (unconfirmed.presentation! as p.AcpCommandToolPresentation)
            .runsInBackground,
        isTrue,
      );
    });

    test('a finished background command times its run to the exit', () {
      final exitAt = _started.add(const Duration(seconds: 26));
      final card = _card(
        _session(_timeline(probeBackgroundBash(), exitAt: exitAt)),
      );
      expect(card.status, p.AcpToolStatus.completed);
      expect(card.startedAt, _started);
      expect(card.completedAt, exitAt);
    });

    test('activity rows lead with the description and keep the command '
        'muted', () {
      final expires = _started.add(const Duration(minutes: 1));
      final timeline = _timeline([...probeBackgroundBash(), ...probeMonitor()]);
      final session = _session(
        timeline,
        work: AcpBackgroundWork(
          commands: const {'toolu_bg': _liveCommand},
          watches: {
            'toolu_mon': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'mt1',
              description: 'probe ticks',
              startedAt: _started,
              expiresAt: expires,
            ),
          },
        ),
        // An agent that keeps the call open must not list it twice.
        liveTools: {
          'toolu_mon': AcpLiveTool(
            sessionId: 'root',
            status: 'in_progress',
            title: 'Monitor',
          ),
        },
      );
      final items = acpOngoingActivity(
        session,
        mapAcpSessionTimeline(session),
        const [],
      );
      expect(items.map((item) => item.kind), [
        AcpActivityKind.background,
        AcpActivityKind.watch,
      ]);
      final command = items.first;
      expect(command.title, 'Sleep 20s then print a marker');
      expect(command.titleIsCommand, isFalse);
      expect(command.detail, 'Background command · sleep 20; echo done');
      expect(command.target, isA<AcpActivityEntryTarget>());
      final watch = items.last;
      expect(watch.title, 'Watching: probe ticks');
      expect(watch.detail, 'Monitor');
      expect(watch.phase, AcpActivityPhase.waiting);
      expect(watch.until, expires);
      expect(acpActivitySummary(items), '1 running · 1 watching');

      // A single passive watch or schedule names itself in the collapsed bar.
      expect(acpActivitySummary([watch]), 'Watching: probe ticks');

      final bare = acpOngoingActivity(
        _session(
          AcpTimeline(),
          work: AcpBackgroundWork(
            commands: const {
              'gone': AcpLiveBackgroundCommand(
                sessionId: 'root',
                title: 'npm run watch',
                command: 'npm run watch',
              ),
            },
          ),
        ),
        const [],
        const [],
      ).single;
      expect(bare.title, 'npm run watch');
      expect(bare.titleIsCommand, isTrue);
      expect(bare.detail, 'Background command · Running');
      expect(bare.target, isA<AcpActivityDetailsTarget>());
    });

    test('an unprompted turn streams its reply and reads as working', () {
      final timeline = _timeline([probeAgentChunk('Monitor event: tick-1')]);
      final idle = _session(timeline);
      final working = _session(
        timeline,
        work: AcpBackgroundWork(agentTurn: true),
      );
      p.AcpStreamStatus status(AcpSessionState session) =>
          mapAcpSessionTimeline(session)
              .whereType<p.AcpAssistantMessageEntry>()
              .single
              .status;
      expect(status(idle), p.AcpStreamStatus.complete);
      expect(status(working), p.AcpStreamStatus.streaming);
      expect(acpSessionActivityDisplay(idle).label, 'ready');
      expect(acpSessionActivityDisplay(working).label, 'working');
    });

    test('live monitor and scheduled wakeup update transcript cards, header '
        'status, and activity summaries', () {
      final expires = _started.add(const Duration(minutes: 2));
      final monitorTimeline = _timeline(probeMonitor());
      final watchingSession = _session(
        monitorTimeline,
        work: AcpBackgroundWork(
          watches: {
            'toolu_mon': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'mt1',
              description: 'probe ticks',
              startedAt: _started,
              expiresAt: expires,
            ),
          },
        ),
      );
      final monitorCard = _card(watchingSession);
      expect(monitorCard.status, p.AcpToolStatus.running);
      expect(monitorCard.backgroundStatusLabel, 'watching');
      expect(monitorCard.completedAt, isNull);
      expect(acpSessionActivityDisplay(watchingSession).label, 'watching');
      expect(acpSessionActivityDisplay(watchingSession).isReady, isTrue);

      final wakeupTimeline = _timeline([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'toolu_wake',
          'name': 'ScheduleWakeup',
          'title': 'ScheduleWakeup',
          'kind': 'other',
          'rawInput': {'delaySeconds': 120, 'reason': 'Check deploy'},
          'status': 'completed',
        },
      ]);
      final scheduledSession = _session(
        wakeupTimeline,
        work: AcpBackgroundWork(
          watches: {
            'toolu_wake': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'toolu_wake',
              kind: AcpBackgroundWatchKind.schedule,
              description: 'Check deploy',
              startedAt: _started,
              expiresAt: expires,
            ),
          },
        ),
      );
      final wakeupCard = _card(scheduledSession);
      expect(wakeupCard.status, p.AcpToolStatus.pending);
      expect(wakeupCard.backgroundStatusLabel, 'scheduled');
      expect(wakeupCard.completedAt, isNull);
      expect(acpSessionActivityDisplay(scheduledSession).label, 'scheduled');
      expect(acpSessionActivityDisplay(scheduledSession).isReady, isTrue);
      final scheduleItems = acpOngoingActivity(
        scheduledSession,
        mapAcpSessionTimeline(scheduledSession),
        const [],
      );
      expect(scheduleItems.single.kind, AcpActivityKind.schedule);
      expect(scheduleItems.single.phase, AcpActivityPhase.waiting);
      expect(acpActivitySummary(scheduleItems), 'Scheduled: Check deploy');
    });

    test('presents live Antigravity swarm workers with distinct summary, '
        'header status, and active tool card badge', () {
      final swarmTimeline = _timeline([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call_swarm_add',
          'name': 'swarm',
          'title': 'Run swarm',
          'kind': 'other',
          'status': 'completed',
          'rawInput': {'action': 'add', 'name': 'scout', 'brief': 'Check'},
        },
      ]);
      final singleSwarm = _session(
        swarmTimeline,
        work: AcpBackgroundWork(
          watches: {
            'call_swarm_add': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:scout',
              kind: AcpBackgroundWatchKind.swarm,
              description: 'scout',
              startedAt: _started,
            ),
          },
        ),
      );
      final card = _card(singleSwarm);
      expect(card.status, p.AcpToolStatus.running);
      expect(card.backgroundStatusLabel, 'in swarm');
      expect(card.completedAt, isNull);
      expect(acpSessionActivityDisplay(singleSwarm).label, 'swarm');
      expect(acpSessionActivityDisplay(singleSwarm).isReady, isTrue);

      final singleItems = acpOngoingActivity(
        singleSwarm,
        mapAcpSessionTimeline(singleSwarm),
        const [],
      );
      expect(singleItems.single.kind, AcpActivityKind.swarm);
      expect(singleItems.single.phase, AcpActivityPhase.waiting);
      expect(singleItems.single.title, 'Swarm: scout');
      expect(singleItems.single.detail, 'Swarm · Active');
      expect(acpActivitySummary(singleItems), 'Swarm: scout');

      final multiSwarm = _session(
        swarmTimeline,
        work: AcpBackgroundWork(
          watches: {
            'call_swarm_add': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:scout',
              kind: AcpBackgroundWatchKind.swarm,
              description: 'scout',
              startedAt: _started,
            ),
            'call_swarm_2': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:verifier',
              kind: AcpBackgroundWatchKind.swarm,
              description: 'verifier',
              startedAt: _started,
            ),
            'call_wait': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'call_wait',
              description: 'Swarm board',
              startedAt: _started,
            ),
          },
        ),
      );
      expect(acpSessionActivityDisplay(multiSwarm).label, 'swarm · 2');
      expect(acpSessionActivityDisplay(multiSwarm).isReady, isTrue);
      final multiItems = acpOngoingActivity(
        multiSwarm,
        mapAcpSessionTimeline(multiSwarm),
        const [],
      );
      expect(acpActivitySummary(multiItems), '2 swarm workers · 1 watching');

      // Grouped swarm member keys keep the originating spawn card active while
      // any member remains live, and navigate back to it when tapped.
      final member1Key = acpBackgroundWatchKey(
        'call_swarm_add',
        memberIndex: 1,
      );
      final member2Key = acpBackgroundWatchKey(
        'call_swarm_add',
        memberIndex: 2,
      );
      final groupedSwarm = _session(
        swarmTimeline,
        work: AcpBackgroundWork(
          watches: {
            member1Key: AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:review-1',
              kind: AcpBackgroundWatchKind.swarm,
              lifecycle: AcpWatchLifecycle.afterCompletion,
              memberIndex: 1,
              description: 'review-1',
              startedAt: _started,
            ),
            member2Key: AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:review-2',
              kind: AcpBackgroundWatchKind.swarm,
              lifecycle: AcpWatchLifecycle.afterCompletion,
              memberIndex: 2,
              description: 'review-2',
              startedAt: _started,
            ),
          },
        ),
      );
      final groupedCard = _card(groupedSwarm);
      expect(groupedCard.status, p.AcpToolStatus.running);
      expect(groupedCard.backgroundStatusLabel, 'in swarm');
      final groupedItems = acpOngoingActivity(
        groupedSwarm,
        mapAcpSessionTimeline(groupedSwarm),
        const [],
      );
      expect(groupedItems, hasLength(2));
      expect(groupedItems.first.target, isA<AcpActivityEntryTarget>());
      expect(groupedItems.last.target, isA<AcpActivityEntryTarget>());

      // After member 1 is killed, member 2 still keeps the spawn card active.
      final partialGroup = _session(
        swarmTimeline,
        work: AcpBackgroundWork(
          watches: {
            member2Key: AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'swarm:review-2',
              kind: AcpBackgroundWatchKind.swarm,
              lifecycle: AcpWatchLifecycle.afterCompletion,
              memberIndex: 2,
              description: 'review-2',
              startedAt: _started,
            ),
          },
        ),
      );
      final partialCard = _card(partialGroup);
      expect(partialCard.status, p.AcpToolStatus.running);
      expect(partialCard.backgroundStatusLabel, 'in swarm');

      // An unrelated call literally named `call_swarm_add#1` must not attach
      // to `call_swarm_add`.
      final unrelatedHashCall = _session(
        swarmTimeline,
        work: AcpBackgroundWork(
          watches: {
            'call_swarm_add#1': AcpLiveBackgroundWatch(
              sessionId: 'root',
              taskId: 'mon-hash',
              description: 'Unrelated',
              startedAt: _started,
            ),
          },
        ),
      );
      final unrelatedCard = _card(unrelatedHashCall);
      expect(unrelatedCard.status, p.AcpToolStatus.completed);
      expect(unrelatedCard.backgroundStatusLabel, isNull);
    });
  });
}
