// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/connection_attention.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_chat_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/presentation/widgets/connection_window_status.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifact_icon.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_status_badge.dart';

import '../support/fake_acp_session_manager.dart';

TmuxWindow _win({
  int index = 3,
  String title = 'build',
  String command = 'zsh',
  bool isPinned = false,
  String? flags,
  TerminalProgress? progress,
  TerminalProgramStatus? status,
  MuxTaskStatus? task,
  int? lastActivity,
  List<WindowLinkedArtifact> artifacts = const [],
}) => TmuxWindow(
  index: index,
  id: '@3',
  name: 'shell',
  isActive: false,
  isPinned: isPinned,
  flags: flags,
  currentCommand: command,
  paneTitle: title,
  terminalProgress: progress,
  programStatus: status,
  taskStatus: task,
  lastActivityEpochSeconds: lastActivity,
  linkedArtifacts: artifacts,
);

WindowLinkedArtifact _pr({
  LinkedArtifactStatus status = LinkedArtifactStatus.open,
}) => WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://example.com/app/pull/7',
  number: 7,
  status: status,
);

const _link = WindowLinkedArtifact(
  kind: LinkedArtifactKind.link,
  url: 'https://example.com/notes',
);

const _progress = TerminalProgress(
  state: TerminalProgressState.normal,
  percentage: 40,
);

int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

const _nativeWindow = TmuxWindow(
  index: 3,
  id: '@3',
  name: 'chat',
  isActive: false,
  nativeAcpBridgeId: 'bridge',
  nativeAcpProviderId: 'copilot',
);

const _promote = TerminalPromoteEligibility.eligible(
  tool: AgentLaunchTool.codex,
  sessionId: 's',
  builtinProviderId: 'codex',
);

const _demote = TerminalDemoteEligibility.disabled(disabledReason: 'busy');

MuxWindowPresentation _shows(
  TmuxWindow window, {
  bool isActive = false,
  String? folder,
  String? recentTitle,
  String? displayTitle,
  bool showProgress = true,
}) => MuxWindowPresentation.window(
  window,
  isActive: isActive,
  folder: folder,
  fallbackTitle: recentTitle,
  displayTitle: displayTitle,
  showProgress: showProgress,
);

MuxWindowRow _row({
  MuxWindowPresentation? shows,
  ConnectionWindowEntry? connectionEntry,
  bool inBar = true,
  bool comfortable = false,
  bool arranging = false,
  bool canEditLayout = true,
  int? reorderIndex,
  int partitionPosition = 2,
  int partitionLength = 5,
  bool canMoveEarlier = true,
  bool canMoveLater = true,
  bool canPin = true,
  bool canOpenArtifacts = true,
  TerminalPromoteEligibility promote =
      const TerminalPromoteEligibility.hidden(),
  TerminalDemoteEligibility demote = const TerminalDemoteEligibility.hidden(),
  void Function(String call)? log,
}) => MuxWindowRow(
  presentation: shows ?? _shows(_win()),
  connectionEntry: connectionEntry,
  inBar: inBar,
  comfortable: comfortable,
  arranging: arranging,
  canEditLayout: canEditLayout,
  reorderIndex: reorderIndex,
  partitionPosition: partitionPosition,
  partitionLength: partitionLength,
  canMoveEarlier: canMoveEarlier,
  canMoveLater: canMoveLater,
  promoteEligibility: promote,
  demoteEligibility: demote,
  onTap: () => log?.call('tap'),
  onClose: () => log?.call('close'),
  onTogglePin: canPin ? () => log?.call('pin') : null,
  onMoveEarlier: () => log?.call('earlier'),
  onMoveLater: () => log?.call('later'),
  onPromoteToNativeChat: () => log?.call('promote'),
  onOpenLinkedArtifacts: canOpenArtifacts ? () => log?.call('artifacts') : null,
);

MuxWindowPresentation _onHost({int requests = 0}) =>
    MuxWindowPresentation.window(
      _nativeWindow,
      isActive: false,
      bridge: MonkeyMuxAcpBridgeMetadata(
        id: 'bridge',
        provider: 'copilot',
        commandHash: '',
        state: MonkeyMuxAcpProviderState.running,
        clientCount: 0,
        pendingRequestCount: requests,
        inFlightTurnCount: 1,
        lastActivity: DateTime(2026),
        startedAt: DateTime(2026),
        nextSequence: 1,
      ),
    );

