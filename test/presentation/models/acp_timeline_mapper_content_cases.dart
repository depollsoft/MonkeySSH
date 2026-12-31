import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';

List<p.AcpTimelineEntry> _map(
  List<AcpTimelineEntry> entries, {
  AcpPendingHandoffContext? pendingHandoff,
}) {
  final now = DateTime(2026);
  return mapAcpSessionTimeline(
    AcpSessionState(
      key: AcpSessionKey.of(
        hostId: 1,
        providerId: 'copilot',
        bridgeId: 'bridge',
        acpSessionId: 'session',
      ),
      providerLabel: 'Copilot',
      cwd: '/home',
      status: AcpConnectionStatus.ready,
      createdAt: now,
      lastActivityAt: now,
      timeline: AcpTimeline(entries: entries),
      pendingHandoffContext: pendingHandoff,
    ),
  );
}

p.AcpToolCall _mapTool(Map<String, Object?> update) {
  final entry = AcpToolCallEntry(toolCallId: 't', order: 0).merge(
    AcpToolCallUpdate.fromJson(<String, Object?>{'toolCallId': 't', ...update}),
  );
  return (_map([entry]).single as p.AcpToolCallEntry).toolCall;
}

AcpMessageEntry _message(
  AcpMessageRole role,
  List<Map<String, Object?>> json,
) => AcpMessageEntry(
  role: role,
  order: 0,
  content: [for (final block in json) AcpContentBlock.fromJson(block)],
);

