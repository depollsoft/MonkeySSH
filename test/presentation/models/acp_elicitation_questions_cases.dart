// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_elicitation_questions.dart';
import 'package:monkeyssh/presentation/models/acp_elicitation_draft.dart';

AcpFormElicitation _form(
  Map<String, Object?> properties, {
  String message = 'Please answer the following questions.',
  List<String> required = const [],
}) => AcpElicitationRequest.parse(
  {
    'sessionId': 's',
    'mode': 'form',
    'message': message,
    'requestedSchema': {
      'type': 'object',
      'properties': properties,
      'required': required,
    },
  },
  formSupported: true,
  urlSupported: false,
) as AcpFormElicitation;

Map<String, Object?> _oneOf(List<String> values) => {
  'oneOf': [
    for (final value in values) {'const': value, 'title': value},
  ],
};

const _custom = {'type': 'string', 'title': 'Other'};

/// Claude Code's AskUserQuestion with one question.
AcpFormElicitation _claudeSingle() => _form(message: 'Which store?', {
  'question_0': {
    'type': 'string',
    'title': 'Sessions',
    ..._oneOf(['Redis', 'Postgres']),
  },
  'question_0_custom': _custom,
});

/// Claude Code's AskUserQuestion with two questions.
AcpFormElicitation _claudeMulti() => _form({
  'question_0': {
    'type': 'string',
    'title': 'Auth',
    'description': 'How should users sign in?',
    ..._oneOf(['Passkeys', 'OAuth']),
  },
  'question_0_custom': _custom,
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
  'question_1_custom': _custom,
});

/// Codex's request_user_input.
AcpFormElicitation _codex() => _form(
  message: 'Codex needs your input to continue.',
  required: ['migration'],
  {
    'migration': {
      'type': 'string',
      'title': 'How should I run the migration?',
      'description': 'Migration',
      ..._oneOf(['Online', 'None of the above']),
    },
    'migration_note': {
      'type': 'string',
      'title': 'Additional answer or note',
      '_meta': {
        'codex': {'questionId': 'migration', 'role': 'user_note'},
      },
    },
  },
);