ConnectionWindowEntry _entry({AttentionReason? reason, MuxTaskStatus? task}) =>
    ConnectionWindowEntry(
      index: 3,
      window: _win(task: task),
      sortKey: AttentionSortKey(index: 3, reason: reason),
    );

/// Every widget below the row with what it shows and the space it takes.
List<String> _look(WidgetTester tester) {
  final look = <String>[];
  void visit(Element element) {
    final object = element is RenderObjectElement ? element.renderObject : null;
    final size = object is RenderBox && object.hasSize ? object.size : null;
    final widget = element.widget;
    final detail = switch (widget) {
      Semantics(:final properties) =>
        properties.customSemanticsActions?.keys.map((action) => action.label),
      LinkedArtifactIcon(:final artifact) => artifact?.status,
      _ => null,
    };
    look.add(
      '${widget.toStringShallow()} $size $detail'.replaceAll(
        RegExp('#[0-9a-f]{5}'),
        '#',
      ),
    );
    element.visitChildren(visit);
  }

  tester.element(find.byType(MuxWindowRow)).visitChildren(visit);
  return look;
}

typedef _Surroundings = ({
  ThemeData theme,
  double textScale,
  TextDirection direction,
  double width,
});

final _Surroundings _plain = (
  theme: ThemeData.light(),
  textScale: 1,
  direction: TextDirection.ltr,
  width: 390,
);

/// Shows [row]. A new [instance] is built from nothing; the same one is
/// updated in place, as a list does.
Future<void> _pump(
  WidgetTester tester,
  Widget row, {
  _Surroundings? around,
  Object instance = 0,
}) async {
  final (:theme, :textScale, :direction, :width) = around ?? _plain;
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: Directionality(textDirection: direction, child: child!),
      ),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: KeyedSubtree(key: ValueKey(instance), child: row),
          ),
        ),
      ),
    ),
  );
  // Let theme, selection and text style changes finish.
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
}

/// A window that reports each time its title is worked out.
class WatchedWindow extends TmuxWindow {
  WatchedWindow(TmuxWindow window, this.onTitle)
    : super(
        index: window.index,
        id: window.id,
        name: window.name,
        isActive: window.isActive,
        currentCommand: window.currentCommand,
        lastActivityEpochSeconds: window.lastActivityEpochSeconds,
        linkedArtifacts: window.linkedArtifacts,
      );

  final void Function() onTitle;

  @override
  String? get agentSessionDisplayTitle {
    onTitle();
    return super.agentSessionDisplayTitle;
  }
}

