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
