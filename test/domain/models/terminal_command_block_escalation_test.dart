import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/terminal_command_block_escalation.dart';
import 'package:monkeyssh/domain/services/acp_attachment_service.dart';
import 'package:monkeyssh/domain/services/acp_pending_draft_service.dart';
import 'package:monkeyssh/domain/services/terminal_command_mark_tracker.dart';

void main() {
  group('boundTerminalCommandOutput', () {
    test('returns short output unchanged', () {
      final bounded = boundTerminalCommandOutput('line 1\nline 2\n');
      expect(bounded.text, 'line 1\nline 2');
      expect(bounded.truncated, isFalse);
      expect(bounded.totalLines, 2);
    });

    test('truncates long output preserving head and tail lines', () {
      final raw = List.generate(400, (i) => 'line-$i').join('\n');
      final bounded = boundTerminalCommandOutput(raw, maxLines: 30);
      expect(bounded.truncated, isTrue);
      expect(bounded.totalLines, 400);
      expect(bounded.text, contains('line-0'));
      expect(bounded.text, contains('line-399'));
      expect(bounded.text, contains('lines truncated'));
    });

    test('enforces maxBytes budget preserving head and tail', () {
      final raw = 'HEAD_MARKER ${'x' * 5000} TAIL_MARKER';
      final bounded = boundTerminalCommandOutput(raw, maxBytes: 256);
      expect(bounded.truncated, isTrue);
      expect(bounded.text, contains('HEAD_MARKER'));
      expect(bounded.text, contains('TAIL_MARKER'));
      expect(bounded.text, contains('truncated'));
    });
  });

  group('buildTerminalCommandEscalationContext', () {
    test(
      'builds structured attachment accepted by all ACP providers',
      () async {
        const block = TerminalCommandBlock(
          id: 1,
          outputRow: 10,
          command: 'flutter test test/foo_test.dart',
          output: 'Expected: true\n  Actual: false',
          exitCode: 1,
          workingDirectory: '/repo/app',
        );
        final context = buildTerminalCommandEscalationContext(block: block);

        expect(context.promptText, contains('Fix the error'));
        expect(context.promptText, contains('exit 1'));
        expect(context.attachments, hasLength(1));

        final attachment = context.attachments.single;
        expect(attachment.mimeType, kAcpPastedTextMimeType);
        expect(attachment.name, 'Command output (exit 1)');

        // Verify AcpAttachmentPreparationService converts it cleanly to text
        // even when the provider does NOT advertise embeddedContext.
        const prep = AcpAttachmentPreparationService();
        final blocks = await prep.prepare(
          draft: AcpPromptDraft([
            AcpPromptTextDraft(context.promptText),
            AcpAttachmentDraft(candidate: attachment),
          ]),
          capabilities: const AcpPromptCapabilities(),
        );
        expect(blocks, hasLength(2));
        final contextBlock = blocks[1] as AcpTextContent;
        expect(contextBlock.text, contains('/repo/app'));
        expect(contextBlock.text, contains('Exit status: `1`'));
        expect(contextBlock.text, contains('flutter test test/foo_test.dart'));
        expect(contextBlock.text, contains('Expected: true'));
      },
    );

    test('output with a code block stays inside its fence', () async {
      const block = TerminalCommandBlock(
        id: 3,
        outputRow: 4,
        command: 'cat README.md',
        output: 'Usage:\n```sh\nmake\n```\nDone.',
        exitCode: 0,
      );
      final context = buildTerminalCommandEscalationContext(block: block);
      final blocks = await const AcpAttachmentPreparationService().prepare(
        draft: AcpPromptDraft([
          AcpAttachmentDraft(candidate: context.attachments.single),
        ]),
        capabilities: const AcpPromptCapabilities(),
      );
      final text = (blocks.single as AcpTextContent).text;
      expect(text, contains('```sh\ncat README.md\n```\n'));
      expect(text, contains('\n````\n${block.output}\n````'));
    });

    test('uses neutral prompt for succeeded commands', () {
      const block = TerminalCommandBlock(
        id: 2,
        outputRow: 4,
        command: 'git status',
        output: 'On branch main',
        exitCode: 0,
      );
      final context = buildTerminalCommandEscalationContext(block: block);
      expect(context.promptText, contains('Help me'));
      expect(context.attachments.single.name, 'Command output (exit 0)');
    });
  });

  group('AcpPendingComposerContextNotifier', () {
    test('enqueues, rekeys, and consumes once including provisional keys', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final notifier = container.read(
        acpPendingComposerContextProvider.notifier,
      );
      final provisional = AcpSessionKey.of(
        hostId: 7,
        providerId: 'builtin:claude-agent-acp',
        bridgeId: '0123456789abcdef0123456789abcdef',
        acpSessionId: '',
      );
      final named = AcpSessionKey.of(
        hostId: 7,
        providerId: 'builtin:claude-agent-acp',
        bridgeId: '0123456789abcdef0123456789abcdef',
        acpSessionId: 'session-123',
      );
      const payload = AcpPendingComposerContext(promptText: 'Fix this');

      notifier.enqueue(provisional, payload);
      // Consuming via the concrete key with same bridgeId matches provisional.
      final consumed = notifier.consume(named);
      expect(consumed?.promptText, 'Fix this');
      expect(notifier.consume(named), isNull);

      // Rekeying also moves an unconsumed entry.
      notifier
        ..enqueue(provisional, payload)
        ..rekey(provisional, named);
      expect(notifier.consume(provisional), isNotNull);
    });
  });
}