/// Counts how many of a list's window rows, each with one [T], are built.
Future<int> countRowBuilds<T extends Widget>(
  Future<void> Function() change,
) async {
  final built = <Element>{};
  debugOnRebuildDirtyWidget = (element, _) {
    if (element.widget is T) built.add(element);
  };
  try {
    await change();
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  return built.length;
}

void registerWidgetMuxWindowRowTests() {
  group('MuxWindowRow', () {
    final arranged = _row(arranging: true, reorderIndex: 0);
    final native = _row(shows: _shows(_nativeWindow));
    final session = fakeAcpSession(title: 'Chat');
    MuxWindowRow chat({String? title, String? folder}) => _row(
      shows: MuxWindowPresentation.window(
        _nativeWindow,
        session: title == null ? session : fakeAcpSession(title: title),
        isActive: false,
        folder: folder,
      ),
    );
    // Two rows with nothing else in their menu: a window, and a chat that has
    // no window. Each call makes a new list of artifacts.
    MuxWindowRow linkedWindow(
      List<WindowLinkedArtifact> artifacts, {
      bool canOpen = true,
      void Function(String call)? log,
    }) => _row(
      shows: _shows(_win(artifacts: [...artifacts])),
      canEditLayout: false,
      canOpenArtifacts: canOpen,
      log: log,
    );
    MuxWindowRow linkedChat(
      List<WindowLinkedArtifact> artifacts, {
      bool canOpen = true,
      void Function(String call)? log,
    }) => _row(
      shows: MuxWindowPresentation.session(
        session,
        index: 3,
        isActive: false,
        linkedArtifacts: [...artifacts],
      ),
      canEditLayout: false,
      canOpenArtifacts: canOpen,
      log: log,
    );
    final linkedRows = {
      'window': linkedWindow,
      'chat without a window': linkedChat,
    };
    final cases = <String, (MuxWindowRow, MuxWindowRow)>{
      'title': (_row(), _row(shows: _shows(_win(title: 'test')))),
      'number': (_row(), _row(shows: _shows(_win(index: 4)))),
      'agent': (_row(), _row(shows: _shows(_win(command: 'claude')))),
      'selection': (_row(), _row(shows: _shows(_win(), isActive: true))),
      'pin': (_row(), _row(shows: _shows(_win(isPinned: true)))),
      'alert': (_row(), _row(shows: _shows(_win(flags: '!')))),
      'progress': (_row(), _row(shows: _shows(_win(progress: _progress)))),
      'choice to show progress': (
        _row(shows: _shows(_win(progress: _progress))),
        _row(shows: _shows(_win(progress: _progress), showProgress: false)),
      ),
      'substituted title': (
        _row(),
        _row(shows: _shows(_win(), displayTitle: 'demo')),
      ),
      'program status': (
        _row(),
        _row(
          shows: _shows(
            _win(
              status: const TerminalProgramStatus(
                state: TerminalProgramState.done,
              ),
            ),
          ),
        ),
      ),
      'task': (
        _row(shows: _shows(_win(task: MuxTaskStatus.inProgress))),
        _row(shows: _shows(_win(task: MuxTaskStatus.settled))),
      ),
      'task in the connection list': (
        _row(connectionEntry: _entry()),
        _row(connectionEntry: _entry(task: MuxTaskStatus.watching)),
      ),
      'request on the host': (
        _row(shows: _onHost()),
        _row(shows: _onHost(requests: 1)),
      ),
      // Later than now, so still recent when the tests before it have run.
      'last output': (
        _row(),
        _row(shows: _shows(_win(lastActivity: _now + 3600))),
      ),
      'recent chat title': (
        native,
        _row(shows: _shows(_nativeWindow, recentTitle: 'Fix the build')),
      ),
      'chat session': (native, chat()),
      'chat title': (chat(), chat(title: 'Another chat')),
      'folder': (chat(), chat(folder: 'app')),
      'chat to open in a terminal': (
        chat(),
        _row(
          shows: MuxWindowPresentation.window(
            _nativeWindow,
            session: session,
            isActive: false,
          ),
          canEditLayout: false,
          demote: _demote,
        ),
      ),
      'terminal to open as a chat': (
        _row(canEditLayout: false),
        _row(canEditLayout: false, promote: _promote),
      ),
      'connection status': (
        _row(connectionEntry: _entry()),
        _row(connectionEntry: _entry(reason: AttentionReason.lowQuota)),
      ),
      'connection list': (_row(), _row(connectionEntry: _entry())),
      'sheet': (_row(), _row(inBar: false)),
      'comfortable': (_row(), _row(comfortable: true)),
      'layout editing': (_row(), _row(canEditLayout: false)),
      'pinning': (
        arranged,
        _row(arranging: true, reorderIndex: 0, canPin: false),
      ),
      'arranging': (_row(), _row(arranging: true)),
      'dragging': (_row(arranging: true), arranged),
      'position': (
        arranged,
        _row(arranging: true, reorderIndex: 0, partitionPosition: 3),
      ),
      'rows beside it': (
        arranged,
        _row(arranging: true, reorderIndex: 0, partitionLength: 6),
      ),
      'moving up': (_row(), _row(canMoveEarlier: false)),
      'moving down': (_row(), _row(canMoveLater: false)),
      for (final MapEntry(key: kind, value: linked) in linkedRows.entries) ...{
        'linked artifact of a $kind': (linked([]), linked([_pr()])),
        'number of artifacts of a $kind': (
          linked([_pr()]),
          linked([_pr(), _link]),
        ),
        'state of an artifact of a $kind': (
          linked([_pr()]),
          linked([_pr(status: LinkedArtifactStatus.merged)]),
        ),
        'way to open the artifacts of a $kind': (
          linked([_pr()], canOpen: false),
          linked([_pr()]),
        ),
      },
    };
    for (final MapEntry(key: name, value: (before, after)) in cases.entries) {
      testWidgets('shows a new $name', (tester) async {
        await _pump(tester, before);
        final old = _look(tester);
        await _pump(tester, after);
        final updated = _look(tester);
        await _pump(tester, after, instance: 1);
        expect(updated, _look(tester));
        expect(updated, isNot(old));
      });
    }

    final surroundings = <String, _Surroundings>{
      'theme': (
        theme: ThemeData.dark(),
        textScale: 1,
        direction: TextDirection.ltr,
        width: 390,
      ),
      'text size': (
        theme: _plain.theme,
        textScale: 1.6,
        direction: TextDirection.ltr,
        width: 390,
      ),
      'reading direction': (
        theme: _plain.theme,
        textScale: 1,
        direction: TextDirection.rtl,
        width: 390,
      ),
      'width': (
        theme: _plain.theme,
        textScale: 1,
        direction: TextDirection.ltr,
        width: 240,
      ),
    };
    for (final MapEntry(key: name, value: around) in surroundings.entries) {
      testWidgets('follows a new $name', (tester) async {
        // The very same row, so only what surrounds it can change its look.
        final row = _row(shows: _shows(_win(isPinned: true)));
        await _pump(tester, row);
        final old = _look(tester);
        await _pump(tester, row, around: around);
        final updated = _look(tester);
        await _pump(tester, row, around: around, instance: 1);
        expect(updated, _look(tester));
        expect(updated, isNot(old));
      });
    }

    testWidgets('is built only when something it shows changes', (
      tester,
    ) async {
      Future<int> rebuilds(MuxWindowRow row) =>
          countRowBuilds<ListTile>(() => _pump(tester, row));

      await _pump(tester, _row());
      // An equal window from a new snapshot, with new callbacks.
      expect(await rebuilds(_row(shows: _shows(_win()), log: (_) {})), 0);
      expect(await rebuilds(_row(shows: _shows(_win(title: 'x')))), 1);
    });

    for (final MapEntry(key: kind, value: linked) in linkedRows.entries) {
      testWidgets('a $kind is built again only for other artifacts', (
        tester,
      ) async {
        Future<int> rebuilds(MuxWindowRow row) =>
            countRowBuilds<ListTile>(() => _pump(tester, row));

        await _pump(tester, linked([]));
        expect(find.byType(LinkedArtifactIcon), findsNothing);
        expect(await rebuilds(linked([_pr()])), 1);
        expect(find.byType(LinkedArtifactIcon), findsOneWidget);
        // An equal artifact in a new list, with new callbacks.
        expect(await rebuilds(linked([_pr()], log: (_) {})), 0);
        expect(await rebuilds(linked([_pr(), _link])), 1);
        expect(await rebuilds(linked([_pr(), _link])), 0);
      });

      testWidgets('a $kind has a menu while it has artifacts to open', (
        tester,
      ) async {
        final calls = <String>[];
        Future<void> openMenu(MuxWindowRow row) async {
          await _pump(tester, row);
          await tester.longPress(find.byType(ListTile));
          await tester.pumpAndSettle();
        }

        await openMenu(linked([]));
        expect(find.textContaining('Linked artifacts'), findsNothing);
        await openMenu(linked([_pr(), _link], log: calls.add));
        await tester.tap(find.text('Linked artifacts (2)'));
        await tester.pumpAndSettle();
        expect(calls, ['artifacts']);
        await openMenu(linked([_pr()], canOpen: false));
        expect(find.textContaining('Linked artifacts'), findsNothing);
      });
    }

    testWidgets('calls the newest callbacks without being built again', (
      tester,
    ) async {
      final calls = <String>[];
      MuxWindowRow row(void Function(String call) log) => _row(
        shows: _shows(_win(artifacts: [_pr()])),
        promote: _promote,
        log: log,
      );
      await _pump(tester, row((call) => calls.add('old $call')));
      expect(
        await countRowBuilds<ListTile>(() => _pump(tester, row(calls.add))),
        0,
      );

      await tester.tap(find.text('build'));
      await tester.tap(find.byIcon(Icons.close));
      final semantics = tester.widget<Semantics>(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.customSemanticsActions != null,
        ),
      );
      for (final action
          in semantics.properties.customSemanticsActions!.values) {
        action();
      }
      Focus.of(tester.element(find.text('build'))).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.longPress(find.text('build'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open in Native Chat'));
      await tester.pumpAndSettle();
      expect(calls, [
        'tap',
        'close',
        'artifacts',
        'pin',
        'earlier',
        'later',
        'earlier',
        'later',
        'promote',
      ]);
    });

    testWidgets('keeps its status timer while its list is rebuilt', (
      tester,
    ) async {
      final window = _win(command: 'claude', lastActivity: _now - 5);
      await _pump(tester, _row(shows: _shows(window)));
      expect(
        await countRowBuilds<ListTile>(
          () => _pump(tester, _row(shows: _shows(window.copyWith()))),
        ),
        0,
      );
      // It turns idle 16 s after its last output, with no word from the host.
      final refreshed = await countRowBuilds<TmuxWindowStatusBadge>(
        () => tester.pump(const Duration(seconds: 12)),
      );
      expect(refreshed, 1);
    });
  });
}
