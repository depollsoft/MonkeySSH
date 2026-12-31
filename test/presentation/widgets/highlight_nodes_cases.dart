// ignore_for_file: public_member_api_docs

import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:highlight/highlight.dart' show Node, highlight;
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
import 'package:monkeyssh/presentation/widgets/highlight_nodes.dart';
import 'package:monkeyssh/presentation/widgets/syntax_highlight_controller.dart';

class _FakeBuildContext extends Fake implements BuildContext {}

String _repeat(String unit, int length) =>
    (unit * (length ~/ unit.length + 1)).substring(0, length);

/// Base64 of a text file never has a `+` or a `/`.
String _base64(int length) =>
    _repeat('LS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0tCk1JSUV2', length);

String _words(int length) => _repeat('alpha beta gamma delta epsilon ', length);

/// The text of each leaf with the classes around it.
List<(String, String)> _leaves(List<Node> nodes, [String classes = '']) => [
  for (final node in nodes)
    if (node.value case final value?)
      (value, '$classes ${node.className ?? ''}'.trim())
    else
      ..._leaves(
        node.children ?? const [],
        '$classes ${node.className ?? ''}'.trim(),
      ),
];

/// The classes of every character of [code].
List<String> _classes(List<Node> nodes) => [
  for (final (text, classes) in _leaves(nodes))
    for (var i = 0; i < text.length; i++) classes,
];

/// The classes of the first character of [part] in [code].
String _classesOf(String part, String code, String language) => _classes(
  parseHighlightNodes(code, language: language)!,
)[code.lastIndexOf(part)];

