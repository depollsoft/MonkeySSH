import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/sync_snapshot.dart';

void main() {
  const initial = SyncRecord({'a': 1}, {'label': 'alpha'});
  const renamed = SyncRecord({'a': 1, 'b': 1}, {'label': 'beta'});
  const removed = SyncRecord({'a': 2}, null);
  SyncLibrary merge(
    List<SyncLibrary> copies, [
    Map<String, String> choices = const {},
  ]) => mergeSyncLibraries(copies, writer: 'c', counter: 1, decisions: choices);

  test('adding an empty project field preserves existing startup history', () {
    const id = 'host:h';
    const old = {'label': 'Studio', 'tmuxSessionName': 'main'};
    final baseline = {
      'v': {'a': 1},
      'hash': syncRowHash(old),
      'hashes': syncFieldHashes(id, old),
    };
    SyncRecord capture(String? projects) => SyncRecord.capture(
      id: id,
      value: {...old, 'projectDirectories': projects},
      baseline: baseline,
      writer: 'b',
      counter: 2,
    );
    expect(capture(null).version, {'a': 1});
    final edited = capture('[{"name":"api","directory":"/api"}]');
    expect(edited.version, {'a': 1, 'b': 2});
    expect(edited.fields, {
      'label': {'a': 1},
    });
  });

  test('a stale device cannot undo an edit or resurrect a deletion', () {
    final result = merge([
      {'one': renamed, 'two': removed},
      {'one': initial, 'two': initial, 'three': initial},
    ]);
    expect(result['one']!.value, renamed.value);
    expect(result['two']!.value, isNull);
    expect(result['three']!.value, initial.value);
  });

  test('edit vs delete prompts, then all devices converge in any order', () {
    final copies = [
      {'one': removed},
      {'one': renamed},
    ];
    late final String choice;
    try {
      merge(copies);
      fail('Conflict silently resolved');
    } on SyncConflict catch (error) {
      choice = error.choices.keys.last;
    }
    final resolved = merge(copies, {'one': choice});
    expect(resolved['one']!.value, renamed.value);
    for (final order in [
      [...copies, resolved],
      [resolved, ...copies.reversed],
    ]) {
      expect(merge(order)['one']!.value, renamed.value);
    }
    expect(
      () => merge(
        [
          ...copies,
          {
            'one': const SyncRecord({'d': 1}, {'label': 'later'}),
          },
        ],
        {'one': choice},
      ),
      throwsA(isA<SyncConflict>()),
    );
  });

  test('independent identical edits join histories without a conflict', () {
    final merged = merge([
      {'one': initial},
      {
        'one': SyncRecord(const {'b': 1}, initial.value),
      },
    ]);
    expect(merged['one']!.version, {'a': 1, 'b': 1});
  });

  test('a field choice survives unrelated edits but expires on a new disputed value', () {
    const left = SyncRecord(
      {'a': 2},
      {'label': 'phone', 'notes': null},
      fields: {
        'notes': {'a': 1},
      },
    );
    SyncRecord right(int n, String label) => SyncRecord(
      {'a': 1, 'b': n},
      {'label': label, 'notes': n == 1 ? null : 'tablet note'},
      fields: {
        'label': {'a': 1, 'b': label == 'tablet' ? 1 : n},
      },
    );
    SyncLibrary attempt(SyncRecord r, Map<String, String> choices) => merge([
      {'host:h': left},
      {'host:h': r},
    ], choices);
    late final Map<String, String> choices;
    try {
      attempt(right(1, 'tablet'), {});
      fail('Expected a label conflict');
    } on SyncConflict catch (issue) {
      choices = {issue.id: issue.choices.keys.first};
    }
    expect(attempt(right(2, 'tablet'), choices)['host:h']!.value, {
      'label': 'phone',
      'notes': 'tablet note',
    });
    expect(
      () => attempt(right(3, 'newer'), choices),
      throwsA(isA<SyncConflict>()),
    );
  });

  test('legacy records and edits without a baseline use whole-row history', () {
    final legacy = SyncRecord.fromJson({
      'version': {'a': 1},
      'value': {'label': 'old', 'notes': 'old'},
    });
    expect(legacy.fields, isEmpty);
    final changed = SyncRecord.capture(
      id: 'host:h',
      value: {'label': 'new', 'notes': 'old'},
      baseline: {'v': legacy.version, 'hash': 'previous'},
      writer: 'b',
      counter: 2,
    );
    expect(changed.version, {'a': 1, 'b': 2});
    expect(changed.fields, isEmpty);
    expect(
      () => merge([
        {'host:h': changed},
        {
          'host:h': const SyncRecord(
            {'a': 2},
            {'label': 'old', 'notes': 'new'},
          ),
        },
      ]),
      throwsA(isA<SyncConflict>()),
    );
  });

  test('oversized libraries fail with an actionable size error', () async {
    final cipher = SyncCipher(SecretKeyData.random(length: 32));
    await expectLater(
      cipher.seal('test', {
        'one': SyncRecord(const {'a': 1}, {'notes': 'x' * SyncCipher.maxBytes}),
      }),
      throwsA(isA<SyncSizeLimitExceeded>()),
    );
  });

  test(
    'conflict choices show the disputed text but exclude credential values',
    () {
      for (final field in [
        'notes',
        'command',
        'password',
        'privateKey',
        'passphrase',
      ]) {
        SyncLibrary copy(String device) => {
          'host:test': SyncRecord(
            {device: 1},
            {'label': 'same', field: 'value-$device'},
          ),
        };
        try {
          merge([copy('alpha'), copy('beta')]);
          fail('Expected a conflict');
        } on SyncConflict catch (issue) {
          final labels = issue.choices.values.join();
          for (final side in ['alpha', 'beta']) {
            expect(
              labels,
              ['notes', 'command'].contains(field)
                  ? contains('value-$side')
                  : isNot(contains('value-$side')),
            );
          }
        }
      }
    },
  );

  test('rejects a field claiming a change beyond its record history', () {
    expect(
      () => SyncRecord.fromJson({
        'version': {'a': 1},
        'value': {'label': 'edited'},
        'fields': {
          'label': {'a': 2},
        },
      }),
      throwsFormatException,
    );
  });

  test(
    'a fresh nonce and authentication bind every byte to its revision',
    () async {
      final key = SecretKeyData.random(length: 32);
      final cipher = SyncCipher(key);
      final copy = SyncCipher(key);
      const records = {'one': initial};
      final first = await cipher.seal('r1', records);
      final second = await cipher.seal('r1', records);
      expect(first, isNot(equals(second)));
      expect(latin1.decode(first), isNot(contains('alpha')));
      expect((await copy.open('r1', first))['one']!.value, initial.value);
      final authError = throwsA(isA<SecretBoxAuthenticationError>());
      await expectLater(copy.open('r2', first), authError);
      await expectLater(
        SyncCipher(SecretKeyData.random(length: 32)).open('r1', first),
        authError,
      );
      for (final index in [0, 13, first.length - 1]) {
        final corrupt = Uint8List.fromList(first);
        corrupt[index] ^= 1;
        await expectLater(copy.open('r1', corrupt), authError);
      }

      await expectLater(copy.open('r1', Uint8List(27)), throwsFormatException);
    },
  );
}
