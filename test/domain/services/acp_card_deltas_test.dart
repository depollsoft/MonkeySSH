import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/acp_card_deltas.dart';

Uint8List _bytes(String text) => utf8.encode(text);

String _sum(String text) =>
    getCrc32(_bytes(text)).toRadixString(16).padLeft(8, '0');

/// A frame of the card after the mark, as the bridge writes it whole.
String _frame(int sequence, String text) =>
    '{"version":1,"type":"output","sequence":$sequence,"data":{"text":"$text"}}';

String _marked(int slot, int sequence, String frame) =>
    '{"card":{"slot":$slot,"sequence":$sequence},${frame.substring(1)}';

String _change({
  required Object? parts,
  required String makes,
  Object? slot = 0,
  Object? base = 7,
  Object? sequence = 8,
  String? sum,
}) => jsonEncode({
  'card': {
    'slot': slot,
    'sequence': sequence,
    'base': base,
    'sum': sum ?? _sum(makes),
    'parts': parts,
  },
  'version': 1,
  'type': 'output',
  'data': {'method': 'session/update'},
});

void main() {
  test('restores the frames that the bridge took apart', () {
    // Written by TestAcpCardDeltasRestoreEveryFrame in remote/monkeymux: the
    // SHA-256 of what each frame has to become, and the frame as it was sent.
    final lines = File('remote/monkeymux/testdata/acp_card_deltas.txt')
        .readAsLinesSync();
    final cards = AcpCardLines();
    final asText = AcpCardLines();
    var marked = 0;
    for (final (index, line) in lines.indexed) {
      final frame = line.substring(65);
      final restored = cards.restore(_bytes(frame));
      expect(
        '${sha256.convert(restored!)}',
        line.substring(0, 64),
        reason: 'frame $index: $frame',
      );
      expect(asText.restoreText(frame), utf8.decode(restored));
      if (frame.startsWith('{"card":')) marked += 1;
    }
    expect(lines, hasLength(40));
    expect(marked, greaterThan(25));
    expect(cards.restoredCount, greaterThan(15));
  });

  test('leaves a frame without a mark as it is', () {
    final cards = AcpCardLines();
    for (final text in [
      _frame(1, r'a \"card\":{\"slot\":0,\"sequence\":1} in the text'),
      '{}',
      '',
      '{"card"',
      'not JSON',
    ]) {
      final frame = _bytes(text);
      expect(cards.restore(frame), same(frame));
      expect(cards.restoreText(text), same(text));
    }
  });

  group('with a card in a slot', () {
    late AcpCardLines cards;
    final base = _frame(7, 'compiled é');
    final next = _frame(8, 'compiled é and tested');
    // From the frame in the slot: up to its sequence, and up to its text's end.
    final start = _bytes(base.substring(0, base.indexOf('7'))).length;
    final text = _bytes(base).length - '"}}'.length;
    final parts = [
      0,
      start,
      '8',
      start + 1,
      text - start - 1,
      ' and tested"}}',
    ];

    setUp(() {
      cards = AcpCardLines();
      expect(utf8.decode(cards.restore(_bytes(_marked(0, 7, base)))!), base);
    });

    test('puts the next one together, and that is the one to build on', () {
      final change = _bytes(_change(parts: parts, makes: next));
      expect(utf8.decode(cards.restore(change)!), next);
      expect(cards.restoredCount, 1);
      expect(cards.restore(change), isNull);
      final again = _change(
        parts: [0, _bytes(next).length],
        makes: next,
        base: 8,
        sequence: 9,
      );
      expect(utf8.decode(cards.restore(_bytes(again))!), next);
    });

    test('keeps what MonkeyMux put before the mark out of the slot', () {
      for (final (frame, want) in [
        (_marked(0, 7, base), base),
        (_change(parts: parts, makes: next), next),
      ]) {
        final held = '{"heldMs":61000,${frame.substring(1)}';
        final restored = '{"heldMs":61000,${want.substring(1)}';
        expect(utf8.decode(cards.restore(_bytes(held))!), restored);
      }
      final after = _change(
        parts: [0, _bytes(next).length],
        makes: next,
        base: 8,
        sequence: 9,
      );
      expect(cards.restoreText(after), next);
    });

    final length = _bytes(base).length;
    for (final MapEntry(key: name, value: frame) in {
      'builds on another sequence': _change(parts: parts, makes: next, base: 6),
      'builds on no sequence': _change(parts: parts, makes: next, base: null),
      'is for an empty slot': _change(parts: parts, makes: next, slot: 1),
      'is for a slot too far': _change(parts: parts, makes: next, slot: 8),
      'is for a slot below zero': _change(parts: parts, makes: next, slot: -1),
      'has no slot': _change(parts: parts, makes: next, slot: null),
      'has no sequence': _change(parts: parts, makes: next, sequence: null),
      'has another sum': _change(parts: parts, makes: base),
      'has no sum': _change(parts: parts, makes: next, sum: ''),
      'has a range past the end': _change(parts: [1, length], makes: next),
      'has a range before the start': _change(parts: [-1, 5], makes: next),
      'has a range of less than nothing': _change(parts: [5, -1], makes: next),
      'has a range that overflows': _change(
        parts: [1, 0x7fffffffffffffff],
        makes: next,
      ),
      'has half a range': _change(parts: [0], makes: next),
      'has a range that ends in text': _change(parts: [0, 'x'], makes: next),
      'has other parts': _change(parts: [true, 1], makes: next),
      'has a mark that is no object': '{"card":[1],"version":1}',
      'ends in its mark': '{"card":{"slot":0,"sequence":8}',
      'is cut off': _change(parts: parts, makes: next).substring(0, 90),
      'grows past the limit': _change(
        parts: [
          for (var i = 0; i <= 128 * 1024 ~/ length; i++) ...[0, length],
        ],
        makes: base * (128 * 1024 ~/ length + 1),
      ),
      'is whole and past the limit': _marked(0, 8, _frame(8, 'x' * 128 * 1024)),
    }.entries) {
      test('refuses a frame that $name', () {
        expect(cards.restore(_bytes(frame)), isNull);
        expect(cards.restoreText(frame), isNull);
        expect(cards.restoredCount, 0);
        // It changed nothing.
        final change = _bytes(_change(parts: parts, makes: next));
        expect(utf8.decode(cards.restore(change)!), next);
      });
    }
  });
}
