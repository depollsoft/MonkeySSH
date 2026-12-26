import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/presentation/widgets/acp_elicitation_choices.dart';
import 'package:monkeyssh/presentation/widgets/acp_elicitation_surface.dart';

import '../helpers/tooltip_finder.dart';

AcpSessionElicitation _item(String key, Map<String, Object?> params) =>
    AcpSessionElicitation(
      requestKey: key,
      requestedAt: DateTime(2026),
      request: AcpElicitationRequest.parse(
        params,
        formSupported: true,
        urlSupported: true,
      ),
    );

AcpSessionElicitation _form({String key = 's:form'}) => _item(key, {
  'sessionId': 's',
  'mode': 'form',
  'message': 'How should I refactor?',
  'requestedSchema': {
    'type': 'object',
    'properties': {
      'strategy': {
        'type': 'string',
        'title': 'Strategy',
        'enum': ['safe', 'fast'],
      },
      'branch': {
        'type': 'string',
        'title': 'Branch',
        'default': 'refactor/payments',
      },
      'retries': {'type': 'integer', 'title': 'Retries', 'maximum': 3},
      'dryRun': {'type': 'boolean', 'title': 'Dry run', 'default': true},
    },
    'required': ['strategy'],
  },
});

AcpSessionElicitation _url(String url, {String key = 's:url'}) => _item(key, {
  'sessionId': 's',
  'mode': 'url',
  'elicitationId': 'oauth-1',
  'url': url,
  'message': 'Connect your account',
});

/// Claude Code's AskUserQuestion with two questions, as its ACP adapter
/// sends it.
AcpSessionElicitation _claudeQuestions({
  String message = 'Please answer the following questions.',
}) => _item('s:ask', {
  'sessionId': 's',
  'mode': 'form',
  'message': message,
  'requestedSchema': {
    'type': 'object',
    'properties': {
      'question_0': {
        'type': 'string',
        'title': 'Store',
        'description': 'Which session store?',
        'oneOf': [
          {
            'const': 'Redis',
            'title': 'Redis',
            'description': 'Already deployed for the queue.',
          },
          {'const': 'Postgres', 'title': 'Postgres'},
        ],
      },
      'question_0_custom': {'type': 'string', 'title': 'Other'},
      'question_1': {
        'type': 'array',
        'title': 'Platforms',
        'description': 'Which platforms first?',
        'items': {
          'anyOf': [
            {'const': 'iOS', 'title': 'iOS'},
            {'const': 'Android', 'title': 'Android'},
          ],
        },
      },
      'question_1_custom': {'type': 'string', 'title': 'Other'},
    },
  },
});

/// Codex's request_user_input with its note field.
AcpSessionElicitation _codexQuestion() => _item('s:codex', {
  'sessionId': 's',
  'mode': 'form',
  'message': 'Codex needs your input to continue.',
  'requestedSchema': {
    'type': 'object',
    'properties': {
      'migration': {
        'type': 'string',
        'title': 'How should I run the migration?',
        'description': 'Migration',
        'oneOf': [
          {'const': 'Online', 'title': 'Online'},
          {'const': 'None of the above', 'title': 'None of the above'},
        ],
      },
      'migration_note': {
        'type': 'string',
        'title': 'Additional answer or note',
        '_meta': {
          'codex': {'questionId': 'migration', 'role': 'user_note'},
        },
      },
    },
    'required': ['migration'],
  },
});

final class _Calls {
  final log = <String>[];
  final accepted = <(String, Map<String, Object?>?)>[];
  final opened = <Uri>[];
  Exception? acceptError;
  // Hold an answer or a browser launch until the test completes them.
  Completer<void>? acceptGate;
  Completer<bool>? openGate;
}

Widget _host(
  _Calls calls, {
  required List<AcpSessionElicitation> items,
  List<AcpAwaitingElicitation> awaiting = const [],
}) => MaterialApp(
  theme: FluttyTheme.dark,
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: SingleChildScrollView(
        child: AcpElicitationSurface(
          agentLabel: 'Claude Code',
          elicitations: items,
          awaiting: awaiting,
          onAccept: (key, content) async {
            await calls.acceptGate?.future;
            if (calls.acceptError case final error?) throw error;
            calls.log.add('accept:$key');
            calls.accepted.add((key, content));
          },
          onDecline: (key) async => calls.log.add('decline:$key'),
          onCancel: (key) async => calls.log.add('cancel:$key'),
          onOpenUrl: (url) async {
            calls.log.add('open');
            calls.opened.add(url);
            return await calls.openGate?.future ?? true;
          },
          onDismissAwaiting: (id) => calls.log.add('stop:$id'),
        ),
      ),
    ),
  ),
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Option rows on the page in view; the sheet keeps hidden pages mounted.
Finder _tile(String label) =>
    find.widgetWithText(AcpChoiceTile, label).hitTestable();

