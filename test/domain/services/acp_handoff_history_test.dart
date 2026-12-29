import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/services/acp_handoff_history.dart';

import '../../support/fake_history_host.dart';

void main() {
  /// The items of a note, as the agent that gets it reads them.
  List<String> itemsOf(AcpPendingHandoffContext? note) => [
    for (final item in acpHandoffTranscript(
      parseAcpHandoffContextBlocks([AcpTextContent(note!.note)])!,
    ).items)
      if (item.kind == AcpHandoffItemKind.priorContext) item.who else item.body,
  ];

  /// A chat that loaded the last [loaded] turns of what [host] has.
  AcpSessionState chat(FakeHistoryHost host, {required int loaded}) =>
      FakeHistoryHost.session(host.live(turns: loaded).snapshot());

  /// The note of a chat that loaded everything.
  AcpPendingHandoffContext? whole(FakeHistoryHost host) =>
      buildAcpHandoffContext(
        timeline: host.live(turns: host.turns).snapshot(),
        sourceAgentLabel: 'Claude Code',
      );

  test('a chat that loaded its end hands over what a whole one does', () async {
    final host = FakeHistoryHost();
    final note = await loadAcpHandoffContext(
      chat(host, loaded: 5),
      request: host.request,
    );
    expect(note!.note, whole(host)!.note);
    expect(itemsOf(note), hasLength(80));
  });

  test(
    'reads no more than the note has room for, and the first prompt',
    () async {
      final host = FakeHistoryHost(turns: 300);
      final text = 'x' * 4000;
      for (var turn = 0; turn < 300; turn++) {
        host.replaceUpdate(turn * 3 + 2, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'answer-$turn',
          'content': {'type': 'text', 'text': 'Answer $turn $text'},
        });
      }
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: host.request,
      );
      // 64 KiB take 16 of these answers, which are on three pages.
      expect(host.pageRequests, hasLength(4));
      expect(host.pageRequests.last, containsPair('from', 0));
      final items = itemsOf(note);
      expect(items.take(2), ['Prompt 0', 'Missing messages']);
      List<String> answers(List<String> items) => [
        for (final item in items)
          if (item.startsWith('Answer')) item,
      ];
      expect(answers(items), hasLength(greaterThan(14)));
      expect(answers(items), answers(itemsOf(whole(host))));
    },
  );

  test('a chat that loaded enough reads only the first prompt', () async {
    final host = FakeHistoryHost();
    for (final turn in [38, 39]) {
      host.replaceUpdate(turn * 3 + 2, {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'answer-$turn',
        'content': {'type': 'text', 'text': '$turn' * 25000},
      });
    }
    final note = await loadAcpHandoffContext(
      chat(host, loaded: 2),
      request: host.request,
    );
    expect(host.pageRequests.single, containsPair('from', 0));
    expect(itemsOf(note), [
      'Prompt 0',
      'Answer 0',
      'Missing messages',
      'Prompt 38',
      'Prompt 39',
      '39' * 25000,
    ]);
  });

  test('asks for nothing when nothing before is needed', () async {
    final host = FakeHistoryHost(turns: 5);
    final timeline = host.live(turns: 5).snapshot();
    await loadAcpHandoffContext(
      FakeHistoryHost.session(
        timeline,
        earlierMessages: AcpEarlierMessages.none,
      ),
      request: host.request,
    );
    // What was cleared stays out of the note.
    final cleared = await loadAcpHandoffContext(
      FakeHistoryHost.session(timeline)
          .copyWith(handoffContextResetAfterOrder: timeline.entries[5].order),
      request: host.request,
    );
    expect(host.requests, isEmpty);
    expect(itemsOf(cleared), hasLength(6));
  });

  group('says that messages are missing', () {
    void expectLoadedOnly(AcpPendingHandoffContext? note) => expect(
      itemsOf(note),
      ['Missing messages', 'Prompt 38', 'Answer 38', 'Prompt 39', 'Answer 39'],
    );

    test('when the host cannot page', () async {
      expectLoadedOnly(
        await loadAcpHandoffContext(
          chat(FakeHistoryHost(), loaded: 2),
          request: null,
        ),
      );
    });

    test('when the host fails', () async {
      final host = FakeHistoryHost()..fails = true;
      expectLoadedOnly(
        await loadAcpHandoffContext(
          chat(host, loaded: 2),
          request: host.request,
        ),
      );
    });

    test('when the host is slow, with the pages that came in time', () async {
      final host = FakeHistoryHost();
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: (request) async {
          if (host.pageRequests.length == 1) await Completer<void>().future;
          return host.request(request);
        },
        timeLimit: const Duration(milliseconds: 200),
      );
      expect(itemsOf(note), [
        'Missing messages',
        for (var turn = 33; turn < 40; turn++) ...[
          'Prompt $turn',
          'Answer $turn',
        ],
      ]);
    });

    test('when the conversation is replaced meanwhile', () async {
      final host = FakeHistoryHost();
      expectLoadedOnly(
        await loadAcpHandoffContext(
          chat(host, loaded: 2),
          request: (request) {
            if (request['op'] == 'page') host.replace(turns: 3);
            return host.request(request);
          },
        ),
      );
    });

    test('when the host no longer has the start', () async {
      final host = FakeHistoryHost()..drop(turns: 30);
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: host.request,
      );
      expect(itemsOf(note).take(2), ['Missing messages', 'Prompt 30']);
      expect(itemsOf(note), hasLength(21));
    });
  });
}
