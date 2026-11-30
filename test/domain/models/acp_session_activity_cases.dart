// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_session_activity.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';

import '../../support/fake_acp_session_manager.dart';

AcpSessionState _sessionWithChildren(
  Map<String, String> children, {
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
}) => fakeAcpSession(promptStatus: promptStatus).copyWith(
  childStates: {
    for (final MapEntry(:key, :value) in children.entries)
      key: (
        status: value,
        title: null,
        description: null,
        canCancel: false,
        stopping: false,
      ),
  },
);

/// Registers tests for acp_session_activity.dart.
void registerDomainModelsAcpSessionActivityTests() {
  group('acp_session_activity', () {
    test('a prompt in flight is active work', () {
      expect(fakeAcpSession().hasActiveWork, isFalse);
      for (final status in [
        AcpPromptStatus.sending,
        AcpPromptStatus.streaming,
        AcpPromptStatus.cancelling,
      ]) {
        expect(fakeAcpSession(promptStatus: status).hasActiveWork, isTrue);
      }
    });

    test('a self-started turn or a background command is active work', () {
      final idle = fakeAcpSession();
      expect(
        idle
            .copyWith(backgroundWork: AcpBackgroundWork(agentTurn: true))
            .hasActiveWork,
        isTrue,
      );
      expect(
        idle
            .copyWith(
              backgroundWork: AcpBackgroundWork(
                commands: const {
                  'root/call': AcpLiveBackgroundCommand(
                    sessionId: 'root',
                    title: 'Run the build',
                  ),
                },
              ),
            )
            .hasActiveWork,
        isTrue,
      );
    });

    test('a running or blocked subagent keeps an ended turn working', () {
      expect(_sessionWithChildren({'child': 'running'}).hasActiveWork, isTrue);
      expect(
        _sessionWithChildren({'child': 'requires_action'}).hasActiveWork,
        isTrue,
      );
      expect(
        _sessionWithChildren({
          'done': 'idle',
          'lost': 'unknown',
          'nested': 'running',
        }).hasActiveWork,
        isTrue,
      );
    });

    test('idle and unconfirmed subagents are not work', () {
      expect(
        _sessionWithChildren({'done': 'idle', 'lost': 'unknown'}).hasActiveWork,
        isFalse,
      );
      expect(
        acpChildActivityIsActive((
          status: '_paused',
          title: null,
          description: null,
          canCancel: false,
          stopping: false,
        )),
        false,
      );
    });
  });
}
