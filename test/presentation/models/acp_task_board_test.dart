import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_task_board.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_session_presentation.dart';

AcpSessionState _session({
  AcpTimeline timeline = const AcpTimeline.empty(),
  List<AcpPlanEntry> plan = const <AcpPlanEntry>[],
  bool attached = true,
  AcpConnectionStatus status = AcpConnectionStatus.ready,
  AcpPromptStatus promptStatus = AcpPromptStatus.streaming,
  Map<String, AcpChildActivity> childStates = const {},
}) => AcpSessionState(
  key: AcpSessionKey.of(
    hostId: 1,
    providerId: 'claude',
    bridgeId: 'b1',
    acpSessionId: 's1',
  ),
  providerLabel: 'Claude Code',
  cwd: '/workspace',
  status: status,
  attached: attached,
  promptStatus: promptStatus,
  timeline: timeline,
  plan: plan,
  childStates: childStates,
  createdAt: DateTime(2026),
  lastActivityAt: DateTime(2026),
);

void main() {
  group('acpTaskBoard', () {
    test('projects v1 session plan including skipped/cancelled statuses', () {
      final session = _session(
        plan: const [
          AcpPlanEntry(
            content: 'Inspect schema',
            priority: AcpPlanPriority.medium,
            status: AcpPlanStatus.completed,
          ),
          AcpPlanEntry(
            content: 'Legacy cleanup',
            priority: AcpPlanPriority.low,
            status: AcpPlanStatus('cancelled'),
          ),
          AcpPlanEntry(
            content: 'Run migration tests',
            priority: AcpPlanPriority.high,
            status: AcpPlanStatus.inProgress,
          ),
          AcpPlanEntry(
            content: 'Open PR',
            priority: AcpPlanPriority.medium,
            status: AcpPlanStatus.pending,
          ),
        ],
      );
      final entries = mapAcpSessionTimeline(session);
      final board = acpTaskBoard(session, entries);

      expect(board.isNotEmpty, isTrue);
      expect(board.hasUnfinished, isTrue);
      expect(board.counter, (done: 2, total: 4));
      expect(board.counterLabel, '2/4');
      expect(board.current?.activeItem?.title, 'Run migration tests');
      expect(board.current?.plan.items[1].status, p.AcpPlanItemStatus.skipped);
      expect(acpCurrentPlanProgress(session), (completed: 2, total: 4));
    });

    test('orders multiple v2 plans by updateSequence and honors plan_removed', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'p1',
              'type': 'items',
              'entries': [
                {
                  'content': 'Step A',
                  'status': 'pending',
                  'priority': 'medium',
                },
              ],
            },
          }),
        )
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'p2',
              'type': 'items',
              'entries': [
                {
                  'content': 'Step B',
                  'status': 'in_progress',
                  'priority': 'high',
                },
              ],
            },
          }),
        )
        // Updating p1 in place keeps its earlier timeline order, but bumps its
        // updateSequence so p1 becomes the current plan.
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'p1',
              'type': 'items',
              'entries': [
                {
                  'content': 'Step A',
                  'status': 'in_progress',
                  'priority': 'high',
                },
                {
                  'content': 'Step A2',
                  'status': 'pending',
                  'priority': 'medium',
                },
              ],
            },
          }),
        );

      final session = _session(timeline: builder.snapshot());
      final entries = mapAcpSessionTimeline(session);
      final board = acpTaskBoard(session, entries);

      expect(board.current?.activeItem?.title, 'Step A');
      expect(board.counterLabel, '0/2');
      expect(board.unfinishedRootChecklistCount, 2);
      expect(board.others, hasLength(1));
      expect(board.others.single.activeItem?.title, 'Step B');
      expect(acpCurrentPlanProgress(session), (completed: 0, total: 2));

      // Removing p1 falls back to p2.
      builder.apply(
        AcpActivityUpdate(const {
          'sessionUpdate': 'plan_removed',
          'planId': 'p1',
        }),
      );
      final afterRemove = _session(timeline: builder.snapshot());
      final nextBoard = acpTaskBoard(
        afterRemove,
        mapAcpSessionTimeline(afterRemove),
      );
      expect(nextBoard.current?.activeItem?.title, 'Step B');
      expect(nextBoard.others, isEmpty);
      expect(acpCurrentPlanProgress(afterRemove), (completed: 0, total: 1));
    });

    test('projects markdown and file plan documents', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'file-plan',
              'type': 'file',
              'uri': 'file:///workspace/docs/rollout-plan.md',
            },
          }),
        );
      final session = _session(timeline: builder.snapshot());
      final board = acpTaskBoard(session, mapAcpSessionTimeline(session));

      expect(board.hasCurrentDocument, isTrue);
      expect(board.hasUnfinished, isFalse);
      expect(board.counter, isNull);
      expect(board.current?.documentLabel, 'rollout-plan.md');
    });

    test('maps child subagent plans by childSessionId', () {
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'worker-1',
            'title': 'Migration worker',
            'state': {'state': 'running'},
          }),
        )
        ..apply(
          const AcpPlanUpdate(
            entries: [
              AcpPlanEntry(
                content: 'Analyze tables',
                priority: AcpPlanPriority.medium,
                status: AcpPlanStatus.completed,
              ),
              AcpPlanEntry(
                content: 'Write SQL',
                priority: AcpPlanPriority.high,
                status: AcpPlanStatus.inProgress,
              ),
            ],
          ),
          childSessionId: 'worker-1',
        );

      final session = _session(
        timeline: builder.snapshot(),
        childStates: const {
          'worker-1': (
            status: 'running',
            title: 'Migration worker',
            description: 'database',
            canCancel: true,
            stopping: false,
          ),
        },
      );
      final board = acpTaskBoard(session, mapAcpSessionTimeline(session));

      expect(board.current, isNull);
      expect(board.childPlans['worker-1']?.ownerLabel, 'Migration worker');
      expect(board.childProgressBySessionId['worker-1'], (done: 1, total: 2));
    });

    test('retains plans when session is disconnected for Tasks inspection', () {
      final session = _session(
        attached: false,
        status: AcpConnectionStatus.detached,
        promptStatus: AcpPromptStatus.idle,
        plan: const [
          AcpPlanEntry(
            content: 'Finished step',
            priority: AcpPlanPriority.medium,
            status: AcpPlanStatus.completed,
          ),
        ],
      );
      final entries = mapAcpSessionTimeline(session);
      final board = acpTaskBoard(session, entries);

      expect(board.isCurrentAllDone, isTrue);
      expect(board.counterLabel, '1/1');
    });

    test('prefers newer v2 plan_update over older v1 plan in both task board and progress', () {
      const legacyEntries = [
        AcpPlanEntry(
          content: 'Old v1 step',
          priority: AcpPlanPriority.medium,
          status: AcpPlanStatus.inProgress,
        ),
      ];
      final builder = AcpTimelineBuilder()
        ..apply(const AcpPlanUpdate(entries: legacyEntries))
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'v2-newer',
              'type': 'items',
              'entries': [
                {'content': 'New v2 step 1', 'status': 'completed'},
                {'content': 'New v2 step 2', 'status': 'in_progress'},
                {'content': 'New v2 step 3', 'status': 'pending'},
              ],
            },
          }),
        );

      final session = _session(
        plan: legacyEntries,
        timeline: builder.snapshot(),
      );
      final board = acpTaskBoard(session, mapAcpSessionTimeline(session));

      expect(board.current?.id, isNot('plan'));
      expect(board.current?.activeItem?.title, 'New v2 step 2');
      expect(board.counterLabel, '1/3');
      expect(acpCurrentPlanProgress(session), (completed: 1, total: 3));

      // A subsequent notice must not advance legacyPlanUpdateSequence and
      // promote the older v1 plan back over the newer v2 plan.
      builder.apply(const AcpNoticeUpdate(title: 'Rate limit notice'));
      final afterNotice = _session(
        plan: legacyEntries,
        timeline: builder.snapshot(),
      );
      final boardAfterNotice = acpTaskBoard(
        afterNotice,
        mapAcpSessionTimeline(afterNotice),
      );
      expect(boardAfterNotice.current?.id, isNot('plan'));
      expect(boardAfterNotice.current?.activeItem?.title, 'New v2 step 2');
      expect(acpCurrentPlanProgress(afterNotice), (completed: 1, total: 3));
    });

    test('prefers newer v1 plan over older v2 plan_update in both task board and progress', () {
      const legacyEntries = [
        AcpPlanEntry(
          content: 'Newer v1 step 1',
          priority: AcpPlanPriority.medium,
          status: AcpPlanStatus.completed,
        ),
        AcpPlanEntry(
          content: 'Newer v1 step 2',
          priority: AcpPlanPriority.high,
          status: AcpPlanStatus.inProgress,
        ),
      ];
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpActivityUpdate(const {
            'sessionUpdate': 'plan_update',
            'plan': {
              'planId': 'v2-older',
              'type': 'items',
              'entries': [
                {'content': 'Old v2 step', 'status': 'pending'},
              ],
            },
          }),
        )
        ..apply(const AcpPlanUpdate(entries: legacyEntries));

      final session = _session(
        plan: legacyEntries,
        timeline: builder.snapshot(),
      );
      final board = acpTaskBoard(session, mapAcpSessionTimeline(session));

      expect(board.current?.id, 'plan');
      expect(board.counterLabel, '1/2');
      expect(acpCurrentPlanProgress(session), (completed: 1, total: 2));
    });
  });

  group('resolveAcpOngoingActivitySummary precedence', () {
    const decision = AcpOngoingItem(
      AcpActivityKind.decision,
      AcpActivityPhase.needsInput,
      'Approve shell command',
      'Permission',
      AcpActivityRequestTarget('req-1'),
    );
    const runningTool = AcpOngoingItem(
      AcpActivityKind.tool,
      AcpActivityPhase.running,
      'flutter test',
      'Tool · Running',
      AcpActivityEntryTarget(0, 'tool-1'),
    );
    const watchItem = AcpOngoingItem(
      AcpActivityKind.watch,
      AcpActivityPhase.waiting,
      'Watching: CI checks',
      'Monitor · Until stopped',
      AcpActivityEntryTarget(1, 'tool-2'),
    );

    final unfinishedBoard = AcpTaskBoard(
      current: AcpTaskList(
        id: 'plan',
        plan: p.AcpPlan(
          items: const [
            p.AcpPlanItem(
              title: 'Done step',
              status: p.AcpPlanItemStatus.completed,
            ),
            p.AcpPlanItem(
              title: 'Run migration tests',
              status: p.AcpPlanItemStatus.inProgress,
            ),
            p.AcpPlanItem(title: 'Open PR'),
          ],
        ),
        target: const AcpActivityEntryTarget(2, 'plan'),
        updateSequence: 2,
      ),
    );

    final allDoneBoard = AcpTaskBoard(
      current: AcpTaskList(
        id: 'plan',
        plan: p.AcpPlan(
          items: const [
            p.AcpPlanItem(
              title: 'Step 1',
              status: p.AcpPlanItemStatus.completed,
            ),
            p.AcpPlanItem(title: 'Step 2', status: p.AcpPlanItemStatus.skipped),
          ],
        ),
        target: const AcpActivityEntryTarget(2, 'plan'),
        updateSequence: 2,
      ),
    );

    final docBoard = AcpTaskBoard(
      current: AcpTaskList(
        id: 'plan-doc',
        plan: p.AcpPlan(path: '/repo/design.md'),
        target: const AcpActivityEntryTarget(2, 'plan-doc'),
        updateSequence: 2,
      ),
    );

    test('needs input takes priority and omits task counter', () {
      final summary = resolveAcpOngoingActivitySummary(
        items: const [decision, runningTool],
        agents: const [],
        board: unfinishedBoard,
      );
      expect(summary?.needsInput, isTrue);
      expect(summary?.counter, isNull);
      expect(summary?.icon, Icons.pending_actions_outlined);
      expect(summary?.plainText, '1 needs input · 1 running');
    });

    test('live work appends mono task counter when plan is unfinished', () {
      final summary = resolveAcpOngoingActivitySummary(
        items: const [runningTool],
        agents: const [],
        board: unfinishedBoard,
      );
      expect(summary?.needsInput, isFalse);
      expect(summary?.muted, isFalse);
      expect(summary?.counter, '1/3');
      expect(summary?.counterLeads, isFalse);
      expect(summary?.plainText, '1 running · 1/3');
    });

    test(
      'unfinished checklist alone during active turn leads with counter',
      () {
        final summary = resolveAcpOngoingActivitySummary(
          items: const [],
          agents: const [],
          board: unfinishedBoard,
        );
        expect(summary?.icon, Icons.checklist_rounded);
        expect(summary?.counter, '1/3');
        expect(summary?.counterLeads, isTrue);
        expect(summary?.muted, isFalse);
        expect(summary?.plainText, '1/3 Run migration tests');
      },
    );

    test('all-done checklist during active turn is muted', () {
      final summary = resolveAcpOngoingActivitySummary(
        items: const [],
        agents: const [],
        board: allDoneBoard,
      );
      expect(summary?.icon, Icons.task_alt);
      expect(summary?.counter, '2/2');
      expect(summary?.muted, isTrue);
      expect(summary?.plainText, '2/2 done');
    });

    test('document plan during active turn is muted with basename', () {
      final summary = resolveAcpOngoingActivitySummary(
        items: const [],
        agents: const [],
        board: docBoard,
      );
      expect(summary?.icon, Icons.description_outlined);
      expect(summary?.muted, isTrue);
      expect(summary?.plainText, 'design.md');
    });

    test('idle turn with only plans hides trigger', () {
      expect(
        resolveAcpOngoingActivitySummary(
          items: const [],
          agents: const [],
          board: unfinishedBoard,
          turnActive: false,
        ),
        isNull,
      );
      expect(
        resolveAcpOngoingActivitySummary(
          items: const [],
          agents: const [],
          board: allDoneBoard,
          turnActive: false,
        ),
        isNull,
      );
    });

    test(
      'idle turn with active watch still shows watch and unfinished counter',
      () {
        final summary = resolveAcpOngoingActivitySummary(
          items: const [watchItem],
          agents: const [],
          board: unfinishedBoard,
          turnActive: false,
        );
        expect(summary?.plainText, 'Watching: CI checks · 1/3');
      },
    );
  });
}