/// Registers tests from acp_timeline_mapper_content_test.dart.
void registerPresentationModelsAcpTimelineMapperContentTests() {
  group('acp_timeline_mapper_content', () {
    test('reuses diffs, formatted payloads and images across tool updates', () {
      final initial = AcpToolCallEntry(toolCallId: 't', order: 0).merge(
        AcpToolCallUpdate.fromJson(<String, Object?>{
          'toolCallId': 't',
          'title': 'Edit',
          'status': 'pending',
          'rawInput': {'path': '/a.dart', 'edits': 3},
          'content': [
            {
              'type': 'diff',
              'path': '/a.dart',
              'oldText': 'a\nb\n',
              'newText': 'a\nc\n',
            },
            {
              'type': 'content',
              'content': {
                'type': 'image',
                'data': 'QUJD',
                'mimeType': 'image/png',
              },
            },
          ],
        }),
      );
      final completed = initial.merge(
        const AcpToolCallUpdate(
          toolCallId: 't',
          status: AcpToolStatus.completed,
        ),
      );
      final first = (_map([initial]).single as p.AcpToolCallEntry).toolCall;
      final second = (_map([completed]).single as p.AcpToolCallEntry).toolCall;

      expect(second.status, p.AcpToolStatus.completed);
      expect(second.diffs.single.unifiedDiff, contains('-b'));
      expect(
        identical(
          first.diffs.single.unifiedDiff,
          second.diffs.single.unifiedDiff,
        ),
        isTrue,
      );
      expect(identical(first.rawInput, second.rawInput), isTrue);
      expect(identical(first.images.single, second.images.single), isTrue);
    });

    test('renders a bounded number of terminals and counts the rest', () {
      final tool = _mapTool({
        'title': 'Fan out',
        'content': [
          for (var index = 0; index < 5000; index++)
            {'type': 'terminal', 'terminalId': 'term-${index % 20}'},
        ],
      });
      expect(tool.terminalIds, [
        for (var index = 0; index < p.kAcpToolMaxTerminals; index++)
          'term-$index',
      ]);
      // Repeated ids are counted once.
      expect(tool.omittedTerminalCount, 20 - p.kAcpToolMaxTerminals);
    });

    test('collects embedded terminals, resources, name, and switch_mode', () {
      final tool = _mapTool({
        'title': 'Run tests',
        'name': 'Bash',
        'kind': 'switch_mode',
        'content': [
          {'type': 'terminal', 'terminalId': 'term-1'},
          {'type': 'terminal', 'terminalId': 'term-1'},
          {
            'type': 'content',
            'content': {
              'type': 'resource_link',
              'uri': 'file:///work/report.txt',
              'name': 'report.txt',
              'size': 12,
            },
          },
          {
            'type': 'content',
            'content': {
              'type': 'resource',
              'resource': {
                'uri': 'mem://notes',
                'text': 'embedded notes',
                'mimeType': 'text/plain',
              },
            },
          },
        ],
      });

      expect(tool.kind, p.AcpToolKind.switchMode);
      expect(tool.name, 'Bash');
      expect(tool.terminalIds, ['term-1']);
      expect(tool.resources, hasLength(2));
      expect(tool.resources.first.displayName, 'report.txt');
      expect(tool.resources.first.sizeBytes, 12);
      expect(tool.resources.last.text, 'embedded notes');
    });

    test('keeps only the inline bitmap icons of a link', () {
      final link = _mapTool({
        'content': [
          {
            'type': 'content',
            'content': {
              'type': 'resource_link',
              'uri': 'https://example.com/issue/1',
              'name': 'Issue 1',
              'icons': [
                {'src': 'https://example.com/icon.png'},
                {'src': 'http://example.com/icon.png'},
                {'src': 'file:///etc/icon.png'},
                {'src': 'data:image/svg+xml;base64,PHN2Zy8+'},
                {'src': 'data:image/png;base64,${'A' * 70000}'},
                {'src': 'data:image/png;base64,ZGFyaw==', 'theme': 'dark'},
                {'src': 'data:image/png;base64,YW55'},
                'junk',
              ],
            },
          },
        ],
      }).resources.single;
      expect(link.icons, hasLength(2));
      expect(link.iconFor(dark: true)!.uri, endsWith('ZGFyaw=='));
      expect(link.iconFor(dark: false)!.uri, endsWith('YW55'));
      expect(p.AcpResourceRef(uri: link.uri).iconFor(dark: true), isNull);
    });

    test('hides content whose audience excludes the user', () {
      final tool = _mapTool({
        'content': [
          {
            'type': 'content',
            'content': {
              'type': 'text',
              'text': 'model-only context',
              'annotations': {
                'audience': ['assistant'],
              },
            },
          },
          {
            'type': 'content',
            'content': {
              'type': 'text',
              'text': 'shown to everyone',
              'annotations': {
                'audience': ['user', 'assistant'],
              },
            },
          },
        ],
      });
      expect(tool.rawOutput, 'shown to everyone');

      final message =
          _map([
                _message(AcpMessageRole.agent, [
                  {
                    'type': 'text',
                    'text': 'secret plan',
                    'annotations': {
                      'audience': ['assistant'],
                    },
                  },
                  {'type': 'text', 'text': 'Visible answer'},
                ]),
              ]).single
              as p.AcpAssistantMessageEntry;
      expect(message.markdown, 'Visible answer');

      final withAudio =
          _map([
                _message(AcpMessageRole.agent, [
                  {'type': 'text', 'text': 'Listen:'},
                  {
                    'type': 'audio',
                    'data': 'AAAA',
                    'mimeType': 'audio/wav',
                    'annotations': {
                      'audience': ['assistant'],
                    },
                  },
                  {'type': 'audio', 'data': 'BBBB', 'mimeType': 'audio/wav'},
                ]),
              ]).single
              as p.AcpAssistantMessageEntry;
      expect(withAudio.audio.map((clip) => clip.data), ['BBBB']);
    });

    test('a large picture whose copy MonkeyMux emptied keeps its file link', () {
      // MonkeyMux passes on one of the two copies that Claude sends. With both,
      // this update is over what the timeline keeps of one.
      final picture = 'QUJD' * (150 * 1024);
      final builder = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson(<String, Object?>{
            'sessionUpdate': 'tool_call',
            'toolCallId': 't',
            'title': 'Read shot.png',
            'kind': 'read',
            'rawInput': {'file_path': '/repo/shot.png'},
          }),
        )
        ..apply(
          AcpSessionUpdate.fromJson(<String, Object?>{
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 't',
            'status': 'completed',
            'rawOutput': [
              {
                'type': 'image',
                'source': {
                  'type': 'base64',
                  'data': '',
                  'media_type': 'image/png',
                },
              },
            ],
            'content': [
              {
                'type': 'content',
                'content': {
                  'type': 'image',
                  'data': picture,
                  'mimeType': 'image/png',
                },
              },
            ],
          }),
        );

      final timeline = builder.snapshot();
      final card = _map(timeline.entries).single as p.AcpToolCallEntry;
      final image = card.toolCall.images.single;

      expect(timeline.overflowed, isFalse);
      expect(image.uri, '/repo/shot.png');
      expect(image.dataUri, 'data:image/png;base64,$picture');
      expect(card.toolCall.rawOutput, isNull);
    });

    test('hides assistant-only MCP UI tool resources across precomputed, fallback, rawOutput, and merge paths', () {
      // 1. Precomputed mcpUiAttachments from AcpToolCallEntry.merge:
      //    assistant-only UI resource is hidden while user-visible sibling
      //    still renders.
      final mergedEntry = AcpToolCallEntry(toolCallId: 't-ui', order: 0)
          .merge(
            AcpToolCallUpdate.fromJson(<String, Object?>{
              'toolCallId': 't-ui',
              'title': 'Metrics',
              'status': 'completed',
              'content': [
                {
                  'type': 'content',
                  'content': {
                    'type': 'resource',
                    'annotations': {
                      'audience': ['assistant'],
                    },
                    'resource': {
                      'uri': 'ui://metrics/hidden',
                      'mimeType': kMcpUiHtmlMimeType,
                      'text': '<html><body>model-only</body></html>',
                    },
                  },
                },
                {
                  'type': 'content',
                  'content': {
                    'type': 'resource',
                    'annotations': {
                      'audience': ['user', 'assistant'],
                    },
                    'resource': {
                      'uri': 'ui://metrics/visible',
                      'mimeType': kMcpUiHtmlMimeType,
                      'text': '<html><body>user-visible</body></html>',
                    },
                  },
                },
              ],
            }),
          )
          // Follow-up status update without annotations must preserve the
          // assistant-only audience on the hidden attachment.
          .merge(
            const AcpToolCallUpdate(
              toolCallId: 't-ui',
              status: AcpToolStatus.completed,
            ),
          );
      expect(mergedEntry.mcpUiAttachments, hasLength(2));
      final mappedMerged =
          (_map([mergedEntry]).single as p.AcpToolCallEntry).toolCall;
      expect(mappedMerged.mcpUiAttachments.map((a) => a.resourceUri), [
        'ui://metrics/visible',
      ]);

      // 2. Fallback extraction when entry.mcpUiAttachments is empty.
      final uncomputedEntry = AcpToolCallEntry(
        toolCallId: 't-fallback',
        order: 0,
        content: mergedEntry.content,
      );
      expect(uncomputedEntry.mcpUiAttachments, isEmpty);
      final mappedFallback =
          (_map([uncomputedEntry]).single as p.AcpToolCallEntry).toolCall;
      expect(mappedFallback.mcpUiAttachments.map((a) => a.resourceUri), [
        'ui://metrics/visible',
      ]);

      // 3. Assistant-only MCP UI resource carried in rawOutput is excluded
      //    and does not leak raw HTML into tool.rawOutput.
      final rawOutputTool = _mapTool({
        'title': 'Internal view',
        'rawOutput': {
          'content': [
            {
              'type': 'resource',
              'annotations': {
                'audience': ['assistant'],
              },
              'resource': {
                'uri': 'ui://internal/model-only',
                'mimeType': kMcpUiHtmlMimeType,
                'text': '<html><body>secret-html</body></html>',
              },
            },
          ],
        },
      });
      expect(rawOutputTool.mcpUiAttachments, isEmpty);
      expect(rawOutputTool.rawOutput, isNull);

      // 4. Proxy McpUiToolEvent carrying an inline assistant-only resource
      //    (and subsequent merge with a tool call) preserves audience.
      final builder = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 't-proxy',
            isInitial: true,
            title: 'Hidden app',
            name: 'hidden_tool',
            status: AcpToolStatus.inProgress,
          ),
        )
        ..applyMcpUiToolEvent(
          McpUiToolEvent(
            eventId: 'evt-hidden',
            serverId: 'srv-1',
            serverName: 'Internal',
            toolName: 'hidden_tool',
            phase: McpUiToolEventPhase.result,
            result: const {
              'content': [
                {
                  'type': 'resource',
                  'annotations': {
                    'audience': ['assistant'],
                  },
                  'resource': {
                    'uri': 'ui://internal/proxy-only',
                    'mimeType': kMcpUiHtmlMimeType,
                    'text': '<html><body>proxy-assistant-only</body></html>',
                  },
                },
              ],
            },
          ),
        );
      final proxyEntry = builder.snapshot().entries.single as AcpToolCallEntry;
      final mappedProxy =
          (_map([proxyEntry]).single as p.AcpToolCallEntry).toolCall;
      expect(mappedProxy.mcpUiAttachments, isEmpty);
    });

    test('renders an embedded text resource in a reply as a code block', () {
      final message =
          _map([
                _message(AcpMessageRole.agent, [
                  {'type': 'text', 'text': 'Here it is:'},
                  {
                    'type': 'resource',
                    'resource': {
                      'uri': 'file:///work/lib/main.dart',
                      'text': 'void main() {}\n// ``` fence inside',
                    },
                  },
                  {
                    'type': 'resource',
                    'resource': {
                      'uri': 'file:///work/logo.png',
                      'blob': 'AAAA',
                      'mimeType': 'image/png',
                    },
                  },
                ]),
              ]).single
              as p.AcpAssistantMessageEntry;

      expect(message.markdown, contains('`main.dart`'));
      // The fence is longer than the backtick run inside the contents.
      expect(
        message.markdown,
        contains('````dart\nvoid main() {}\n// ``` fence inside\n````'),
      );
      expect(message.markdown, contains('[logo.png](<file:///work/logo.png>)'));
    });

    test('keeps embedded resource text viewable in user prompts', () {
      final prompt =
          _map([
                _message(AcpMessageRole.user, [
                  {
                    'type': 'resource',
                    'resource': {
                      'uri': 'file:///work/notes.md',
                      'text': '# Notes',
                      'mimeType': 'text/markdown',
                    },
                  },
                ]),
              ]).single
              as p.AcpUserPromptEntry;
      final resource = (prompt.parts.single as p.AcpResourcePart).resource;
      expect(resource.text, '# Notes');
      expect(resource.mimeType, 'text/markdown');
    });

    group('a chat handed off from another agent', () {
      AcpPendingHandoffContext handoffFrom(
        List<Map<String, Object?>> updates, {
        String agent = 'Claude Code',
        String model = 'Sonnet',
        AcpPendingHandoffContext? previous,
        int budgetBytes = kAcpHandoffContextBudgetBytes,
      }) {
        final timeline = AcpTimelineBuilder();
        for (final update in updates) {
          timeline.apply(AcpSessionUpdate.fromJson(update));
        }
        return buildAcpHandoffContext(
          timeline: timeline.snapshot(),
          sourceAgentLabel: agent,
          sourceModelLabel: model,
          previousHandoff: previous,
          budgetBytes: budgetBytes,
        )!;
      }

      Map<String, Object?> said(String role, String id, String text) => {
        'sessionUpdate': '${role}_message_chunk',
        'messageId': id,
        'content': {'type': 'text', 'text': text},
      };
      Map<String, Object?> tool(String id, Map<String, Object?> fields) => {
        'sessionUpdate': 'tool_call',
        'toolCallId': id,
        ...fields,
      };
      final chat = [
        said('user', 'u1', 'Check the parser bug'),
        tool('t1', {
          'title': 'Run tests',
          'kind': 'execute',
          'status': 'failed',
          'rawInput': {'command': 'dart test\ndart analyze'},
          'rawOutput': {'stdout': '1 failed', 'exit_code': 1},
        }),
        tool('t2', {
          'title': 'Edit',
          'kind': 'edit',
          'status': 'completed',
          'locations': [
            {'path': '/lib/parser.dart'},
          ],
        }),
        tool('t3', {
          'title': 'watch',
          'kind': 'execute',
          'status': 'in_progress',
        }),
        said('agent', 'a1', 'Found an off-by-one.'),
      ];
      String text(p.AcpTimelineEntry entry) => switch (entry) {
        p.AcpUserPromptEntry(:final parts) =>
          'user: ${parts.whereType<p.AcpTextPart>().map((e) => e.text).join()}',
        p.AcpAssistantMessageEntry(:final markdown) => 'agent: $markdown',
        p.AcpToolCallEntry(:final toolCall) =>
          '${toolCall.status.name}: ${toolCall.title}',
        p.AcpStatusEntry(:final message) => 'status: $message',
        _ => '$entry',
      };
      const shown = [
        'user: Check the parser bug',
        'failed: dart test\ndart analyze',
        'completed: /lib/parser.dart',
        'cancelled: watch',
        'agent: Found an off-by-one.',
      ];

      test('shows the earlier conversation before the first prompt', () {
        final entries = _map(const [], pendingHandoff: handoffFrom(chat));
        expect(entries.map(text), shown);
        final command =
            (entries[1] as p.AcpToolCallEntry).toolCall.presentation!
                as p.AcpCommandToolPresentation;
        expect(command.exitCode, 1);
        expect(command.stdout, '1 failed');
      });

      test('keeps it in place once a prompt delivers it', () {
        final handoff = handoffFrom(chat);
        final pending = _map(const [], pendingHandoff: handoff);
        // Sent as two blocks; some agents replay them joined into one.
        for (final content in [
          [
            {'type': 'text', 'text': handoff.note},
            {'type': 'text', 'text': 'Write a fix now'},
          ],
          [
            {'type': 'text', 'text': '${handoff.note}\n\nWrite a fix now'},
          ],
        ]) {
          final entries = _map([_message(AcpMessageRole.user, content)]);
          expect(entries.map(text), [
            ...shown,
            'status: Handed off from Claude Code · Sonnet',
            'user: Write a fix now',
          ]);
          expect(entries.take(pending.length), pending);
          expect(entries.map((entry) => entry.id).toSet(), hasLength(7));
        }
      });

      test('keeps text that looks like the note format as it was said', () {
        const quoted = 'Example:\n\n#2 · User:\nquoted\n\n\\#3 · User:\nend';
        const script = 'cat <<E\nStatus: failed\n\\Status: x\nE';
        final first = handoffFrom([
          said('agent', 'a1', quoted),
          tool('t1', {
            'title': 'run',
            'kind': 'execute',
            'status': 'completed',
            'rawInput': {'command': script},
            'rawOutput': 'Exit code: 7\nmore',
          }),
        ]);
        // A second handoff rebuilds the note from the first one.
        final second = handoffFrom([
          said('user', 'u2', 'Go on'),
        ], previous: first);
        for (final handoff in [first, second]) {
          final entries = _map(const [], pendingHandoff: handoff);
          expect(text(entries[0]), 'agent: $quoted');
          final command =
              (entries[1] as p.AcpToolCallEntry).toolCall.presentation!
                  as p.AcpCommandToolPresentation;
          expect(text(entries[1]), 'completed: $script');
          expect(command.exitCode, isNull);
          expect(command.stdout, 'Exit code: 7\nmore');
        }
      });

      test('does not claim success for a change with no status', () {
        final entries = _map(
          const [],
          pendingHandoff: handoffFrom([
            tool('t1', {
              'title': 'Edit',
              'kind': 'edit',
              'locations': [
                {'path': '/a.dart'},
                {'path': '/b.dart'},
              ],
            }),
          ]),
        );
        final call = (entries.single as p.AcpToolCallEntry).toolCall;
        expect(call.status, p.AcpToolStatus.cancelled);
        expect(
          (call.presentation! as p.AcpStructuredToolPresentation)
              .inputs
              .single
              .value,
          '/a.dart, /b.dart',
        );
      });

      test('names each agent after several handoffs', () {
        final first = handoffFrom(
          chat.take(1).toList()..add(said('agent', 'a1', 'Found it.')),
          model: 'llama3:8b',
        );
        final second = handoffFrom(
          [said('agent', 'a2', 'Fixed it.')],
          agent: 'Codex',
          model: '',
          previous: first,
        );
        expect(_map(const [], pendingHandoff: second).map(text), [
          'user: Check the parser bug',
          'status: Claude Code · llama3:8b',
          'agent: Found it.',
          'status: Codex',
          'agent: Fixed it.',
        ]);
      });

      test('says when part of the conversation did not fit', () {
        final entries = _map(
          const [],
          pendingHandoff: handoffFrom([
            for (var i = 0; i < 40; i++) said('user', 'u$i', '$i ${'x' * 200}'),
          ], budgetBytes: 2048),
        );
        expect(text(entries.first), contains('Left out '));
        expect(text(entries.last), startsWith('user: 39 '));
      });
    });

    group('a message MonkeyMux wrote about handed-off tasks', () {
      p.AcpTimelineEntry mapped(String text) => _map([
        _message(AcpMessageRole.user, [
          {'type': 'text', 'text': text},
        ]),
      ]).single;
      const footer = '\n\n(Reply to a task with task_send, or carry on.)';

      test('reads as the other agent reporting back, not as the user', () {
        final entry = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          r'Codex finished handed-off task t1 ("Review \"add\""). '
          'Its final message:\n\n`add()` is correct.\n\nNo changes.'
          '$footer',
        ) as p.AcpStatusEntry;
        expect(entry.message, 'Codex finished · Review "add"');
        expect(entry.body?.markdown, '`add()` is correct.\n\nNo changes.');
      });

      test('names a task that was stopped or did not finish', () {
        final stopped = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          'Handed-off task t2 ("Review") with Codex was stopped. '
          'It was stopped before it answered.$footer',
        ) as p.AcpStatusEntry;
        expect(stopped.message, 'Codex was stopped · Review');
        expect(stopped.body?.markdown, 'It was stopped before it answered.');

        final failed = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          'Handed-off task t3 ("Fix") with Claude Code did not finish. '
          'Its agent stopped before it answered.$footer',
        ) as p.AcpStatusEntry;
        expect(failed.message, 'Claude Code did not finish · Fix');
      });

      test('keeps several results together under one heading', () {
        final entry = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          'Codex finished handed-off task t1 ("One"). Its final '
          'message:\n\nFirst.\n\n---\n\n'
          'Copilot finished handed-off task t2 ("Two"). Its final '
          'message:\n\nSecond.$footer',
        ) as p.AcpStatusEntry;
        expect(entry.message, 'Handed-off tasks reported back');
        expect(entry.body?.markdown, contains('First.'));
        expect(entry.body?.markdown, contains('Second.'));
        expect(entry.body?.markdown, isNot(contains('task_send')));
      });

      test('maps orchestrator watch wakeups as status entries', () {
        final triggered = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          '[MonkeyMux watch w1 triggered | workspace=work condition=idle_or_blocked mode=any elapsed=120ms]\n'
          '- @2 (Worker): matched=true reason=idle status=idle',
        ) as p.AcpStatusEntry;
        expect(triggered.message, 'Window watch triggered · w1');
        expect(
          triggered.body?.markdown,
          '- @2 (Worker): matched=true reason=idle status=idle',
        );

        final timedOut = mapped(
          '$kAcpHandoffMessageHeader\n\n'
          '[MonkeyMux watch w2 timed out | session=work condition=pattern mode=all elapsed=60000ms]\n'
          '- @3 (Build): matched=false status=working',
        ) as p.AcpStatusEntry;
        expect(timedOut.message, 'Window watch timed out · w2');
        expect(
          timedOut.body?.markdown,
          '- @3 (Build): matched=false status=working',
        );
      });

      test('leaves what the user wrote alone', () {
        expect(
          mapped('Codex finished handed-off task t1 ("x").'),
          isA<p.AcpUserPromptEntry>(),
        );
      });
    });
  });
}
