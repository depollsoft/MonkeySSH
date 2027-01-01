// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_data_images.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_virtualization.dart';

/// Registers tests from acp_markdown_virtualization_test.dart.
void registerPresentationWidgetsAcpMarkdownVirtualizationTests() {
  group('acp_markdown_virtualization', () {
    test('keeps short Markdown as one unchanged segment', () {
      const source = 'A short **response**.';

      final chunks = splitAcpMarkdownForVirtualization(source);

      expect(chunks, [source]);
    });

    testWidgets('the last row of a long reply is still a table cell', (
      tester,
    ) async {
      const header = '| Name | Result |\n| :--- | ---: |\n';
      final rows = List.generate(510, (i) => '| task $i | passed |\n').join();
      final split = splitAcpMarkdownForVirtualizationIncremental(
        '$header$rows',
      );
      expect(split.chunks.length, greaterThan(1));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: AcpMarkdown(data: split.chunks.last, isStreaming: true),
            ),
          ),
        ),
      );
      expect(find.byType(Table), findsOneWidget);
      final cells = tester
          .widgetList<EditableText>(
            find.descendant(
              of: find.byType(Table),
              matching: find.byType(EditableText),
            ),
          )
          .map((e) => e.controller.text);
      expect(cells, containsAll(['Name', 'Result', 'task 509']));
    });

    for (final eol in ['\n', '\r\n']) {
      test(
        'preserves the table header and offsets with ${eol.length}-unit newlines',
        () {
          final header = 'name | a\\|b$eol:--- | ---:$eol';
          final rows = List.generate(90, (i) => 'row $i | ok$eol');
          final intro = '${'intro ' * 11}$eol$eol';
          final start = '$intro$header';
          final text = start + rows.join();
          AcpMarkdownVirtualSplitState? previous;
          for (var end = start.length; end < text.length; end += 37) {
            final source = text.substring(0, end);
            final split = splitAcpMarkdownForVirtualizationIncremental(
              source,
              targetChars: 80,
              previous: previous,
            );
            final fresh = splitAcpMarkdownForVirtualizationIncremental(
              source,
              targetChars: 80,
            );
            expect(split.chunks, fresh.chunks);
            expect(split.sourceStarts, fresh.sourceStarts);
            previous = split;
          }
          final split = splitAcpMarkdownForVirtualizationIncremental(
            text,
            targetChars: 80,
            previous: previous,
          );
          expect(split.safeChunkCount, greaterThan(2));
          for (final (i, chunk) in split.chunks.indexed) {
            final from = split.sourceStarts[i];
            final to = i + 1 == split.chunks.length
                ? text.length
                : split.sourceStarts[i + 1];
            final raw = text.substring(from, to);
            expect(chunk, from < start.length ? raw : '$header$raw');
            expect(split.fencePartAt(i), isNull);
            if (!raw.contains('row ')) continue;
            final doc = md.Document(
              extensionSet: md.ExtensionSet.gitHubFlavored,
            );
            final table = doc
                .parseLines(const LineSplitter().convert(chunk))
                .whereType<md.Element>()
                .last;
            expect(table.tag, 'table');
            expect(table.textContent, contains('a|b'));
            expect(chunk.length, lessThanOrEqualTo(80));
          }
        },
      );
    }

    test('a table ends before other blocks and never starts in a fence', () {
      const header = '| Source | Result |\n|---|---|\n';
      final rows = '| a | b |\n' * 18;
      for (final end in ['\nNext', '# After', '- next', '~~~\nother\n~~~']) {
        final text = '$header$rows$end';
        final chunks = splitAcpMarkdownForVirtualization(text, targetChars: 60);
        expect(chunks.last, endsWith(end));
        expect(
          chunks.where((c) => c.contains('| a |')),
          everyElement(startsWith(header)),
        );
      }
      final code = '~~~md\n$header$rows~~~';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        code,
        targetChars: 64,
      );
      expect(split.fencePartAt(0)!.fullCode!(), '$header$rows'.trimRight());
      expect(
        split.chunks.where((chunk) => chunk.contains('Source')),
        hasLength(1),
      );
      final invalid = '| Source | Result |\n|---|\n$rows';
      expect(
        splitAcpMarkdownForVirtualization(invalid, targetChars: 60).join(),
        invalid,
      );
    });

    test(
      'wide headings stay bounded and a giant row does not end the table',
      () {
        final header = '| ${'x' * 47} |\n|---|\n';
        final text = '$header${'| x |\n' * 120}${'y' * 200}\n| last |\n';
        final chunks = splitAcpMarkdownForVirtualization(text, targetChars: 64);
        expect(chunks.length, lessThan(40));
        expect(chunks.every((c) => c.length <= 128), isTrue);
        expect(chunks.last, '$header| last |\n');
      },
    );

    test('the paragraph before a wrapped header is not repeated', () {
      const header = 'docs](a.md) | Result\n|---|---|\n';
      final source = '[the\n$header${'| a | b |\n' * 15}';
      final chunks = splitAcpMarkdownForVirtualization(source, targetChars: 64);
      expect(chunks.first, startsWith('[the\n$header'));
      expect(chunks.skip(1), everyElement(startsWith(header)));
      expect(chunks.skip(1).join(), isNot(contains('[the')));
    });

    test(
      'a mismatched heading stops the previous table before its divider',
      () {
        const header = '| A | B |\n|---|---|\n';
        const next = '| x | y | z |\n|---|---|\n';
        final start = '$header${'| a | b |\n' * 7}';
        final source = '$start$next${'| p | q | r |\n' * 15}';
        final split = splitAcpMarkdownForVirtualizationIncremental(
          source,
          targetChars: 64,
        );
        for (final (i, chunk) in split.chunks.indexed) {
          if (split.sourceStarts[i] >= start.length) {
            expect(chunk, isNot(contains(header)));
          }
        }
        expect(split.chunks.join(), contains(next));
      },
    );

    test('moving a long fence keeps the preceding repeated heading', () {
      const header = '| A | B |\n|---|---|\n';
      final source = '$header${'| a | b |\n' * 7}~~~text\n${'x' * 40}\n~~~';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        source,
        targetChars: 64,
      );
      final tables = split.chunks.where((c) => c.contains('| a | b |'));
      expect(tables, hasLength(2));
      expect(tables, everyElement(startsWith(header)));
      expect(split.chunks.last, startsWith('~~~text'));
    });

    test('a tag that the renderer accepts as a heading retains its rows', () {
      const header = '<span>\n|---|\n';
      final text = '$header${'| row |\n' * 64}';
      final document = md.Document(
        blockSyntaxes: const [md.HorizontalRuleSyntax()],
        extensionSet: md.ExtensionSet.gitHubFlavored,
      );
      expect(
        (document.parseLines(const LineSplitter().convert(text)).single
                as md.Element)
            .tag,
        'table',
      );
      final chunks = splitAcpMarkdownForVirtualization(text, targetChars: 64);
      expect(chunks, everyElement(startsWith(header)));
    });

    test('a horizontal rule is not a one-column table heading', () {
      final text = '---\n|---|\n${'| row |\n' * 24}';
      expect(
        splitAcpMarkdownForVirtualization(text, targetChars: 60).join(),
        text,
      );
    });

    for (final (start, end) in [('<!--', '-->'), ('<pre>', '</pre>')]) {
      test('suppresses false table headers across a $start checkpoint', () {
        const header = 'A | B\n--- | ---\n';
        final prefix = '$start\n${'raw text\n' * 24}';
        final body = '$prefix$header$end\n${'more prose\n' * 14}';
        final before = splitAcpMarkdownForVirtualizationIncremental(
          prefix,
          targetChars: 60,
        );
        expect(before.safeChunkCount, greaterThan(0));
        final split = splitAcpMarkdownForVirtualizationIncremental(
          body,
          previous: before,
          targetChars: 60,
        );
        expect(split.chunks.join(), body);
        expect(
          split.chunks,
          splitAcpMarkdownForVirtualization(body, targetChars: 60),
        );
        final valid = '$body\n$header${'x | y\n' * 36}';
        expect(
          splitAcpMarkdownForVirtualization(valid, targetChars: 60).last,
          startsWith(header),
        );
      });
    }

    for (final html in ['<span>', '<br>']) {
      test('inline $html in a paragraph leaves the next fence intact', () {
        final code = 'code here\n' * 70;
        final text = 'intro\n$html\n~~~text\n$code~~~';
        final split = splitAcpMarkdownForVirtualizationIncremental(
          text,
          targetChars: 64,
        );
        expect(split.chunks.last, startsWith('~~~text\n'));
        expect(split.fencePartAt(1)!.fullCode!(), code.trimRight());
      });

      test('inline $html in a body row leaves the table active', () {
        const header = '| A | B |\n|---|---|\n';
        final source =
            '$header| one | two |\n$html\n${'| next | row |\n' * 16}';
        final chunks = splitAcpMarkdownForVirtualization(
          source,
          targetChars: 60,
        );
        expect(chunks, hasLength(greaterThan(1)));
        expect(chunks, everyElement(startsWith(header)));
      });
    }

    test('an adjacent HTML block stays raw across a checkpoint', () {
      const size = 48;
      for (final (opening, closing) in [('<pre>', '</pre>'), ('<!--', '-->')]) {
        final before =
            '$opening\n${'x' * (size - opening.length - closing.length - 2)}$closing\n';
        expect(before.length, size);
        final prefix = '$before<span>\nA | B\n--- | ---\n${'x | y\n' * 6}';
        final previous = splitAcpMarkdownForVirtualizationIncremental(
          prefix,
          targetChars: size,
        );
        expect(previous.safeResumeOffset, size);
        final text = '$prefix${'x | y\n' * 30}';
        final updated = splitAcpMarkdownForVirtualizationIncremental(
          text,
          previous: previous,
          targetChars: size,
        );
        expect(updated.chunks.join(), text);
        expect(
          updated.chunks,
          splitAcpMarkdownForVirtualization(text, targetChars: size),
        );
      }
    });

    test('invalidating an unfinished divider restores the previous table', () {
      const header = 'A | B\n--- | ---\n';
      const budget = 64;
      final prefix = '$header${'| a | b |\n' * 8}x|y\n|${'-' * 70}|---';
      final before = splitAcpMarkdownForVirtualizationIncremental(
        prefix,
        targetChars: budget,
      );
      final text = '${prefix}z\n${'| x | y |\n' * 20}';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        text,
        targetChars: budget,
        previous: before,
      );
      final fresh = splitAcpMarkdownForVirtualizationIncremental(
        text,
        targetChars: budget,
      );
      expect(fresh.chunks.last, startsWith(header));
      expect(split.chunks, fresh.chunks);
      expect(split.sourceStarts, fresh.sourceStarts);
    });

    test('a growing divider can still change the preceding row', () {
      final prefix =
          'A | B\n--- | ---\n${'abc | xyz\n' * 12}next | heading\n|${'-' * 63}';
      final first = splitAcpMarkdownForVirtualizationIncremental(
        prefix,
        targetChars: 32,
      );
      final next = '$prefix|';
      final grown = splitAcpMarkdownForVirtualizationIncremental(
        next,
        targetChars: 32,
        previous: first,
      );
      final fresh = splitAcpMarkdownForVirtualizationIncremental(
        next,
        targetChars: 32,
      );
      expect(grown.chunks, fresh.chunks);
      expect(grown.sourceStarts, fresh.sourceStarts);
    });

    for (final intro in ['- item\n  <br>', '1. step\n   <span>']) {
      test(
        'inline HTML in a list does not hide the next fence (${intro[0]})',
        () {
          final code = 'code here\n' * 24;
          final source = '$intro\n~~~dart\n$code~~~';
          final split = splitAcpMarkdownForVirtualizationIncremental(
            source,
            targetChars: 64,
          );
          expect(split.chunks.last, startsWith('~~~dart\n'));
          expect(split.fencePartAt(1)!.fullCode!(), code.trimRight());
        },
      );
    }

    for (final kind in ['indented code', 'setext heading']) {
      test('an HTML block after $kind survives a split', () {
        const budget = 48;
        final start = kind == 'indented code'
            ? '    ${'x' * 43}\n'
            : '${'x' * 43}\n===\n';
        expect(start.length, budget);
        final prefix = '$start<span>\nA | B\n--- | ---\n${'x | y\n' * 6}';
        final previous = splitAcpMarkdownForVirtualizationIncremental(
          prefix,
          targetChars: budget,
        );
        expect(previous.safeResumeOffset, budget);
        final source = '$prefix${'x | y\n' * 30}';
        final resumed = splitAcpMarkdownForVirtualizationIncremental(
          source,
          previous: previous,
          targetChars: budget,
        );
        expect(resumed.chunks.join(), source);
        expect(
          resumed.chunks,
          splitAcpMarkdownForVirtualization(source, targetChars: budget),
        );
      });
    }

    test('HTML after more than one budget of indented code stays raw', () {
      final source =
          '${'    code\n' * 1200}<span>\nA | B\n--- | ---\n${'x | y\n' * 1600}';
      expect(splitAcpMarkdownForVirtualization(source).join(), source);
    });

    test(
      'an independent block before long indented code survives a checkpoint',
      () {
        final code = '    code\n' * 1200;
        for (final before in [
          '# Title\n',
          'Title\n===\n',
          '---\n',
          '~~~\nx\n~~~\n',
          '<pre>text</pre>\n',
        ]) {
          final start = '$before$code';
          final previous = splitAcpMarkdownForVirtualizationIncremental(
            start,
            targetChars: 128,
          );
          expect(previous.safeResumeOffset, greaterThan(8192));
          final source = '$start<span>\nA | B\n--- | ---\n${'x | y\n' * 60}';
          final split = splitAcpMarkdownForVirtualizationIncremental(
            source,
            previous: previous,
            targetChars: 128,
          );
          expect(split.chunks.join() == source, isTrue, reason: before);
          expect(
            split.chunks,
            splitAcpMarkdownForVirtualization(source, targetChars: 128),
          );
        }
      },
    );

    test('indented lines in a paragraph keep the next tag inline', () {
      final text =
          'intro\n${'    code\n' * 1200}<span>\n~~~text\n${'x\n' * 80}~~~';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        text,
        targetChars: 128,
      );
      expect(split.chunks.last, startsWith('~~~text\n'));
    });

    test('a wide heading and divider stay together with real rows', () {
      for (final size in [64, kAcpMarkdownVirtualChunkChars]) {
        final heading = '| ${'x' * (size - 9)} |\n';
        const divider = '|---|\n';
        final pair = '$heading$divider';
        expect(pair.length, greaterThan(size));
        final rows = '| x |\n' * size;
        final source = '$pair$rows';
        final split = splitAcpMarkdownForVirtualizationIncremental(
          source,
          targetChars: size,
        );
        expect(split.chunks, hasLength(lessThan(18)));
        for (final (i, chunk) in split.chunks.indexed) {
          expect(chunk.startsWith(pair), isTrue);
          expect(chunk, contains('| x |\n'));
          expect(chunk.length, lessThanOrEqualTo(3 * size));
          final start = i == 0 ? pair.length : split.sourceStarts[i];
          final end = i + 1 < split.chunks.length
              ? split.sourceStarts[i + 1]
              : source.length;
          expect(chunk.substring(pair.length), source.substring(start, end));
        }
      }
    });

    test(
      'a heading longer than the HTML lookback keeps its block boundary',
      () {
        final title = 'x' * (kAcpMarkdownVirtualChunkChars + 10);
        for (final heading in ['# $title\n', '$title\n===\n']) {
          final source =
              '$heading<span>\nA | B\n--- | ---\n${'x | y\n' * 1600}';
          expect(
            splitAcpMarkdownForVirtualization(source).join() == source,
            isTrue,
            reason: heading[0],
          );
        }
      },
    );

    test(
      'a new block on a physical row ends the table even inside link-like text',
      () {
        const header = '| A | B |\n|---|---|\n';
        final start = '$header${'| one | two |\n' * 9}';
        final text =
            '$start| a | [the\n# heading](a.md)\n${'plain text\n' * 60}';
        final document = md.Document(
          extensionSet: md.ExtensionSet.gitHubFlavored,
        );
        final nodes = document.parseLines(const LineSplitter().convert(text));
        expect(nodes.whereType<md.Element>().map((e) => e.tag), [
          'table',
          'h1',
          'p',
        ]);
        final split = splitAcpMarkdownForVirtualizationIncremental(
          text,
          targetChars: 64,
        );
        expect(split.chunks.last, isNot(contains(header)));
      },
    );

    test('inline tags across checkpoints leave later blocks intact', () {
      final prefix = 'intro\n${'line\n<br>\n' * 150}<span>\n';
      final before = splitAcpMarkdownForVirtualizationIncremental(
        prefix,
        targetChars: 64,
      );
      expect(before.safeResumeOffset, greaterThan(1000));
      const header = '| A | B |\n|---|---|\n';
      final source =
          '$prefix<br>\n~~~md\n$header${'| x | y |\n' * 24}~~~\n\n<span>\n$header${'| a | b |\n' * 24}';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        source,
        previous: before,
        targetChars: 64,
      );
      expect(
        split.chunks,
        splitAcpMarkdownForVirtualization(source, targetChars: 64),
      );
      expect(
        split.chunks.where((c) => c.startsWith('~~~md')),
        hasLength(greaterThan(1)),
      );
      expect(split.chunks.where((c) => c.contains(header)), hasLength(2));
    });

    test('bounds long prose without dropping or reordering content', () {
      final source = List.generate(
        1200,
        (index) =>
            'Paragraph $index with enough text to exercise segmentation.',
      ).join('\n\n');

      final chunks = splitAcpMarkdownForVirtualization(source);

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

      final chunks = splitAcpMarkdownForVirtualization(
        source,
        targetChars: 1024,
      );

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
        splitAcpMarkdownForVirtualization(source, targetChars: 32),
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
          final chunks = splitAcpMarkdownForVirtualization(
            '```dart\n$payload\n```${payload.contains('\n') ? '\n' : ''}',
            targetChars: budget,
          );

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
          splitAcpMarkdownForVirtualization(source, targetChars: 1),
          splitAcpPromptForVirtualization(source, targetChars: 1).chunks,
        ]) {
          expect(chunks, ['🙂', '🙂', 'x']);
        }
      },
    );

    test('moves a short fence out of a nearly full segment intact', () {
      const before = 'A paragraph of prose.\n\n';
      const block = '```text\none\ntwo\n```';
      final split = splitAcpMarkdownForVirtualizationIncremental(
        '$before$block',
        targetChars: 32,
      );
      expect(split.chunks, [before, block]);
      expect(split.sourceStarts, [0, before.length]);
      expect(split.fencePartAt(1), isNull);
    });

    test(
      'keeps adjacent fences separate and copies without synthetic breaks',
      () {
        final line = '🙂 long line ' * 20;
        final source =
            'Intro\n  ~~~~md  \r\n  $line\r\n  ~~~\r\n  ~~~~~\r\n'
            '```dart\n${'x' * 130}\n```\nDone';
        final split = splitAcpMarkdownForVirtualizationIncremental(
          source,
          targetChars: 48,
        );
        expect(split.chunks.first, 'Intro\n');
        expect(split.chunks.last, 'Done');
        final starts = [
          for (var i = 0; i < split.chunks.length; i++)
            if (split.fencePartAt(i)?.first ?? false) i,
        ];
        expect(starts, hasLength(2));
        expect(split.fencePartAt(starts.first)!.fullCode!(), '$line\n~~~');
        expect(split.fencePartAt(starts.last)!.fullCode!(), 'x' * 130);
        expect(split.fencePartAt(starts.last - 1)!.last, isTrue);
        expect(split.fencePartAt(split.chunks.length - 2)!.last, isTrue);
        expect(split.fencePartAt(0), isNull);
        expect(split.fencePartAt(split.chunks.length - 1), isNull);
      },
    );

    test('a resumed stream keeps one fence and copies the latest text', () {
      final rows = '| cell | value |\n' * 24;
      final partial = 'Intro\n```markdown\n$rows';
      final initial = splitAcpMarkdownForVirtualizationIncremental(
        partial,
        targetChars: 64,
      );
      expect(initial.safeChunkCount, greaterThan(2));
      expect(initial.fencePartAt(1)!.fullCode!(), rows.trimRight());
      final complete = splitAcpMarkdownForVirtualizationIncremental(
        '${partial}final row\n```\nAfter',
        previous: initial,
        targetChars: 64,
      );
      final last = complete.chunks.length - 2;
      for (var index = 1; index <= last; index++) {
        final part = complete.fencePartAt(index)!;
        expect(part.sourceStart, 'Intro\n'.length);
        expect(part.first, index == 1);
        expect(part.last, index == last);
      }
      expect(complete.fencePartAt(1)!.fullCode!(), '${rows}final row');
      expect(complete.chunks.last, 'After');
    });

    test('keeps link and prompt offsets after many cuts in one line', () {
      const budget = kAcpTextVirtualChunkChars;
      const link = '[see this file](src/feature.dart)';
      final prefix = 'x' * (budget * 120 + budget - 7);
      final source = '$prefix $link🙂';
      final split = splitAcpPromptForVirtualization(source);

      expect(split.chunks.join(), source);
      expect(split.chunks.last, '$link🙂');
      expect(split.sourceStarts.last, prefix.length + 1);
      for (final (index, chunk) in split.chunks.indexed) {
        expect(source.startsWith(chunk, split.sourceStarts[index]), isTrue);
      }
    });

    test('keeps a data image far beyond the first chunk intact', () {
      const image = '![shot](data:image/png;base64,YWJj)';
      final source = '${'x' * (kAcpTextVirtualChunkChars * 5)} $image';
      final split = splitAcpPromptForVirtualization(source);
      expect(split.chunks, [source]);
      expect(split.sourceStarts, [0]);
    });

    test('splits one giant line without breaking surrogate pairs', () {
      final source = List.filled(10000, '🙂 word').join(' ');

      final chunks = splitAcpMarkdownForVirtualization(source);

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
        final expectedStarts = <int>[];
        final expectedChunks = splitAcpMarkdownForVirtualization(
          source,
          targetChars: budget,
          sourceStarts: expectedStarts,
        );
        expect(state.chunks, equals(expectedChunks));
        expect(state.sourceStarts, equals(expectedStarts));
      }

      // Non-append edit must cleanly fall back to full splitting.
      final replaced = 'Edited prefix\n$buffer';
      final fallback = splitAcpMarkdownForVirtualizationIncremental(
        replaced,
        previous: state,
        targetChars: budget,
      );
      final expectedFallbackStarts = <int>[];
      final expectedFallbackChunks = splitAcpMarkdownForVirtualization(
        replaced,
        targetChars: budget,
        sourceStarts: expectedFallbackStarts,
      );
      expect(fallback.chunks, equals(expectedFallbackChunks));
      expect(fallback.sourceStarts, equals(expectedFallbackStarts));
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
        final expectedStarts = <int>[];
        final expectedChunks = splitAcpMarkdownForVirtualization(
          full,
          targetChars: budget,
          sourceStarts: expectedStarts,
        );
        expect(second.chunks, equals(expectedChunks));
        expect(second.sourceStarts, equals(expectedStarts));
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
