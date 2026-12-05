// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_tool_meta.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

void registerDomainModelsAcpToolMetaTests() {
  group('acp_tool_meta', () {
    test('orders nested provider namespaces alphabetically regardless of insertion order', () {
      final meta = <String, Object?>{
        'ui': <String, Object?>{'toolName': 'ProtocolUi'},
        'terminal_info': <String, Object?>{'toolName': 'TerminalInfo'},
        'terminal_exit': <String, Object?>{'toolName': 'TerminalExit'},
        'terminal_output': <String, Object?>{'toolName': 'TerminalOutput'},
        'terminal_output_delta': <String, Object?>{'toolName': 'TerminalDelta'},
        'zVendor': <String, Object?>{
          'toolName': 'Bash',
          'parentToolCallId': 'parent-z',
          'toolResponse': <String, Object?>{'taskId': 'B'},
        },
        'aVendor': <String, Object?>{
          'toolName': 'Read',
          'parentToolCallId': 'parent-a',
          'toolResponse': <String, Object?>{'taskId': 'A'},
        },
      };

      expect(acpProviderToolMetaNamespaces(meta).map((entry) => entry.key), [
        'aVendor',
        'zVendor',
      ]);
      expect(acpMetaToolName(meta), 'Read');
      expect(acpMetaParentToolCallId(meta), 'parent-a');
      expect(acpMetaToolResponse(meta), {'taskId': 'A'});

      final view = const AcpBackgroundToolView().merge(
        AcpToolCallUpdate(
          toolCallId: 'call-1',
          isInitial: true,
          title: 'Command',
          status: AcpToolStatus.completed,
          rawInput: const {'run_in_background': true, 'command': 'sleep 30'},
          meta: meta,
        ),
      );
      expect(view.backgroundCommand?.taskId, 'A');

      // Alphabetical namespace priority also governs toolName-driven behavior
      // (e.g. aVendor's TaskStop overrides zVendor's Bash).
      final stopFirst = const AcpBackgroundToolView().merge(
        const AcpToolCallUpdate(
          toolCallId: 'call-2',
          isInitial: true,
          title: 'Stop',
          status: AcpToolStatus.completed,
          rawInput: {'task_id': 'task-9'},
          meta: <String, Object?>{
            'zVendor': <String, Object?>{'toolName': 'Bash'},
            'aVendor': <String, Object?>{'toolName': 'TaskStop'},
          },
        ),
      );
      expect(stopFirst.stoppedTaskId, 'task-9');
    });

    test('top-level keys take precedence over nested provider namespaces', () {
      final meta = <String, Object?>{
        'toolName': 'TopTool',
        'parentToolCallId': 'top-parent',
        'toolResponse': <String, Object?>{'taskId': 'top-task'},
        'aVendor': <String, Object?>{
          'toolName': 'NestedTool',
          'parentToolCallId': 'nested-parent',
          'toolResponse': <String, Object?>{'taskId': 'nested-task'},
        },
      };

      expect(acpMetaToolName(meta), 'TopTool');
      expect(acpMetaParentToolCallId(meta), 'top-parent');
      expect(acpMetaToolResponse(meta), {'taskId': 'top-task'});
    });

    test('scalar toolResponse stops lookup instead of falling through to later namespaces', () {
      final topScalar = <String, Object?>{
        'toolResponse': 'ok',
        'aVendor': <String, Object?>{
          'toolResponse': <String, Object?>{'taskId': 'nested-task'},
        },
      };
      expect(acpMetaToolResponseRaw(topScalar), 'ok');
      expect(acpMetaToolResponse(topScalar), isNull);

      final firstNamespaceScalar = <String, Object?>{
        'zVendor': <String, Object?>{
          'toolResponse': <String, Object?>{'taskId': 'z-task'},
        },
        'aVendor': <String, Object?>{'toolResponse': 42},
      };
      expect(acpMetaToolResponseRaw(firstNamespaceScalar), 42);
      expect(acpMetaToolResponse(firstNamespaceScalar), isNull);

      final nullTopLevelFallsThrough = <String, Object?>{
        'toolResponse': null,
        'zVendor': <String, Object?>{
          'toolResponse': <String, Object?>{'taskId': 'z-task'},
        },
        'aVendor': <String, Object?>{
          'tool_response': <String, Object?>{'taskId': 'a-task'},
        },
      };
      expect(acpMetaToolResponse(nullTopLevelFallsThrough), {
        'taskId': 'a-task',
      });
    });

    test('parentToolCallId and subagent detection reject booleans, blanks, and oversized IDs', () {
      final exactLimit = 'a' * acpMaxParentToolCallIdBytes;
      final oversized = 'a' * 300;
      final invalidValues = <Object?>[
        false,
        true,
        0,
        123,
        '',
        '   ',
        '\t\n ',
        'a' * (acpMaxParentToolCallIdBytes + 1),
        oversized,
        <String, Object?>{'id': 'nested'},
        const ['id'],
      ];

      for (final key in const [
        'parentToolCallId',
        'parentToolUseId',
        'parent_tool_call_id',
        'parent_tool_use_id',
      ]) {
        for (final invalid in invalidValues) {
          final topMeta = <String, Object?>{key: invalid};
          expect(
            acpMetaParentToolCallId(topMeta),
            isNull,
            reason: 'top-level $key=$invalid must be rejected',
          );
          expect(
            acpMetaIsSubagentTurn(topMeta),
            isFalse,
            reason: 'top-level $key=$invalid must not mark subagent turn',
          );

          final nestedMeta = <String, Object?>{
            'claudeCode': <String, Object?>{key: invalid},
          };
          expect(
            acpMetaParentToolCallId(nestedMeta),
            isNull,
            reason: 'nested $key=$invalid must be rejected',
          );
          expect(
            acpMetaIsSubagentTurn(nestedMeta),
            isFalse,
            reason: 'nested $key=$invalid must not mark subagent turn',
          );
        }
      }

      expect(
        acpMetaParentToolCallId(<String, Object?>{
          'parentToolCallId': exactLimit,
        }),
        exactLimit,
      );
      expect(
        acpMetaParentToolCallId(const <String, Object?>{
          'parentToolCallId': '  agent-launch  ',
        }),
        'agent-launch',
      );
      expect(
        acpMetaIsSubagentTurn(const <String, Object?>{
          'claudeCode': <String, Object?>{'parentToolUseId': 'agent-launch'},
        }),
        isTrue,
      );

      // Explicit boolean subagent: true is accepted; non-true values are not.
      for (final nonTrue in const <Object?>[false, 'true', 1, '1', null]) {
        expect(
          acpMetaIsSubagent(<String, Object?>{'subagent': nonTrue}),
          isFalse,
        );
        expect(
          acpMetaIsSubagentTurn(<String, Object?>{'subagent': nonTrue}),
          isFalse,
        );
      }
      expect(
        acpMetaIsSubagent(const <String, Object?>{
          'zVendor': <String, Object?>{'subagent': true},
        }),
        isTrue,
      );
      expect(
        acpMetaIsSubagentTurn(const <String, Object?>{
          'zVendor': <String, Object?>{'subagent': true},
        }),
        isTrue,
      );
    });

    test('timeline prompt-echo suppression ignores false, blank, and oversized parent IDs', () {
      for (final badMeta in <Map<String, Object?>>[
        const {'parentToolCallId': false},
        const {'parentToolCallId': ''},
        const {'parentToolCallId': '   '},
        {'parentToolCallId': 'a' * 300},
        const {
          'claudeCode': {'parent_tool_use_id': false},
        },
        const {'subagent': false},
      ]) {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('hello world')])
          ..apply(
            AcpContentChunkUpdate(
              kind: 'user_message_chunk',
              content: const AcpTextContent('hello world'),
              meta: badMeta,
            ),
          );
        expect(
          builder.snapshot().entries.whereType<AcpMessageEntry>(),
          hasLength(1),
          reason: 'echo with $badMeta must be suppressed',
        );
      }

      for (final subagentMeta in const <Map<String, Object?>>[
        {'subagent': true},
        {
          'claudeCode': {'parentToolUseId': 'agent-launch'},
        },
      ]) {
        final builder = AcpTimelineBuilder()
          ..appendLocalUserPrompt(const [AcpTextContent('hello world')])
          ..apply(
            AcpContentChunkUpdate(
              kind: 'user_message_chunk',
              content: const AcpTextContent('hello world'),
              meta: subagentMeta,
            ),
          );
        expect(
          builder.snapshot().entries.whereType<AcpMessageEntry>(),
          hasLength(2),
          reason: 'real subagent prompt with $subagentMeta must stay visible',
        );
      }
    });
  });
}
