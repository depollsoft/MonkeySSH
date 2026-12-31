// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';

/// A step of a command as Grok Build 1.x sends it, from its public code
/// (`notification_bridge.rs`): with `x.ai/incrementalBashOutput`, the bytes in
/// `rawOutput.output` are left out and `output_delta` has the new ones.
AcpJsonMap _step(String output, {required int had, required bool incremental}) {
  final bytes = utf8.encode(output);
  return {
    'sessionUpdate': 'tool_call_update',
    'toolCallId': 'call',
    'status': 'in_progress',
    'content': [
      {
        'type': 'content',
        'content': {'type': 'text', 'text': output},
      },
    ],
    'rawOutput': {
      'type': 'Bash',
      'output_for_prompt': output,
      'output': incremental ? const <int>[] : bytes,
      'exit_code': 0,
      'command': 'npm test',
      'truncated': false,
      'signal': null,
      'timed_out': false,
      'description': null,
      'current_dir': '/work',
      'output_file': '',
      'total_bytes': bytes.length,
      if (incremental) 'output_delta': bytes.sublist(had),
    },
  };
}

/// What the chat shows after each step.
List<(p.AcpToolCall, String)> _shown({required bool incremental}) {
  final chat = AcpTimelineBuilder(clock: () => DateTime(2026))
    ..apply(
      AcpSessionUpdate.fromJson(const {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'call',
        'title': 'npm test',
        'kind': 'execute',
        'status': 'pending',
        'rawInput': {'command': 'npm test'},
      }),
    );
  final shown = <(p.AcpToolCall, String)>[];
  var had = 0;
  for (final output in [
    '',
    'first ✓\n',
    'first ✓\nsecond\n',
    'first ✓\nsecond\nthird',
  ]) {
    chat.apply(
      AcpSessionUpdate.fromJson(
        _step(output, had: had, incremental: incremental),
      ),
    );
    had = utf8.encode(output).length;
    final entries = mapAcpSessionTimeline(
      AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: 'grok',
          bridgeId: 'b',
          acpSessionId: 's',
        ),
        providerLabel: 'Grok',
        cwd: '/',
        status: AcpConnectionStatus.ready,
        createdAt: DateTime(2026),
        lastActivityAt: DateTime(2026),
        timeline: chat.snapshot(),
      ),
    );
    shown.add((
      entries.whereType<p.AcpToolCallEntry>().single.toolCall,
      buildAcpTranscriptMarkdown(
        AcpTranscriptExportSource(
          title: 'Chat',
          agentLabel: 'Grok',
          entries: entries,
        ),
        exportedAt: DateTime(2026),
      ).markdown,
    ));
  }
  return shown;
}

void main() {
  test('Grok commands look the same without the bytes of their output', () {
    final whole = _shown(incremental: false);
    final incremental = _shown(incremental: true);
    expect(incremental.skip(1), whole.skip(1));
    expect(incremental.last.$1.rawOutput, 'first ✓\nsecond\nthird');
    // As long as a command has printed nothing, the card lists the raw fields.
    expect(
      incremental.first.$1.rawOutput!.replaceFirst(
        RegExp(r'\s*output_delta: \[\]$'),
        '',
      ),
      whole.first.$1.rawOutput,
    );
  });
}
