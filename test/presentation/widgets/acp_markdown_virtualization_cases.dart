// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_data_images.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_virtualization.dart';

/// Registers tests from acp_markdown_virtualization_test.dart.
void registerPresentationWidgetsAcpMarkdownVirtualizationTests() {
  group('acp_markdown_virtualization', () {
    test('keeps short Markdown as one unchanged segment', () {
      const source = 'A short **response**.';

      final chunks = splitAcpMarkdownForVirtualizationIncremental(source)
          .chunks;

      expect(chunks, [source]);
    });

    test('bounds long prose without dropping or reordering content', () {
      final source = List.generate(
        1200,
        (index) =>
            'Paragraph $index with enough text to exercise segmentation.',
      ).join('\n\n');

      final chunks = splitAcpMarkdownForVirtualizationIncremental(source)
          .chunks;

      expect(chunks.length, greaterThan(1));
      expect(
        chunks.every((chunk) => chunk.length <= kAcpMarkdownVirtualChunkChars),
        isTrue,
      );
      expect(chunks.join(), source);
    });

    test('normalizes and keeps a wrapped inline data image atomic', () {
      final payload = List.filled(9000, 'A').join();
      final wrappedPayload = payload.replaceAllMapped(
        RegExp('.{1,72}'),
        (match) => '${match.group(0)}\n',
      );
      final source =
          'before\n\n![diagram](data:image/\npng;base64,$wrappedPayload)\n\nafter';

      final chunks = splitAcpMarkdownForVirtualizationIncremental(
        source,
        targetChars: 1024,
      ).chunks;

      final imageChunks = chunks.where((chunk) => chunk.contains('![diagram]'));
      expect(imageChunks, hasLength(1));
      expect(imageChunks.single.length, greaterThan(1024));
      expect(imageChunks.single, isNot(contains('image/\npng')));
      expect(imageChunks.single, isNot(contains('\nAAAA')));
      expect(chunks.join(), contains('data:image/png;base64,$payload'));
      expect(chunks.join(), startsWith('before'));
      expect(chunks.join(), endsWith('after'));
    });

    test('returns normalized data-image Markdown by identity', () {
      final payload = List.filled(9000, 'A').join();
      final source = '![diagram](data:image/png;base64,$payload)';

      expect(identical(normalizeAcpMarkdownDataImages(source), source), isTrue);
    });

    test('leaves wrapped data-image syntax unchanged inside code fences', () {
      const source =
          '```text\n'
          '![literal](data:image/\npng;base64,AAAA\nBBBB)\n'
          '```\n';

      expect(normalizeAcpMarkdownDataImages(source), source);
    });

    for (final marker in ['```', '~~~']) {
      test(
        'a longer $marker closing fence ends code before the next prompt segment',
        () {
          final source =
              '${marker}text\nexample\n$marker${marker[0]}\n**More prose**';
          final chunks = splitAcpPromptForVirtualization(
            source,
            targetChars: 22,
          ).chunks;
          expect(chunks.last, '**More prose**');
          expect(chunks.join(), source);
        },
      );
    }

    for (final inline in [
      '[the docs](a.md)',
      '[the\ndocs](a.md)',
      '[the\ndocs](path/guide(a).md "Guide")',
      '**very important**',
      '_more detail_',
      '`one command`',
      '~~remove this~~',
      '![a diagram](diagram.png)',
      '**see [the docs](a.md)**',
    ]) {
      final label = inline.replaceAll('\n', r'\n');
      test('inline prompt boundary keeps $label intact', () {
        final prefix = '${'x' * 2040} ';
        final source = '$prefix$inline';
        final split = splitAcpPromptForVirtualization(source);
        expect(split.chunks, [prefix, inline]);
        expect(split.sourceStarts, [0, prefix.length]);
      });
    }

    test('a streamed link can finish beyond a previous newline break', () {
      final prefix = '${'paragraph\n' * 10}${'x' * 26} [the\ndoc';
      final first = splitAcpMarkdownForVirtualizationIncremental(
        prefix,
        targetChars: 32,
      );
      final source = '${prefix}s](a.md)';
      final next = splitAcpMarkdownForVirtualizationIncremental(
        source,
        previous: first,
        targetChars: 32,
      );
      expect(
        next.chunks,
        splitAcpMarkdownForVirtualizationIncremental(
          source,
          targetChars: 32,
        ).chunks,
      );
      expect(next.chunks.last, '[the\ndocs](a.md)');
      expect(next.sourceStarts.last, source.indexOf('[the'));
    });

    test('keeps nested links inside oversized emphasis together', () {
      final prefix = '**${'x' * 2038} ';
      for (final link in ['[the docs](a.md)', '[the\ndocs](a.md)']) {
        final suffix = '$link more text**';
        final split = splitAcpPromptForVirtualization('$prefix$suffix');
        expect(split.chunks, [prefix, suffix]);
        expect(split.sourceStarts, [0, prefix.length]);
      }
    });

    test('bounded oversized inline spans always make progress', () {
      final source = '**${'long ' * 2000}**';
      final split = splitAcpPromptForVirtualization(source);
      expect(split.chunks.join(), source);
      expect(
        split.chunks.every(
          (s) => s.isNotEmpty && s.length <= kAcpTextVirtualChunkChars,
        ),
        isTrue,
      );
    });

    test(
      'image normalization respects outer fence length and closing rules',
      () {
        const image = '![literal](data:image/\npng;base64,AAAA\nBBBB)';
        const fenced = '~~~~text\n~~~\n~~~~info\n$image\n~~~~~\n';
        expect(
          normalizeAcpMarkdownDataImages('$fenced$image'),
          '$fenced![literal](data:image/png;base64,AAAABBBB)',
        );
      },
    );

    test('bounds long literal text without changing pasted diagnostics', () {
      final source = List.generate(
        1200,
        (index) => 'diagnostic $index: state, timing, and stack details',
      ).join('\n');

      final chunks = splitAcpPromptForVirtualization(source).chunks;

      expect(chunks.length, greaterThan(1));
      expect(
        chunks.every((chunk) => chunk.length <= kAcpTextVirtualChunkChars),
        isTrue,
      );
      expect(chunks.join(), source);
    });

    for (final (payload, budget) in [
      (
        List.generate(1200, (index) => 'print($index);').join('\n'),
        kAcpMarkdownVirtualChunkChars,
      ),
      ('x' * 9000, kAcpMarkdownVirtualChunkChars),
      ('x' * 25, 32),
      ('🙂' * 12, 1),
      ('🙂' * 12, 9),
      ('x' * 12, 4),
    ]) {
      test(
        'splits fenced line of ${payload.length} units at budget $budget',
        () {
          final chunks = splitAcpMarkdownForVirtualizationIncremental(
            '```dart\n$payload\n```${payload.contains('\n') ? '\n' : ''}',
            targetChars: budget,
          ).chunks;

          expect(chunks.length, greaterThan(1));
          final recovered = StringBuffer();
          for (final chunk in chunks) {
            expect(chunk, startsWith('```dart\n'));
            expect(chunk.trimRight(), endsWith('```'));
            final code = chunk.substring(8, chunk.lastIndexOf('\n```'));
            expect(code, isNotEmpty);
            expect(
              chunk.runes.any((rune) => rune >= 0xD800 && rune <= 0xDFFF),
              isFalse,
            );
            expect(chunk.length, lessThanOrEqualTo(budget + 14));
            recovered.write(code);
          }
          if (!payload.contains('\n')) expect(recovered.toString(), payload);
        },
      );
    }

    test(
      'tiny budgets preserve complete code points in replies and prompts',
      () {
        const source = '🙂🙂x';
        for (final chunks in [
          splitAcpMarkdownForVirtualizationIncremental(
            source,
            targetChars: 1,
          ).chunks,
          splitAcpPromptForVirtualization(source, targetChars: 1).chunks,
        ]) {
          expect(chunks, ['🙂', '🙂', 'x']);
        }
      },
    );

    test('splits one giant line without breaking surrogate pairs', () {
      final source = List.filled(10000, '🙂 word').join(' ');

      final chunks = splitAcpMarkdownForVirtualizationIncremental(source)
          .chunks;

      expect(chunks.length, greaterThan(1));
      expect(chunks.join(), source);
      for (final chunk in chunks) {
        expect(chunk.runes.toList(), isNotEmpty);
      }
    });

    test('incremental splitting matches full splitting across streaming appends and fences', () {
      const budget = 160;
      final parts = <String>[
        'Intro paragraph line one.\nLine two of prose.\n\n',
        '```dart\n',
        for (var i = 0; i < 12; i++) 'final value$i = $i * 42;\n',
        '```\n\nTrailing prose without newline yet',
        ' continued on the same line.\n',
        'Another paragraph after the fence.\n' * 6,
        '~~~\n',
        for (var i = 0; i < 8; i++) 'tilde block row $i\n',
        '~~~\nDone.',
      ];

      final buffer = StringBuffer();
      AcpMarkdownVirtualSplitState? state;
      for (final delta in parts) {
        buffer.write(delta);
        final source = buffer.toString();
        state = splitAcpMarkdownForVirtualizationIncremental(
          source,
          previous: state,
          targetChars: budget,
        );
        final expected = splitAcpMarkdownForVirtualizationIncremental(
          source,
          targetChars: budget,
        );
        expect(state.chunks, equals(expected.chunks));
        expect(state.sourceStarts, equals(expected.sourceStarts));
      }

      // Non-append edit must cleanly fall back to full splitting.
      final replaced = 'Edited prefix\n$buffer';
      final fallback = splitAcpMarkdownForVirtualizationIncremental(
        replaced,
        previous: state,
        targetChars: budget,
      );
      final expectedFallback = splitAcpMarkdownForVirtualizationIncremental(
        replaced,
        targetChars: budget,
      );
      expect(fallback.chunks, equals(expectedFallback.chunks));
      expect(fallback.sourceStarts, equals(expectedFallback.sourceStarts));
    });

    test(
      'incremental splitting detects a data:image/ marker split across updates',
      () {
        const budget = 160;
        final prefix = '${'Line of prose before image.\n' * 12}![img](data:ima';
        final full = '${prefix}ge/png;base64,QUJD\nRA==)\nAfter image.\n';

        final first = splitAcpMarkdownForVirtualizationIncremental(
          prefix,
          targetChars: budget,
        );
        expect(first.safeChunkCount, greaterThan(0));

        final second = splitAcpMarkdownForVirtualizationIncremental(
          full,
          previous: first,
          targetChars: budget,
        );
        final expected = splitAcpMarkdownForVirtualizationIncremental(
          full,
          targetChars: budget,
        );
        expect(second.chunks, equals(expected.chunks));
        expect(second.sourceStarts, equals(expected.sourceStarts));
      },
    );

    test('summarizes line count, UTF-8 bytes, and bounded preview for large user text', () {
      expect(acpUserTextLineCount(''), 0);
      expect(acpUserTextLineCount('one line'), 1);
      expect(acpUserTextLineCount('a\nb\n'), 2);
      expect(acpUserTextLineCount('a\nb'), 2);

      const sample = 'héllo 🙂\nsecond line';
      expect(acpTextUtf8ByteLength(sample), utf8.encode(sample).length);

      expect(shouldCollapseAcpUserText('short\ntext'), isFalse);
      expect(
        shouldCollapseAcpUserText(
          List.generate(kAcpLargePasteThresholdLines, (i) => 'l$i').join('\n'),
        ),
        isTrue,
      );
      expect(
        shouldCollapseAcpUserText('x' * kAcpLargePasteThresholdChars),
        isTrue,
      );

      const withLeadingBlanks =
          '\n  \n\t\nfirst real\nsecond real\nthird real\nfourth real\nfifth real';
      expect(
        acpUserTextPreview(withLeadingBlanks),
        'first real\nsecond real\nthird real\nfourth real',
      );
      final emojiRun = '🙂' * 20;
      final clipped = acpUserTextPreview(emojiRun, maxChars: 5);
      expect(clipped, '🙂🙂');
    });

    test('prompt previews keep labels, list boundaries and literal code', () {
      expect(
        acpUserTextPreview(
          '# Check **these**\n- `foo_bar`\n- [ref](a.md)\n- ![chart](a.png)',
        ),
        'Check these\nfoo_bar\nref\nchart',
      );
      expect(acpUserTextPreview('```text\n**literal**\n```'), '**literal**');
      expect(
        acpUserTextPreview('![diagram](data:image/png;base64,${'A' * 1000})'),
        'diagram',
      );
    });

    test('acpUserTextPreview stays bounded on a large single-line paste', () {
      final hugeSingleLine = 'a' * (5 * 1024 * 1024);
      // Warm up once before timing repeated preview builds.
      expect(acpUserTextPreview(hugeSingleLine), 'a' * 480);

      final watch = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        final preview = acpUserTextPreview(hugeSingleLine);
        expect(preview.length, 480);
      }
      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(200));
    });
  });
}
