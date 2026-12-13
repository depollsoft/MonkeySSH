/// Claude Code's AskUserQuestion with one choice and a custom answer.
const claudeStoreQuestion = <String, Object?>{
  'mode': 'form',
  'message': 'Which store?',
  'requestedSchema': {
    'type': 'object',
    'properties': {
      'question_0': {
        'type': 'string',
        'title': 'Sessions',
        'oneOf': [
          {'const': 'Redis', 'title': 'Redis'},
          {'const': 'Postgres', 'title': 'Postgres'},
        ],
      },
      'question_0_custom': {'type': 'string', 'title': 'Other'},
    },
    'required': <String>[],
  },
};

/// Codex's request_user_input with a linked note field.
const codexMigrationQuestion = <String, Object?>{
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
};
