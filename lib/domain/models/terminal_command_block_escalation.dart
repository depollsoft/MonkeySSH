import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../services/acp_pending_draft_service.dart';
import '../services/terminal_command_mark_tracker.dart';
import 'acp_attachment.dart';
import 'markdown_fence.dart';

/// Maximum UTF-8 bytes of command output attached during "Fix with Agent"
/// escalation.
const kTerminalCommandEscalationMaxOutputBytes = 16 * 1024;

/// Maximum output lines attached during "Fix with Agent" escalation.
const kTerminalCommandEscalationMaxOutputLines = 240;

/// Bounded command output snapshot ready to attach as agent context.
final class BoundedTerminalCommandOutput {
  /// Creates a bounded output snapshot.
  const BoundedTerminalCommandOutput({
    required this.text,
    required this.truncated,
    required this.totalLines,
  });

  /// Output text, possibly containing a middle truncation marker.
  final String text;

  /// Whether lines or bytes were elided.
  final bool truncated;

  /// Original line count before bounding.
  final int totalLines;
}

/// Bounds [rawOutput] to [maxLines] and [maxBytes], preserving the leading
/// context and trailing errors/stack trace with a clear truncation notice.
BoundedTerminalCommandOutput boundTerminalCommandOutput(
  String rawOutput, {
  int maxBytes = kTerminalCommandEscalationMaxOutputBytes,
  int maxLines = kTerminalCommandEscalationMaxOutputLines,
}) {
  final normalized = rawOutput.replaceAll('\r\n', '\n').trimRight();
  if (normalized.isEmpty) {
    return const BoundedTerminalCommandOutput(
      text: '',
      truncated: false,
      totalLines: 0,
    );
  }

  final lines = normalized.split('\n');
  final totalLines = lines.length;
  var truncated = false;
  var working = normalized;

  if (lines.length > maxLines && maxLines >= 4) {
    final headCount = math.max(1, maxLines ~/ 3);
    final tailCount = math.max(1, maxLines - headCount);
    final omitted = lines.length - headCount - tailCount;
    working = [
      ...lines.take(headCount),
      '... [$omitted lines truncated] ...',
      ...lines.skip(lines.length - tailCount),
    ].join('\n');
    truncated = true;
  }

  final encoded = utf8.encode(working);
  if (encoded.length > maxBytes && maxBytes > 64) {
    const marker = '\n... [output truncated to fit context budget] ...\n';
    final markerBytes = utf8.encode(marker).length;
    final budget = math.max(16, maxBytes - markerBytes);
    final headBudget = budget ~/ 3;
    final tailBudget = budget - headBudget;
    final headText = _decodeUtf8Prefix(encoded, headBudget);
    final tailText = _decodeUtf8Suffix(encoded, tailBudget);
    working = '$headText$marker$tailText';
    truncated = true;
  }

  return BoundedTerminalCommandOutput(
    text: working,
    truncated: truncated,
    totalLines: totalLines,
  );
}

/// Builds a structured [AcpPendingComposerContext] from a terminal
/// [TerminalCommandBlock] for "Fix with Agent" / "Ask Agent" escalation.
///
/// The context is attached using [kAcpPastedTextMimeType] so it appears as an
/// inspectable chip in [AcpComposer] and passes through
/// `AcpAttachmentPreparationService` as text content on every ACP provider.
AcpPendingComposerContext buildTerminalCommandEscalationContext({
  required TerminalCommandBlock block,
  String? fallbackWorkingDirectory,
  int maxOutputBytes = kTerminalCommandEscalationMaxOutputBytes,
  int maxOutputLines = kTerminalCommandEscalationMaxOutputLines,
}) {
  final cwd = (block.workingDirectory?.trim().isNotEmpty ?? false)
      ? block.workingDirectory!.trim()
      : fallbackWorkingDirectory?.trim();
  final command = block.command.trim();
  final bounded = boundTerminalCommandOutput(
    block.output,
    maxBytes: maxOutputBytes,
    maxLines: maxOutputLines,
  );

  final contextBuffer = StringBuffer()..writeln('Terminal command context:');
  if (cwd != null && cwd.isNotEmpty) {
    contextBuffer.writeln('- Working directory: `$cwd`');
  }
  if (block.exitCode != null) {
    contextBuffer.writeln('- Exit status: `${block.exitCode}`');
  } else if (block.isRunning) {
    contextBuffer.writeln('- Status: `running`');
  }
  if (command.isNotEmpty) {
    final fence = markdownFenceFor(command);
    contextBuffer
      ..writeln()
      ..writeln('Command:')
      ..writeln('${fence}sh')
      ..writeln(command)
      ..writeln(fence);
  }
  if (bounded.text.isNotEmpty) {
    final fence = markdownFenceFor(bounded.text);
    contextBuffer
      ..writeln()
      ..writeln(
        bounded.truncated
            ? 'Output (truncated from ${bounded.totalLines} lines):'
            : 'Output:',
      )
      ..writeln(fence)
      ..writeln(bounded.text)
      ..writeln(fence);
  } else {
    contextBuffer
      ..writeln()
      ..writeln('Output: (no output captured)');
  }

  final attachmentName = block.exitCode != null
      ? 'Command output (exit ${block.exitCode})'
      : 'Command output';
  final attachment = AcpAttachmentCandidate.memory(
    name: attachmentName,
    bytes: Uint8List.fromList(
      utf8.encode(contextBuffer.toString().trimRight()),
    ),
    mimeType: kAcpPastedTextMimeType,
  );

  final promptText = block.hasFailed
      ? (command.isNotEmpty
            ? 'Fix the error from this command (exit ${block.exitCode}).'
            : 'Fix the error from this terminal output (exit ${block.exitCode}).')
      : (command.isNotEmpty
            ? 'Help me with this command and its output.'
            : 'Help me with this terminal output.');

  return AcpPendingComposerContext(
    promptText: promptText,
    attachments: <AcpAttachmentCandidate>[attachment],
  );
}

String _decodeUtf8Prefix(List<int> bytes, int maxBytes) {
  final end = math.min(bytes.length, maxBytes);
  return utf8.decode(bytes.sublist(0, end), allowMalformed: true);
}

String _decodeUtf8Suffix(List<int> bytes, int maxBytes) {
  final start = math.max(0, bytes.length - maxBytes);
  return utf8.decode(bytes.sublist(start), allowMalformed: true);
}
