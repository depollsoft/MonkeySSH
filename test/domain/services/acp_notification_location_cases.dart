// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';

void registerAcpNotificationLocationTests() {
  group('acp_notification_location', () {
    group('ACP navigation locations', () {
      test(
        'agent chat location routes to terminal with only opaque identifiers',
        () {
          final location = buildAgentChatLocation(
            hostId: 7,
            providerId: 'builtin:copilot-cli',
            bridgeId: 'bridge-9',
            acpSessionId: 'session-42',
          );
          final uri = Uri.parse(location);

          expect(uri.path, '/terminal/7');
          expect(
            uri.queryParameters[acpAgentChatProviderQueryKey],
            'builtin:copilot-cli',
          );
          expect(uri.queryParameters[acpAgentChatBridgeQueryKey], 'bridge-9');
          expect(
            uri.queryParameters[acpAgentChatSessionQueryKey],
            'session-42',
          );
          expect(uri.queryParameters.containsKey('connectionId'), isFalse);
          expect(uri.queryParameters.containsKey('tmuxSession'), isFalse);
          // No cwd/title/command/path leakage.
          expect(location.contains('cwd'), isFalse);
          expect(location.contains('/home/'), isFalse);
        },
      );

      test('agent chat location preserves connection and MonkeyMux window', () {
        final location = buildAgentChatLocation(
          hostId: 7,
          providerId: 'builtin:copilot-cli',
          bridgeId: 'bridge-9',
          acpSessionId: 'session-42',
          connectionId: 12,
          tmuxSessionName: 'work',
          tmuxWindowIndex: 3,
          tmuxWindowId: '@4',
        );
        final uri = Uri.parse(location);

        expect(uri.path, '/terminal/7');
        expect(uri.queryParameters, {
          'connectionId': '12',
          'tmuxSession': 'work',
          'tmuxWindow': '3',
          'tmuxWindowId': '@4',
          acpAgentChatProviderQueryKey: 'builtin:copilot-cli',
          acpAgentChatBridgeQueryKey: 'bridge-9',
          acpAgentChatSessionQueryKey: 'session-42',
        });
      });

      test('fallback location returns to active connections', () {
        final location = buildAcpSessionFallbackLocation();
        final uri = Uri.parse(location);

        expect(uri.path, '/');
        expect(uri.queryParameters['tab'], 'connections');
        expect(location.startsWith('/home'), isFalse);
      });

      test('notification tap deep-links to the native terminal', () {
        const payload = AcpNotificationPayload(
          kind: AcpNotificationKind.permission,
          hostId: 3,
          providerId: 'builtin:opencode',
          bridgeId: 'bridge-2',
          acpSessionId: 'session-2',
        );

        final location = buildAcpNotificationLocation(payload);
        final uri = Uri.parse(location);

        expect(uri.path, '/terminal/3');
        expect(uri.queryParameters[acpAgentChatSessionQueryKey], 'session-2');
        expect(uri.queryParameters.containsKey('tmuxSession'), isFalse);
        expect(location.startsWith('/home'), isFalse);
      });

      test('notification tap preserves MonkeyMux session and window id', () {
        const payload = AcpNotificationPayload(
          kind: AcpNotificationKind.permission,
          hostId: 3,
          providerId: 'builtin:copilot-cli',
          bridgeId: 'bridge-2',
          acpSessionId: 'session-2',
          tmuxSessionName: 'work',
          tmuxWindowId: '@4',
        );

        final location = buildAcpNotificationLocation(payload);
        final uri = Uri.parse(location);

        expect(uri.path, '/terminal/3');
        expect(uri.queryParameters['tmuxSession'], 'work');
        expect(uri.queryParameters['tmuxWindow'], '0');
        expect(uri.queryParameters['tmuxWindowId'], '@4');
        expect(uri.queryParameters[acpAgentChatBridgeQueryKey], 'bridge-2');
        expect(uri.queryParameters[acpAgentChatSessionQueryKey], 'session-2');
      });
    });
  });
}