/// Registers the tests of highlight_nodes.dart.
void registerPresentationWidgetsHighlightNodesTests() {
  group('parseHighlightNodes', () {
    final read = <String>[];

    setUp(() {
      read.clear();
      debugOnHighlightParse = read.add;
      addTearDown(() => debugOnHighlightParse = null);
    });

    final slow = <String, (String, String Function(int length))>{
      'a certificate in a Kubernetes Secret': (
        'yaml',
        (length) =>
            'kind: Secret\ndata:\n  tls.key: ${_base64(length)}\ntype: tls\n',
      ),
      'a search path in YAML': (
        'yaml',
        (length) => 'env:\n  PATH: ${_repeat('/opt/tool-1/bin:', length)}\n',
      ),
      'a paragraph in YAML': (
        'yaml',
        (length) => 'text: ${_repeat('one two. Three four ', length)}\n',
      ),
      'a variable in a shell script': (
        'bash',
        (length) => 'export KEY=${_base64(length)}\necho "\$KEY"\n',
      ),
      'a number in a shell script': (
        'bash',
        (length) => 'echo ${_repeat('1234567890', length)}\n',
      ),
      'words in Java': ('java', _words),
      'words on many lines in Java': (
        'java',
        (length) => _repeat('alpha beta gamma\n  delta\n', length),
      ),
      'words in C++': ('cpp', _words),
      'blank lines in Ada': ('ada', (length) => '\n' * length),
      'letters with accents in Java': (
        'java',
        (length) => _repeat('äöü é', length),
      ),
    };
    for (final MapEntry(key: name, value: (language, code)) in slow.entries) {
      test('reads no more of $name when it gets longer', () {
        for (final length in [4 * 1000, 16 * 1000]) {
          parseHighlightNodes(code(length), language: language);
        }

        expect(read, hasLength(2));
        expect(read, everyElement(hasLength(lessThan(250))));
      });
    }

    test('reads little of many long runs together', () {
      final code = _repeat('key: ${_base64(900)}\n', 100 * 1000);

      parseHighlightNodes(code, language: 'yaml');

      expect(read.single.length, lessThan(13 * 1000));
    });

    test('gives both callers the short text', () {
      final code = 'key: ${_base64(20 * 1000)}\n';
      final controller = SyntaxHighlightController(
        theme: const {},
        text: code,
        language: 'yaml',
      );
      addTearDown(controller.dispose);

      final editor = controller.buildTextSpan(
        context: _FakeBuildContext(),
        withComposing: false,
      );
      final block = TextSpan(
        children: buildAcpHighlightSpans(
          code,
          theme: const {},
          language: 'yaml',
        ),
      );

      expect(read, hasLength(2));
      expect(read, everyElement(hasLength(lessThan(200))));
      expect(editor.toPlainText(), code);
      expect(block.toPlainText(), code);
    });

    test('shows a text plain that is one very long line', () {
      final code = _repeat('{"id": 1}, ', 21 * 1000);
      final controller = SyntaxHighlightController(
        theme: const {},
        text: code,
        language: 'json',
      );
      addTearDown(controller.dispose);

      final editor = controller.buildTextSpan(
        context: _FakeBuildContext(),
        withComposing: false,
      );
      final block = buildAcpHighlightSpans(
        code,
        theme: const {},
        language: 'json',
      );

      expect(read, isEmpty);
      expect(editor.toPlainText(), code);
      expect(block.single.text, code);
    });

    final ordinary = <String, (String, String)>{
      'JSON on one line': ('json', _repeat('{"id": 1, "ok": true}, ', 19000)),
      'a data URL': (
        'css',
        'a { background: url(data:font/woff2;base64,${_repeat('d09G+MgAB/AAAAX', 15000)}); }\n',
      ),
      'a long paragraph in Markdown': (
        'markdown',
        _repeat('Some **bold** words, and a [link](https://a.b/c). ', 19000),
      ),
      'a list of names in Go': (
        'go',
        'const (\n${[for (var i = 0; i < 80; i++) '\tName$i'].join('\n')}\n)\n',
      ),
      'lines that end with a carriage return only': (
        'java',
        _repeat('return 1;\r', 30 * 1000),
      ),
      'a script of 90 KB': (
        'bash',
        _repeat('if [ -f "\$a" ]; then\n  echo "one two"\nfi\n', 90 * 1000),
      ),
    };
    for (final MapEntry(key: name, value: (language, code))
        in ordinary.entries) {
      test('reads $name whole', () {
        parseHighlightNodes(code, language: language);

        expect(read, [code]);
      });
    }

    test('keeps the color of a long word and of what follows', () {
      final string = '{"a": "${_base64(9000)}", "b": 12}';
      final nodes = parseHighlightNodes(string, language: 'json')!;
      expect(
        _leaves(nodes),
        _leaves(highlight.parse(string, language: 'json').nodes!),
      );

      final yaml = 'a: ${_base64(9000)}\nb: "text" # note\n';
      expect(_classesOf('LS0', yaml, 'yaml'), 'string');
      expect(_classesOf('b:', yaml, 'yaml'), 'attr');
      expect(_classesOf('"text"', yaml, 'yaml'), 'string');
      expect(_classesOf('# note', yaml, 'yaml'), 'comment');
    });

    test('keeps a comment open or closed around many words', () {
      final block = '/* ${_words(9000)}\nlast words */ return 1;';
      expect(_classesOf('last', block, 'java'), 'comment');
      expect(_classesOf('return', block, 'java'), 'keyword');

      // The words go on below the comment without a mark in between.
      for (final lineEnd in ['\n', '\r\n', '\r']) {
        final line =
            '// ${_words(5000)}$lineEnd${_words(5000)}${lineEnd}return "a";';
        expect(_classesOf('epsilon', line, 'java'), isEmpty);
        expect(_classesOf('return', line, 'java'), 'keyword');
        expect(_classesOf('"a"', line, 'java'), 'string');
      }
    });

    test('reads every mark that closes something', () {
      final perl = 's/${'a' * 900}/${'b' * 900}/;\nprint "one";\n';
      expect(_classesOf('print', perl, 'perl'), 'keyword');
      expect(_classesOf('"one"', perl, 'perl'), 'string');

      final java = '${_words(2000)}//${_words(2000)}"a";\nreturn 1;';
      expect(_classesOf('"a"', java, 'java'), 'comment');
      expect(_classesOf('return', java, 'java'), 'keyword');
    });

    test('sees the line ends that only JavaScript has', () {
      for (final lineEnd in ['\u2028', '\u2029']) {
        final code = '// ${_words(5000)}$lineEnd${_words(5000)}';

        final nodes = parseHighlightNodes(code, language: 'javascript')!;

        expect(_classes(nodes).first, 'comment');
        expect(_classes(nodes).last, isEmpty);
      }
    });

    test('makes no YAML key out of the two ends of a long run', () {
      final code = '${'a:' * 2000}b${' ' * 60}\nc: 1\n';

      expect(_classesOf('a:a', code, 'yaml'), 'string');
      expect(_classesOf('c:', code, 'yaml'), 'attr');
    });

    test('keeps a YAML block and a PHP heredoc in one color', () {
      final yaml = 'a: |\n${'  one two three\n' * 600}  last: words\nb: 1\n';
      // Not a key: the line in front of it is still as far to the right.
      expect(_classesOf('last', yaml, 'yaml'), 'string');
      expect(_classesOf('b:', yaml, 'yaml'), 'attr');

      final php = '<?php\n\$a = <<<EOT\n${_words(9000)}\nEOT;\nreturn 1;\n';
      expect(_classesOf('EOT', php, 'php'), 'string');
      expect(_classesOf('return', php, 'php'), 'keyword');
    });

    test('colors the lines around a very long line as if it were empty', () {
      final long = _repeat('f(1, "a"); ', 21000);
      for (final (before, after) in [
        ('int a = 1;\n', '\nreturn "b";\n'),
        ('/* one\n', '\ntwo */ return 1;\n'),
        ('', '\nreturn 1;\n'),
        ('return 1;\n', ''),
      ]) {
        final nodes = parseHighlightNodes(
          '$before$long$after',
          language: 'java',
        )!;
        final classes = _classes(nodes);
        final expected = _classes(
          highlight.parse('$before$after', language: 'java').nodes!,
        );

        expect(
          _leaves(nodes).map((leaf) => leaf.$1).join(),
          '$before$long$after',
        );
        expect(
          classes.sublist(0, before.length),
          expected.sublist(0, before.length),
        );
        expect(
          classes.sublist(before.length + long.length),
          expected.sublist(before.length),
        );
      }
    });

    test('keeps every character of random text in its place', () {
      final random = Random(7);
      const pieces = [
        ...['a', 'if ', 'key: ', '.', '/', ':', '-', './', ' ', '\t', '\n'],
        ...['\r\n', '"', "'", '`', '/*', '*/', '//', '#', '{', '}', '[', ']('],
        ...['<', '>', '=', '|', r'\', r'$', '\u{1f600}', 'é', '漢', '\ud83d'],
      ];
      const languages = [
        ...['bash', 'cpp', 'css', 'dart', 'diff', 'dockerfile', 'go', 'java'],
        ...['javascript', 'json', 'markdown', 'php', 'python', 'ruby', 'rust'],
        ...['sql', 'swift', 'typescript', 'xml', 'yaml'],
      ];
      var shortened = 0;
      for (var i = 0; i < 400; i++) {
        final code = StringBuffer();
        while (code.length < 3000) {
          final piece = pieces[random.nextInt(pieces.length)];
          final many = random.nextInt(8) == 0;
          code.write(piece * (many ? random.nextInt(900) : 1));
          if (random.nextInt(6) == 0) {
            code.write(_words(random.nextInt(1200)));
          }
        }
        final language = languages[random.nextInt(languages.length)];
        read.clear();

        final nodes = parseHighlightNodes('$code', language: language);

        if (read.isEmpty || read.single.length < code.length) shortened++;
        if (nodes == null) continue;
        expect(
          _leaves(nodes).map((leaf) => leaf.$1).join(),
          '$code',
          reason: '$language, text $i',
        );
      }
      expect(shortened, greaterThan(200));
    });
  });
}
