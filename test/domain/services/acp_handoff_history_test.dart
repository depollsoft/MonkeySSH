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

  test('nothing is missing if only the first turn was not loaded', () async {
    final host = FakeHistoryHost(turns: 3);
    for (final turn in [1, 2]) {
      host.replaceUpdate(turn * 3 + 2, {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'answer-$turn',
        'content': {'type': 'text', 'text': '$turn' * 50000},
      });
    }
    final note = await loadAcpHandoffContext(
      chat(host, loaded: 2),
      request: host.request,
    );
    expect(host.pageRequests.single, containsPair('from', 0));
    expect(note!.note, whole(host)!.note);
    expect(itemsOf(note).first, 'Prompt 0');
  });

  test('a chat that starts with a repeated prompt misses nothing', () async {
    final host = FakeHistoryHost(turns: 3);
    for (final turn in [1, 2]) {
      host
        ..replaceUpdate(turn * 3, {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'Go on'},
        })
        ..replaceUpdate(turn * 3 + 2, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'answer-$turn',
          'content': {'type': 'text', 'text': '$turn' * 50000},
        });
    }
    final note = await loadAcpHandoffContext(
      chat(host, loaded: 2),
      request: host.request,
    );
    expect(note!.note, whole(host)!.note);
    expect(host.pageRequests, hasLength(1));
  });

  group('leaves out what the user cleared', () {
    FakeHistoryHost cleared({
      required int turn,
      String prompt = '/clear',
      bool long = false,
    }) {
      final host = FakeHistoryHost()
        ..replaceUpdate(turn * 3, {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': prompt},
        });
      for (final turn in [if (long) 38, if (long) 39]) {
        host.replaceUpdate(turn * 3 + 2, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'answer-$turn',
          'content': {'type': 'text', 'text': '$turn' * 25000},
        });
      }
      return host;
    }

    test('before the end that is loaded', () async {
      final host = cleared(turn: 30);
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: host.request,
      );
      expect(note!.note, whole(host)!.note);
      expect(itemsOf(note).first, 'Prompt 31');
      expect(host.pageRequests, hasLength(2));
    });

    test('from a note that is full', () async {
      final host = cleared(turn: 30, long: true);
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: host.request,
      );
      expect(itemsOf(note).take(4), [
        'Prompt 31',
        'Answer 31',
        'Missing messages',
        'Prompt 38',
      ]);
      final last = cleared(turn: 37, long: true);
      expect(
        itemsOf(
          await loadAcpHandoffContext(
            chat(last, loaded: 2),
            request: last.request,
          ),
        ).first,
        'Prompt 38',
      );
    });

    test('from a note that is full, when that cannot be told', () async {
      final earlier = whole(FakeHistoryHost(turns: 1))!.note;
      final host = cleared(turn: 30, prompt: '$earlier\n\n/clear', long: true);
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: host.request,
      );
      expect(host.pageRequests, isEmpty);
      expect(itemsOf(note).take(2), ['Missing messages', 'Prompt 38']);
    });

    test('in the end that is loaded', () async {
      final host = cleared(turn: 38);
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 5),
        request: host.request,
      );
      expect(itemsOf(note), ['Prompt 39', 'Answer 39']);
      expect(host.requests, isEmpty);
    });

    /// A chat that has the last [kept] entries of what it got since the user
    /// started over in [turn].
    AcpSessionState trimmed(
      FakeHistoryHost host, {
      required int turn,
      required int kept,
    }) => FakeHistoryHost.session(
      host.live(turns: host.turns, maxEntries: kept).snapshot(),
      earlierMessages: AcpEarlierMessages.none,
    ).copyWith(handoffContextResetAfterOrder: turn * 3 + 2);

    test('before what the chat had to drop', () async {
      final host = cleared(turn: 10);
      final session = trimmed(host, turn: 10, kept: 30);
      expect(session.timeline.overflowed, isTrue);
      final note = await loadAcpHandoffContext(session, request: host.request);
      expect(note!.note, whole(host)!.note);
      expect(itemsOf(note).first, 'Prompt 11');
      expect(
        itemsOf(await loadAcpHandoffContext(session, request: null)).take(2),
        ['Missing messages', 'Prompt 30'],
      );
      // All of it is still there.
      final all = trimmed(host, turn: 10, kept: 90);
      host.requests.clear();
      expect(
        (await loadAcpHandoffContext(all, request: host.request))!.note,
        note.note,
      );
      expect(host.requests, isEmpty);
    });

    test('when only the chat knows that', () async {
      final host = cleared(turn: 10)..listedPrompts = 20;
      final note = await loadAcpHandoffContext(
        trimmed(host, turn: 10, kept: 30),
        request: host.request,
      );
      expect(host.pageRequests, isEmpty);
      expect(itemsOf(note).take(2), ['Missing messages', 'Prompt 30']);
    });

    test('while the host is asked for the prompts', () async {
      final host = FakeHistoryHost();
      final note = await loadAcpHandoffContext(
        chat(host, loaded: 2),
        request: (request) {
          host.addTurn();
          host.replaceUpdate((host.turns - 1) * 3, {
            'sessionUpdate': 'user_message_chunk',
            'content': {'type': 'text', 'text': '/clear'},
          });
          return host.request(request);
        },
      );
      expect(note, isNull);
      expect(host.pageRequests, isEmpty);
    });

    test('while the host is asked for more', () async {
      final host = FakeHistoryHost();
      final live = host.live(turns: 2);
      final note = await loadAcpHandoffContext(
        FakeHistoryHost.session(live.snapshot()),
        request: (request) {
          if (request['op'] == 'page' && host.pageRequests.isEmpty) {
            FakeHistoryHost.apply(live, [
              for (final text in ['/clear', 'Something else'])
                {
                  'sessionUpdate': 'user_message_chunk',
                  'messageId': text,
                  'content': {'type': 'text', 'text': text},
                },
            ]);
          }
          return host.request(request);
        },
        current: () => FakeHistoryHost.session(live.snapshot()),
      );
      expect(itemsOf(note), ['Something else']);
    });
  });

  test('leaves out what the user takes back while the host is asked', () async {
    final host = FakeHistoryHost(hasCursors: true);
    final live = host.live(turns: 10);
    final note = await loadAcpHandoffContext(
      FakeHistoryHost.session(live.snapshot()),
      request: (request) {
        if (host.pageRequests.length == 1 && request['op'] == 'page') {
          FakeHistoryHost.apply(live, host.rewind(turns: 35));
        }
        return host.request(request);
      },
      current: () => FakeHistoryHost.session(live.snapshot()),
    );
    expect(note!.note, whole(host)!.note);
    expect(itemsOf(note).last, 'Answer 34');
  });

  test('gives a slow host no more time after that', () async {
    final host = FakeHistoryHost(hasCursors: true);
    final live = host.live(turns: 10);
    var requests = 0;
    final note = await loadAcpHandoffContext(
      FakeHistoryHost.session(live.snapshot()),
      request: (_) {
        requests++;
        FakeHistoryHost.apply(live, host.rewind(turns: 35));
        return Completer<String>().future;
      },
      current: () => FakeHistoryHost.session(live.snapshot()),
      timeLimit: const Duration(milliseconds: 100),
    );
    expect(requests, 1);
    expect(itemsOf(note).take(2), ['Missing messages', 'Prompt 30']);
    expect(itemsOf(note).last, 'Answer 34');
  });

  test('has a command that ended after its page once', () async {
    final host = FakeHistoryHost();
    Map<String, Object?> command(String status) => {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'tool-20',
      'title': 'sleep 60',
      'kind': 'execute',
      'status': status,
    };
    final live = host.live(turns: 5);
    host.replaceUpdate(20 * 3 + 1, command('completed'));
    FakeHistoryHost.apply(live, [command('completed')]);
    final note = await loadAcpHandoffContext(
      FakeHistoryHost.session(live.snapshot()),
      request: host.request,
    );
    expect(note!.note, whole(host)!.note);
    expect('sleep 60'.allMatches(note.note), hasLength(1));
  });

  group('has a reply that went on after its page once', () {
    Map<String, Object?> chunk(String text, {String id = 'answer-31'}) => {
      'sessionUpdate': 'agent_message_chunk',
      'messageId': id,
      'content': {'type': 'text', 'text': text},
    };
    Map<String, Object?> whole31(String text) => {
      'sessionUpdate': 'agent_message',
      'messageId': 'answer-31',
      'content': [
        {'type': 'text', 'text': text},
      ],
    };

    /// A conversation whose last turn began long before what the chat loaded.
    FakeHistoryHost longTurn({int from = 31}) {
      final host = FakeHistoryHost();
      for (var turn = from + 1; turn < 40; turn++) {
        host.replaceUpdate(turn * 3, {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'more-$turn',
          'title': 'More $turn',
          'status': 'completed',
        });
      }
      return host;
    }

    Future<List<String>> answersWith(
      FakeHistoryHost host,
      Map<String, Object?> late,
    ) async {
      final live = host.live(turns: 5);
      FakeHistoryHost.apply(live, [late]);
      final note = await loadAcpHandoffContext(
        FakeHistoryHost.session(live.snapshot()),
        request: host.request,
      );
      return [
        for (final item in itemsOf(note))
          if (item.contains('Answer 31') || item.contains('late')) item,
      ];
    }

    test('with a chunk that the page has', () async {
      for (final text in ['Answer 31 late', 'Answer 31 late and later']) {
        final host = longTurn()..replaceUpdate(31 * 3 + 2, chunk(text));
        expect(await answersWith(host, chunk(' late')), [text]);
      }
    });

    test('with a chunk that the page lacks', () async {
      expect(await answersWith(longTurn(), chunk(' late')), [
        'Answer 31\n\nlate',
      ]);
    });

    test('with a message that is sent whole again', () async {
      final host = longTurn()
        ..replaceUpdate(31 * 3 + 2, whole31('Answer 31, late'));
      expect(await answersWith(host, whole31('Answer 31, late')), [
        'Answer 31, late',
      ]);
      expect(await answersWith(longTurn(), whole31('Now late')), ['Now late']);
    });

    test('but another one with the same ID after a prompt too', () async {
      // The prompt is in what the chat loaded.
      final short = FakeHistoryHost()
        ..replaceUpdate(31 * 3 + 2, chunk('Answer', id: 'other'))
        ..replaceUpdate(34 * 3 + 2, chunk('Answer 31', id: 'again'));
      expect(await answersWith(short, chunk('late', id: 'again')), [
        'Answer 31',
        'late',
      ]);
      // It is on a page.
      final host = longTurn()
        ..replaceUpdate(30 * 3 + 2, chunk('Answer 31', id: 'again'))
        ..replaceUpdate(31 * 3 + 2, chunk('Answer', id: 'other'));
      expect(await answersWith(host, chunk('late', id: 'again')), [
        'Answer 31',
        'late',
      ]);
      // It is in what is left out.
      final text = 'x' * 50000;
      final long = longTurn(from: 25)
        ..replaceUpdate(2, chunk('Answer 31', id: 'again'))
        ..replaceUpdate(31 * 3 + 2, chunk('Answer', id: 'other'))
        ..replaceUpdate(37 * 3 + 2, chunk('37$text', id: '37'))
        ..replaceUpdate(38 * 3 + 2, chunk('38$text', id: '38'));
      expect(await answersWith(long, chunk('late', id: 'again')), [
        'Answer 31',
        'late',
      ]);
    });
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

    test('and does not take a later prompt for the first', () async {
      final host = FakeHistoryHost(turns: 300)..drop(turns: 30);
      final live = host.live(turns: 100);
      for (var turn = 200; turn < 300; turn++) {
        FakeHistoryHost.apply(live, [
          {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'answer-$turn',
            'content': {'type': 'text', 'text': 'x' * 1000},
          },
        ]);
      }
      final note = await loadAcpHandoffContext(
        FakeHistoryHost.session(live.snapshot()),
        request: host.request,
      );
      expect(host.pageRequests, isEmpty);
      expect(itemsOf(note).first, 'Missing messages');
    });

    test('and does not take the first that is listed for the first', () async {
      final host = FakeHistoryHost()..listedPrompts = 39;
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
      expect(itemsOf(note).take(2), ['Missing messages', 'Prompt 38']);
    });
  });
}
