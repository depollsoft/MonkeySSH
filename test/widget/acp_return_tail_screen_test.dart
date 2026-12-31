import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_unread_tracker.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';

import '../helpers/mocks.dart';
import '../helpers/recording_diagnostics_logger.dart';
import '../helpers/test_png.dart';
import '../support/fake_history_host.dart';
import '../support/fake_returning_bridge.dart';
import '../support/memory_settings_service.dart';

class _Hosts extends Fake implements HostRepository {
  @override
  Stream<HostAgentFeatures> watchAgentFeatures(int hostId) =>
      Stream.value(const HostAgentFeatures());
}

void main() {
  setUpAll(() => registerFallbackValue(Uint8List(0)));

  final key = FakeReturningBridge.keyOf();
  late FakeReturningBridge bridge;
  late AcpSessionManager manager;
  late AcpLastSeenRegistry unread;

  Future<AcpSessionLaunchResult> attach() => manager.reconnectSession(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
    cwd: '/repo',
  );

  AcpSessionState state() => manager.state.byKeyValue(key.value)!;

  Finder row(String text) => find.descendant(
    of: find.byType(AcpMessageThread),
    matching: find.text(text, findRichText: true),
  );

  /// Puts the chat on screen.
  Future<void> show(WidgetTester tester) async {
    final ssh = MockSshService();
    when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
    final preferences = MockHostCliLaunchPreferencesService();
    when(() => preferences.getPreferencesForHost(any()))
        .thenAnswer((_) async => const HostCliLaunchPreferences());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          acpSessionManagerProvider.overrideWithValue(manager),
          acpLastSeenRegistryProvider.overrideWithValue(unread),
          settingsServiceProvider.overrideWithValue(MemorySettingsService()),
          hostRepositoryProvider.overrideWithValue(_Hosts()),
          sshServiceProvider.overrideWithValue(ssh),
          hostCliLaunchPreferencesServiceProvider.overrideWithValue(
            preferences,
          ),
        ],
        child: MaterialApp(
          home: AgentChatScreen(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            connectOnMount: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Opens the chat on screen, at the end of 60 turns.
  Future<void> open(WidgetTester tester) async {
    bridge = FakeReturningBridge();
    manager = AcpSessionManager(
      connector: bridge.connector(RecordingDiagnosticsLogger()),
      recentSessions: AcpRecentSessionsService(MemorySettingsService()),
      isProUnlocked: () => true,
    );
    expect(await tester.runAsync(attach), isA<AcpSessionLaunchStarted>());
    unread = AcpLastSeenRegistry();
    await show(tester);
    expect(row('Answer 59').hitTestable(), findsOneWidget);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(manager.dispose);
    await tester.pump(const Duration(minutes: 1));
  }

  /// Has the user leave the app, which loses its connection, and return after
  /// the agent has gone on for 40 turns.
  Future<void> leave(WidgetTester tester) async {
    for (final lifecycle in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(lifecycle);
    }
    await tester.runAsync(
      () => manager.detachSession(key, reason: AcpDetachReason.connectionLost),
    );
    await tester.pump(const Duration(minutes: 30));
    bridge.addTurns(40);
    for (final lifecycle in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(lifecycle);
    }
    await tester.pumpAndSettle();
  }

  /// Comes back, and calls [onFrame] after each frame. The end of the
  /// conversation is a second on its way.
  Future<void> comeBack(WidgetTester tester, VoidCallback onFrame) async {
    bridge.tailGate = Completer();
    var started = false;
    for (var frame = 0; frame < 160; frame++) {
      await tester.runAsync(() {
        if (frame == 0) {
          unawaited(
            attach().then(
              (result) => started = result is AcpSessionLaunchStarted,
            ),
          );
        }
        if (frame == 60) bridge.tailGate!.complete();
        return Future<void>.delayed(const Duration(milliseconds: 1));
      });
      await tester.pump(const Duration(milliseconds: 16));
      onFrame();
    }
    expect(started, isTrue);
    expect(state().status, AcpConnectionStatus.ready);
  }

  testWidgets('what is on screen stays there until the new end is ready', (
    tester,
  ) async {
    await open(tester);
    final composer =
        tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
          ..addAttachment(
            AcpAttachmentCandidate.memory(
              name: 'photo.png',
              bytes: buildTestPng(4, 4),
              mimeType: 'image/png',
            ),
          );
    await tester.pump();
    await tester.enterText(
      find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(EditableText),
      ),
      'half a sentence',
    );
    await tester.pumpAndSettle();
    await leave(tester);

    final shown = <String>[];
    double? place;
    await comeBack(tester, () {
      final old = row('Answer 59').hitTestable().evaluate().length;
      final now = row('Answer 99').hitTestable().evaluate().length;
      expect(old + now, 1, reason: 'one end of the chat, after $shown');
      if (old == 1) {
        final top = tester.getTopLeft(row('Answer 59')).dy;
        expect(top, closeTo(place ??= top, 1));
      }
      final frame = old == 1 ? 'old' : 'new';
      if (shown.lastOrNull != frame) shown.add(frame);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('earlier messages'), findsNothing);
    });
    expect(shown, ['old', 'new']);
    expect(bridge.hellos.last, contains('tailBytes'));

    expect(find.text('half a sentence'), findsOneWidget);
    expect(composer.attachments.single.name, 'photo.png');
    expect(
      tester.widget<AcpComposer>(find.byType(AcpComposer)).controller,
      same(composer),
    );
    expect(manager.state.selected?.key, key);

    final rows = find
        .descendant(
          of: find.byType(AcpMessageThread),
          matching: find.byType(Scrollable),
        )
        .first;
    final position = tester.state<ScrollableState>(rows).position;
    expect(position.pixels, position.maxScrollExtent);

    // Going up brings what was left out.
    final passed = <int>{};
    for (var step = 0; step < 400 && !passed.contains(60); step++) {
      await tester.drag(rows, const Offset(0, 200));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      passed.addAll([
        for (var turn = 60; turn < 100; turn++)
          if (row('Prompt $turn').hitTestable().evaluate().isNotEmpty) turn,
      ]);
    }
    expect(passed, containsAll([for (var turn = 60; turn < 95; turn++) turn]));
    await close(tester);
  });

  testWidgets('all that came is marked as unread', (tester) async {
    await open(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await leave(tester);
    await show(tester);
    expect(row('Answer 59').hitTestable(), findsOneWidget);
    await comeBack(tester, () {});
    expect(row('Answer 99').hitTestable(), findsOneWidget);
    // The mark is at the start of what came, with earlier pages above it.
    final thread = tester.widget<AcpMessageThread>(
      find.byType(AcpMessageThread),
    );
    expect(
      thread.entries.indexWhere(
        (entry) =>
            entry is AcpUserPromptEntry &&
            entry.parts.whereType<AcpTextPart>().any(
              (part) => part.text.contains('Prompt 90'),
            ),
      ),
      thread.unreadDivider!.entryIndex,
    );
    expect(thread.unreadDivider!.earlierHistoryUnavailable, isFalse);
    await close(tester);
  });

  testWidgets('a user who had scrolled up keeps the place', (tester) async {
    await open(tester);
    await tester.drag(find.byType(AcpMessageThread), const Offset(0, 900));
    await tester.pumpAndSettle();
    final (text, top) = [
      for (var turn = 30; turn < 60; turn++)
        for (final text in FakeHistoryHost.rowsOfTurn(turn))
          if (row(text).hitTestable().evaluate().isNotEmpty)
            (text, tester.getTopLeft(row(text)).dy),
    ].first;
    expect(row('Answer 59').hitTestable(), findsNothing);

    await leave(tester);
    await comeBack(
      tester,
      () => expect(tester.getTopLeft(row(text)).dy, closeTo(top, 1)),
    );
    expect(bridge.hellos.last, isNot(contains('tailBytes')));
    expect(
      FakeReturningBridge.rows(state().timeline),
      FakeReturningBridge.turns(30, 100),
    );
    await close(tester);
  });
}