/// Registers tests from acp_elicitation_questions_test.dart.
void registerAcpElicitationQuestionsTests() {
  group('acp elicitation questions', () {
    test(
      'submitted replies keep prompts, labels, custom choices and notes',
      () {
        final questionnaire = AcpElicitationQuestionnaire.of(_claudeMulti());
        expect(
          questionnaire.answers({
            'question_1': ['Android', 'iOS'],
            'question_1_custom': 'Web',
            'question_0': 'Passkeys',
            'question_0_custom': 'Keep OAuth for existing accounts.',
          }),
          [
            (
              question: 'How should users sign in?',
              answer: 'Passkeys',
              note: 'Keep OAuth for existing accounts.',
            ),
            (
              question: 'Which platforms first?',
              answer: 'iOS, Android, Web',
              note: null,
            ),
          ],
        );
        expect(questionnaire.answers({'question_0_custom': 'Email link'}), [
          (
            question: 'How should users sign in?',
            answer: 'Email link',
            note: null,
          ),
        ]);
      },
    );

    test('resolves choice IDs and keeps false, zero and free text', () {
      final form = _form({
        'env': {
          'type': 'string',
          'title': 'Where?',
          'oneOf': [
            {'const': 'stg', 'title': 'Staging'},
          ],
        },
        'repeat': {'type': 'integer', 'title': 'Retries'},
        'logs': {'type': 'boolean', 'title': 'Verbose logs?'},
        'comment': {'type': 'string', 'title': 'Comments'},
        'skip': {'type': 'string', 'title': 'Optional'},
      });
      expect(
        AcpElicitationQuestionnaire.of(form).answers({
          'env': 'stg',
          'repeat': 0,
          'logs': false,
          'comment': 'Line one\nLine two',
        }),
        [
          (question: 'Where?', answer: 'Staging', note: null),
          (question: 'Retries', answer: '0', note: null),
          (question: 'Verbose logs?', answer: 'No', note: null),
          (question: 'Comments', answer: 'Line one\nLine two', note: null),
        ],
      );
    });

    test('a single Claude Code question asks the message', () {
      final questions = AcpElicitationQuestionnaire.of(_claudeSingle());
      expect(questions.layout, AcpElicitationLayout.single);
      expect(questions.intro, isNull);
      final question = questions.questions.single;
      expect(question.prompt, 'Which store?');
      expect(question.tag, 'Sessions');
      expect(question.companion?.name, 'question_0_custom');
      expect(question.companionRole, AcpCompanionRole.otherOrNote);
    });

    test('several Claude Code questions page with headers as tags', () {
      final questions = AcpElicitationQuestionnaire.of(_claudeMulti());
      expect(questions.layout, AcpElicitationLayout.paged);
      expect(questions.intro, 'Please answer the following questions.');
      expect(questions.questions.map((q) => (q.prompt, q.tag)), [
        ('How should users sign in?', 'Auth'),
        ('Which platforms first?', 'Platforms'),
      ]);
      expect(questions.questions.map((q) => q.companionRole), [
        AcpCompanionRole.otherOrNote,
        AcpCompanionRole.otherAnswer,
      ]);
    });

    test('an explicit empty choice is distinct from an omitted field', () {
      final questions = AcpElicitationQuestionnaire.of(_claudeMulti());
      expect(questions.answers({}), isEmpty);
      expect(questions.answers({'question_1': <String>[]}), [
        (
          question: 'Which platforms first?',
          answer: 'None selected',
          note: null,
        ),
      ]);
    });

    test('a Codex question keeps its title and takes its note field', () {
      final questions = AcpElicitationQuestionnaire.of(_codex());
      expect(questions.layout, AcpElicitationLayout.single);
      expect(questions.intro, 'Codex needs your input to continue.');
      final question = questions.questions.single;
      expect(question.prompt, 'How should I run the migration?');
      expect(question.tag, 'Migration');
      expect(question.companionRole, AcpCompanionRole.note);
    });

    test('a note linked through _meta stays a note', () {
      final questions = AcpElicitationQuestionnaire.of(
        _form({
          'scope': {
            'type': 'array',
            'title': 'Which packages should I touch?',
            'items': {
              'anyOf': [
                {'const': 'app', 'title': 'app'},
              ],
            },
          },
          'scope_note': {
            'type': 'string',
            '_meta': {
              'codex': {'questionId': 'scope', 'role': 'user_note'},
            },
          },
        }),
      );
      expect(questions.questions.single.companionRole, AcpCompanionRole.note);
    });

    test('other forms keep one field per row', () {
      final questions = AcpElicitationQuestionnaire.of(
        _form({
          'mode': {
            'type': 'string',
            'title': 'Mode',
            ..._oneOf(['a', 'b']),
          },
          // Only Claude Code's own question_N naming pairs by suffix.
          'mode_custom': {'type': 'string', 'title': 'Custom mode'},
        }),
      );
      expect(questions.layout, AcpElicitationLayout.form);
      expect(questions.questions.map((q) => q.prompt), ['Mode', 'Custom mode']);
    });

    test('an "Other" answer replaces the pick and becomes a note after', () {
      final draft = AcpElicitationDraft(_claudeSingle());
      addTearDown(draft.release);
      final question = draft.questionnaire.questions.single;
      draft.setOther(question, chosen: true);
      draft.controllerFor('question_0_custom').text = 'Valkey';
      expect(draft.content(), {'question_0_custom': 'Valkey'});
      expect(draft.summarize(question).answer, 'Valkey');

      draft.choose(question, 'Redis');
      expect(draft.isOtherChosen(question), isFalse);
      expect(draft.companionIsNote(question), isTrue);
      expect(draft.content(), {
        'question_0': 'Redis',
        'question_0_custom': 'Valkey',
      });
      final summary = draft.summarize(question);
      expect((summary.answer, summary.note), ('Redis', 'Valkey'));

      // Picking the same option again clears an optional choice, and the
      // note goes with it.
      draft.choose(question, 'Redis');
      expect(draft.content(), isEmpty);
      expect(draft.summarize(question).answer, isNull);
    });

    test('a multi-select "Other" answer joins the picks', () {
      final draft = AcpElicitationDraft(_claudeMulti());
      addTearDown(draft.release);
      final platforms = draft.questionnaire.questions[1];
      draft
        ..toggleOption(platforms, 'Android')
        ..toggleOption(platforms, 'iOS')
        ..setOther(platforms, chosen: true);
      draft.controllerFor('question_1_custom').text = 'Linux';
      expect(draft.content(), {
        'question_1': ['iOS', 'Android'],
        'question_1_custom': 'Linux',
      });
      expect(draft.summarize(platforms).answer, 'iOS, Android, Linux');

      draft.setOther(platforms, chosen: false);
      expect(draft.content(), {
        'question_1': ['iOS', 'Android'],
      });
    });

    test('default "other" answers start chosen and are sent', () {
      final draft = AcpElicitationDraft(
        _form({
          'question_0': {
            'type': 'array',
            'title': 'Platforms',
            'description': 'Which platforms?',
            'items': {
              'anyOf': [
                {'const': 'iOS', 'title': 'iOS'},
              ],
            },
            'default': ['iOS'],
          },
          'question_0_custom': {..._custom, 'default': 'Linux'},
          'question_1': {
            'type': 'string',
            'title': 'Store',
            'description': 'Which store?',
            ..._oneOf(['Redis']),
            'default': 'Redis',
          },
          'question_1_custom': {..._custom, 'default': 'Use the cluster'},
        }),
      );
      addTearDown(draft.release);
      final [platforms, store] = draft.questionnaire.questions;
      expect(draft.isOtherChosen(platforms), isTrue);
      // Beside a default pick, the default text is a note.
      expect(draft.isOtherChosen(store), isFalse);
      expect(draft.content(), {
        'question_0': ['iOS'],
        'question_0_custom': 'Linux',
        'question_1': 'Redis',
        'question_1_custom': 'Use the cluster',
      });
    });

    test('a required choice must be picked and its note travels with it', () {
      final draft = AcpElicitationDraft(_codex());
      addTearDown(draft.release);
      final question = draft.questionnaire.questions.single;
      draft.controllerFor('migration_note').text = 'Cap batches at 5k';
      expect(draft.errors(), {'migration': 'Choose an option'});
      expect(draft.visibleError('migration'), isNull);
      draft.markSendAttempted();
      expect(draft.visibleError('migration'), 'Choose an option');
      expect(draft.firstInvalidQuestion(), 0);

      draft.choose(question, 'None of the above');
      expect(draft.errors(), isEmpty);
      expect(draft.content(), {
        'migration': 'None of the above',
        'migration_note': 'Cap batches at 5k',
      });
    });

    test('a selection limit names one option in the singular', () {
      String? error(Map<String, Object?> limits, List<String> picks) {
        final draft = AcpElicitationDraft(
          _form(
            required: ['targets'],
            {
              'targets': {
                'type': 'array',
                'title': 'Targets',
                'items': {
                  'anyOf': [
                    for (final value in ['iOS', 'Android', 'Linux'])
                      {'const': value, 'title': value},
                  ],
                },
                'default': picks,
                ...limits,
              },
            },
          ),
        );
        addTearDown(draft.release);
        return draft.errors()['targets'];
      }

      const all = ['iOS', 'Android', 'Linux'];
      expect(error({'minItems': 1}, []), 'Choose at least 1 option');
      expect(error({'minItems': 2}, []), 'Choose at least 2 options');
      expect(error({'maxItems': 1}, all), 'Choose up to 1 option');
      expect(error({'maxItems': 2}, all), 'Choose up to 2 options');
    });

    test('controllers outlive a release until the sheet lets go', () {
      final draft = AcpElicitationDraft(_claudeSingle())..hold();
      final controller = draft.controllerFor('question_0_custom');
      draft.release();
      controller.text = 'still alive';
      expect(draft.isStarted, isTrue);
      draft.unhold();
      expect(() => controller.text = 'gone', throwsFlutterError);
    });
  });
}