/// Text on the page in view.
Finder _shown(String text) => find.text(text).hitTestable();

void main() {
  testWidgets('cards show the question and answer skip or cancel', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(
      _host(calls, items: [_form(), _url('https://auth.example.com/x')]),
    );
    expect(find.text('How should I refactor?'), findsOneWidget);
    expect(find.text('Claude Code · 4 fields'), findsOneWidget);
    expect(find.text('Connect your account'), findsOneWidget);
    expect(find.text('Claude Code · link'), findsOneWidget);
    expect(find.text('auth.example.com'), findsOneWidget);

    await tester.tap(find.text('Skip'));
    await tester.pump();
    await tester.tap(findTooltip('More actions').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel request'));
    await tester.pump();
    expect(calls.log, ['decline:s:form', 'cancel:s:url']);
  });

  testWidgets('form sheet validates, pre-fills, and submits content', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_form()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();

    expect(find.text('refactor/payments'), findsOneWidget);
    expect(find.bySemanticsLabel('Strategy, required'), findsOneWidget);

    await _tap(tester, find.text('Send'));
    expect(find.text('Choose an option'), findsOneWidget);
    expect(calls.log, isEmpty);

    await _tap(tester, _tile('safe'));
    await tester.enterText(find.byType(TextField).at(1), '9');
    await _tap(tester, find.text('Send'));
    expect(find.text('Use 3 or less'), findsOneWidget);
    expect(calls.log, isEmpty);

    await tester.enterText(find.byType(TextField).at(1), '2');
    await _tap(tester, find.text('Send'));
    expect(calls.accepted.single.$1, 's:form');
    expect(calls.accepted.single.$2, {
      'strategy': 'safe',
      'branch': 'refactor/payments',
      'retries': 2,
      'dryRun': true,
    });
    expect(find.text('Send'), findsNothing);
  });

  testWidgets('yes/no questions stay unanswered until chosen and required '
      'text may be empty', (tester) async {
    final calls = _Calls();
    final form = _item('s:answers', {
      'sessionId': 's',
      'mode': 'form',
      'message': 'A few answers',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'note': {'type': 'string', 'title': 'Note'},
          'confirm': {'type': 'boolean', 'title': 'Confirm'},
          'notify': {'type': 'boolean', 'title': 'Notify'},
        },
        'required': ['note', 'confirm'],
      },
    });
    await tester.pumpWidget(_host(calls, items: [form]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    final yes = _tile('Yes');
    final no = _tile('No');
    expect(yes, findsNWidgets(2));
    expect(
      tester
          .widgetList<AcpChoiceTile>(find.byType(AcpChoiceTile))
          .where((tile) => tile.selected),
      isEmpty,
    );

    // A required yes/no needs a choice; the empty required note does not.
    await _tap(tester, find.text('Send'));
    expect(find.text('Choose yes or no'), findsOneWidget);
    expect(calls.log, isEmpty);

    await _tap(tester, no.first);
    // An optional answer can be picked and then cleared again.
    await _tap(tester, yes.last);
    await _tap(tester, yes.last);
    await _tap(tester, find.text('Send'));
    expect(calls.accepted.single.$2, {'note': '', 'confirm': false});
  });

  testWidgets('closing the sheet keeps the request and its draft', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(
      _host(
        calls,
        items: [
          _form(),
          _form(key: 's:other'),
        ],
      ),
    );
    await tester.tap(find.text('Answer').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'fix/payments');
    await tester.tap(findTooltip('Answer later'));
    await tester.pumpAndSettle();
    expect(calls.log, isEmpty);
    expect(find.text('Continue'), findsOneWidget);

    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('fix/payments'), findsOneWidget);
    await _tap(tester, find.text('Skip').last);
    expect(calls.log, ['decline:s:form']);
    expect(find.text('Send'), findsNothing);
  });

  testWidgets('Claude Code questions page, review, and send their answers', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_claudeQuestions()]));
    expect(find.text('Which session store?'), findsOneWidget);
    expect(find.text('Claude Code · 2 questions'), findsOneWidget);
    expect(find.text('Skip all'), findsOneWidget);

    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    expect(find.text('Please answer the following questions.'), findsOneWidget);
    expect(find.text('Already deployed for the queue.'), findsOneWidget);

    await _tap(tester, _tile('Redis'));
    await tester.enterText(
      find.widgetWithText(TextField, 'Add a note (optional)'),
      'Use the cache cluster',
    );
    await _tap(tester, find.text('Next'));
    expect(_shown('Which platforms first?'), findsOneWidget);
    expect(_shown('Which session store?'), findsNothing);
    await _tap(tester, _tile('Android'));
    await _tap(tester, _tile('Other'));
    await tester.enterText(
      find.widgetWithText(TextField, 'Write your answer'),
      'Linux',
    );
    final review = find.widgetWithText(FilledButton, 'Review');
    await _tap(tester, review);
    expect(_shown('Review your answers'), findsOneWidget);
    expect(_shown('Redis'), findsOneWidget);
    expect(_shown('Note: Use the cache cluster'), findsOneWidget);
    expect(_shown('Android, Linux'), findsOneWidget);

    // A review row goes back to its question, which kept its answer.
    await _tap(tester, _shown('Redis'));
    expect(tester.widget<AcpChoiceTile>(_tile('Redis')).selected, isTrue);
    await _tap(tester, find.text('Next'));
    await _tap(tester, review);
    await _tap(tester, find.text('Send answers'));
    expect(calls.accepted.single.$2, {
      'question_0': 'Redis',
      'question_0_custom': 'Use the cache cluster',
      'question_1': ['Android'],
      'question_1_custom': 'Linux',
    });
  });

  testWidgets('a Codex question needs a pick and sends its note', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_codexQuestion()]));
    expect(find.text('How should I run the migration?'), findsOneWidget);
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Add a note (optional)'),
      'Cap batches at 5k rows',
    );
    await _tap(tester, find.text('Send answer'));
    expect(find.text('Choose an option'), findsOneWidget);
    expect(calls.log, isEmpty);

    await _tap(tester, _tile('None of the above'));
    await _tap(tester, find.text('Send answer'));
    expect(calls.accepted.single.$2, {
      'migration': 'None of the above',
      'migration_note': 'Cap batches at 5k rows',
    });
  });

  testWidgets('a failed send keeps the sheet and the draft', (tester) async {
    final calls = _Calls()..acceptError = Exception('socket closed');
    await tester.pumpWidget(_host(calls, items: [_codexQuestion()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await _tap(tester, _tile('Online'));
    await _tap(tester, find.text('Send answer'));
    expect(find.text('Couldn’t send your answer. Try again.'), findsOneWidget);
    expect(tester.widget<AcpChoiceTile>(_tile('Online')).selected, isTrue);

    calls.acceptError = null;
    await _tap(tester, find.text('Send answer'));
    expect(calls.accepted.single.$2, {'migration': 'Online'});
  });

  testWidgets('number keys pick options and Enter sends', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_codexQuestion()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AcpChoiceTile>(_tile('None of the above')).selected,
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls.accepted.single.$2, {'migration': 'None of the above'});
  });

  testWidgets('Enter activates a focused control instead of sending', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_codexQuestion()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await _tap(tester, _tile('Online'));
    // Tab reaches the close button first; Enter closes rather than sends.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Send answer'), findsNothing);
    expect(calls.log, isEmpty);
  });

  testWidgets('closing during the pattern check sends nothing', (tester) async {
    final calls = _Calls();
    final slug = _item('s:slug', {
      'sessionId': 's',
      'mode': 'form',
      'message': 'Name the branch',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'slug': {'type': 'string', 'title': 'Slug', 'pattern': r'^[a-z-]+$'},
        },
      },
    });
    await tester.pumpWidget(_host(calls, items: [slug]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'fix-payments');
    await tester.tap(find.text('Send'));
    await tester.pump();
    // The check finishes while the closing sheet is still animating out.
    await tester.tap(findTooltip('Answer later'));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(calls.log, isEmpty);
  });

  testWidgets('a send that fails after the sheet closed still says so', (
    tester,
  ) async {
    final calls = _Calls()..acceptGate = Completer<void>();
    await tester.pumpWidget(_host(calls, items: [_codexQuestion()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await _tap(tester, _tile('Online'));
    await tester.tap(find.text('Send answer'));
    await tester.pump();
    await tester.tap(findTooltip('Answer later'));
    await tester.pumpAndSettle();

    calls.acceptError = Exception('socket closed');
    calls.acceptGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Couldn’t send your answer. Try again.'), findsOneWidget);
  });

  testWidgets('an accepted link is not reported as withdrawn', (tester) async {
    final calls = _Calls()..openGate = Completer<bool>();
    await tester.pumpWidget(
      _host(calls, items: [_url('https://auth.example.com/x')]),
    );
    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Open in browser'));
    await tester.pump();
    expect(calls.log, ['accept:s:url', 'open']);

    // The answered request leaves while the browser is still opening.
    await tester.pumpWidget(_host(calls, items: const []));
    await tester.pumpAndSettle();
    calls.openGate!.complete(true);
    await tester.pumpAndSettle();
    expect(find.textContaining('withdrew'), findsNothing);
  });

  testWidgets('shortcuts keep working after a page change', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_claudeQuestions()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.pumpAndSettle();
    expect(tester.widget<AcpChoiceTile>(_tile('Android')).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(calls.accepted.single.$2, {
      'question_0': 'Redis',
      'question_1': ['Android'],
    });
  });

  testWidgets('a failed link answer is not also reported as withdrawn', (
    tester,
  ) async {
    final calls = _Calls()..acceptGate = Completer<void>();
    await tester.pumpWidget(
      _host(calls, items: [_url('https://auth.example.com/x')]),
    );
    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Open in browser'));
    await tester.pump();

    // The request leaves while the answer is in flight, then the send fails.
    await tester.pumpWidget(_host(calls, items: const []));
    await tester.pump();
    calls.acceptError = Exception('socket closed');
    calls.acceptGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Couldn’t send your answer. Try again.'), findsOneWidget);
    // Snackbars queue, so look again once the first one is gone.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.textContaining('withdrew'), findsNothing);
  });

  testWidgets('a new request under a reused key replaces the old sheet', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_form()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'old/branch');

    await tester.pumpWidget(_host(calls, items: [_form()]));
    await tester.pumpAndSettle();
    expect(find.text('Send'), findsNothing);
    expect(find.text('Claude Code withdrew this request.'), findsOneWidget);

    // The new request starts from its own defaults. (Wait out the snackbar
    // covering the card first.)
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    expect(find.text('refactor/payments'), findsOneWidget);
    expect(find.text('old/branch'), findsNothing);
  });

  testWidgets('a long introduction scrolls with the first question', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(
      _host(calls, items: [_claudeQuestions(message: 'Some context. ' * 280)]),
    );
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    // The actions stay in view; the question is a scroll away.
    expect(
      find.widgetWithText(FilledButton, 'Next').hitTestable(),
      findsOneWidget,
    );
    await _tap(tester, find.widgetWithText(AcpChoiceTile, 'Redis').first);
    expect(tester.widget<AcpChoiceTile>(_tile('Redis')).selected, isTrue);
    // Later pages start with their own question.
    await _tap(tester, find.text('Next'));
    expect(_shown('Which platforms first?'), findsOneWidget);
  });

  testWidgets('URL consent shows warnings and opens only after accepting', (
    tester,
  ) async {
    final calls = _Calls();
    const url = 'http://login.xn--pple-43d.com/oauth?state=1';
    await tester.pumpWidget(_host(calls, items: [_url(url)]));
    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();

    expect(find.text('Open a page for Claude Code?'), findsOneWidget);
    expect(find.text(url, findRichText: true), findsOneWidget);
    expect(find.textContaining('Not encrypted'), findsOneWidget);
    expect(find.textContaining('Punycode'), findsOneWidget);
    final open = find.widgetWithText(FilledButton, 'Open in browser');
    expect(tester.widget<FilledButton>(open).onPressed, isNull);

    await tester.tap(find.text('I checked the address and want to open it'));
    await tester.pumpAndSettle();
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(calls.log, ['accept:s:url', 'open']);
    expect(calls.accepted.single.$2, isNull);
    expect(calls.opened.single, Uri.parse(url));
  });

  testWidgets('link consent actions stay on screen with large text', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _host(_Calls(), items: [_url('https://auth.example.com/x')]),
    );
    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final open = tester.getRect(
      find.widgetWithText(FilledButton, 'Open in browser'),
    );
    expect(open.right, lessThanOrEqualTo(390));
  });

  testWidgets('non-web URLs can only be declined', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_url('javascript:alert(1)')]));
    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();
    expect(find.textContaining('only opens web links'), findsOneWidget);
    final open = find.widgetWithText(FilledButton, 'Open in browser');
    expect(tester.widget<FilledButton>(open).onPressed, isNull);

    // Closing the consent sheet leaves the request pending.
    await tester.tap(findTooltip('Decide later'));
    await tester.pumpAndSettle();
    expect(calls.log, isEmpty);

    await tester.tap(find.text('Review link'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Decline').last);
    await tester.pumpAndSettle();
    expect(calls.log, ['decline:s:url']);
  });

  testWidgets('an agent-withdrawn request closes its sheet and says so', (
    tester,
  ) async {
    final calls = _Calls();
    await tester.pumpWidget(_host(calls, items: [_form()]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    expect(find.text('Send'), findsOneWidget);

    await tester.pumpWidget(_host(calls, items: const []));
    await tester.pumpAndSettle();
    expect(find.text('Send'), findsNothing);
    expect(find.text('Claude Code withdrew this request.'), findsOneWidget);
    expect(calls.log, isEmpty);
  });

  testWidgets('submit checks patterns off the UI isolate', (tester) async {
    final calls = _Calls();
    final slug = _item('s:slug', {
      'sessionId': 's',
      'mode': 'form',
      'message': 'Name the branch',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'slug': {'type': 'string', 'title': 'Slug', 'pattern': r'^[a-z-]+$'},
        },
        'required': ['slug'],
      },
    });
    await tester.pumpWidget(_host(calls, items: [slug]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();

    Future<void> submit(String value, bool Function() answered) async {
      await tester.enterText(find.byType(TextField), value);
      await tester.tap(find.text('Send'));
      // The pattern runs in a worker isolate, which needs real time.
      for (var i = 0; i < 1000 && !answered(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    final mismatch = find.text('Does not match the expected format');
    await submit('Not A Slug', () => mismatch.evaluate().isNotEmpty);
    expect(mismatch, findsOneWidget);
    expect(calls.log, isEmpty);

    await submit('fix-payments', () => calls.log.isNotEmpty);
    expect(calls.log, ['accept:s:slug']);
    expect(calls.accepted.single.$2, {'slug': 'fix-payments'});
  });

  testWidgets('withdrawal closes the sheet even with a date picker open', (
    tester,
  ) async {
    final calls = _Calls();
    final dated = _item('s:dated', {
      'sessionId': 's',
      'mode': 'form',
      'message': 'When should it run?',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'day': {'type': 'string', 'title': 'Day', 'format': 'date'},
        },
      },
    });
    await tester.pumpWidget(_host(calls, items: [dated]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Pick a date'));
    await tester.pumpAndSettle();
    expect(find.byType(DatePickerDialog), findsOneWidget);

    await tester.pumpWidget(_host(calls, items: const []));
    await tester.pumpAndSettle();
    // The picker on top of the sheet must not absorb the withdrawal.
    expect(find.byType(DatePickerDialog), findsNothing);
    expect(find.text('Send'), findsNothing);
    expect(calls.log, isEmpty);
  });

  testWidgets('edge-case schemas open without breaking field preconditions', (
    tester,
  ) async {
    final calls = _Calls();
    final edgy = _item('s:edgy', {
      'sessionId': 's',
      'mode': 'form',
      'message': 'Edge cases',
      'requestedSchema': {
        'type': 'object',
        'properties': {
          'day': {
            'type': 'string',
            'title': 'Day',
            'format': 'date',
            'default': '1800-01-01',
          },
          'blank': {'type': 'string', 'title': 'Blank', 'maxLength': 0},
        },
      },
    });
    await tester.pumpWidget(_host(calls, items: [edgy]));
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // A field limited to zero characters accepts no input.
    final blank = find.byType(TextField).last;
    await tester.ensureVisible(blank);
    await tester.enterText(blank, 'x');
    await tester.pump();
    expect(tester.widget<TextField>(blank).controller!.text, isEmpty);

    // A default before the calendar's range opens at its first date and
    // leaves the entered value alone.
    await tester.tap(findTooltip('Pick a date'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(DatePickerDialog), findsOneWidget);
    expect(
      tester
          .widget<DatePickerDialog>(find.byType(DatePickerDialog))
          .initialDate,
      DateTime(1900),
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('1800-01-01'), findsOneWidget);
  });

  testWidgets('an awaiting URL can be reopened or dismissed', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(
      _host(
        calls,
        items: const [],
        awaiting: [
          AcpAwaitingElicitation(
            elicitationId: 'oauth-1',
            url: 'https://auth.example.com/x',
            acceptedAt: DateTime(2026),
          ),
        ],
      ),
    );
    expect(find.text('Continue in browser'), findsOneWidget);
    expect(find.text('auth.example.com'), findsOneWidget);
    await tester.tap(find.text('Reopen'));
    await tester.pump();
    await tester.tap(findTooltip('Stop waiting'));
    await tester.pump();
    expect(calls.log, ['open', 'stop:oauth-1']);
    expect(calls.opened.single, Uri.parse('https://auth.example.com/x'));
  });
}
