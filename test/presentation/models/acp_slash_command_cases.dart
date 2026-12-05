// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_slash_command.dart';

AcpAvailableCommand cmd(String name, String description, {String? hint}) =>
    AcpAvailableCommand(
      name: name,
      description: description,
      input: hint == null ? null : AcpCommandInput(hint: hint),
    );

void registerAcpSlashCommandTests() {
  group('acp_slash_command', () {
    group('parseSlashQuery', () {
      test('activates on a leading slash token', () {
        expect(parseSlashQuery('/dep'), const AcpSlashQuery('dep'));
        expect(parseSlashQuery('/'), const AcpSlashQuery(''));
      });

      test('activates on a slash token after whitespace or newlines', () {
        expect(parseSlashQuery('  /dep'), const AcpSlashQuery('dep', start: 2));
        expect(
          parseSlashQuery('please /dep'),
          const AcpSlashQuery('dep', start: 7),
        );
        expect(parseSlashQuery('please /'), const AcpSlashQuery('', start: 7));
        expect(
          parseSlashQuery('first line\n/dep'),
          const AcpSlashQuery('dep', start: 11),
        );
        expect(
          parseSlashQuery('use\t/skill:do'),
          const AcpSlashQuery('skill:do', start: 4),
        );
        expect(
          parseSlashQuery('use /plan and /do'),
          const AcpSlashQuery('do', start: 14),
        );
      });

      test('does not trigger for slashes inside words, paths, or URLs', () {
        expect(parseSlashQuery('open lib/main.dart'), isNull);
        expect(parseSlashQuery('1/2 done'), isNull);
        expect(parseSlashQuery('1/2'), isNull);
        expect(parseSlashQuery('https://example.com/deploy'), isNull);
        expect(parseSlashQuery('/tmp/deploy'), isNull);
        expect(parseSlashQuery('open /tmp/deploy'), isNull);
        expect(
          parseSlashQuery('open /dep/file.log', caret: 'open /dep'.length),
          isNull,
        );
        expect(
          parseSlashQuery(
            'Please fix /Users/me/app/main.dart',
            caret: 'Please fix /U'.length,
          ),
          isNull,
        );
      });

      test(
        'activates when the caret is inside a single-segment command token',
        () {
          expect(
            parseSlashQuery('Please /deploy now', caret: 'Please /dep'.length),
            const AcpSlashQuery('dep', start: 7),
          );
        },
      );

      test('stops once arguments (whitespace) begin', () {
        expect(parseSlashQuery('/deploy '), isNull);
        expect(parseSlashQuery('/deploy prod'), isNull);
        expect(parseSlashQuery('/deploy\n'), isNull);
        expect(parseSlashQuery('please /deploy '), isNull);
      });

      test('ignores a doubled slash', () {
        expect(parseSlashQuery('//comment'), isNull);
        expect(parseSlashQuery('//comment', caret: 1), isNull);
        expect(parseSlashQuery('note //comment'), isNull);
        expect(
          parseSlashQuery('note //comment', caret: 'note /'.length),
          isNull,
        );
      });
    });

    group('matchSlashCommands', () {
      final commands = [
        cmd('deploy', 'Deploy the current build'),
        cmd('debug', 'Attach a debugger'),
        cmd('help', 'Show deploy and debug help'),
      ];

      test('empty query returns all commands in order', () {
        expect(matchSlashCommands('', commands).map((c) => c.name), [
          'deploy',
          'debug',
          'help',
        ]);
      });

      test('matches by name prefix and ranks before description matches', () {
        final result = matchSlashCommands('dep', commands);
        expect(result.first.name, 'deploy');
        // "help" matches on description ("deploy") and comes last.
        expect(result.map((c) => c.name), ['deploy', 'help']);
      });

      test('matches on description when the name does not match', () {
        final result = matchSlashCommands('debugger', commands);
        expect(result.map((c) => c.name), ['debug']);
        expect(
          matchSlashCommands('debugger', commands, matchDescription: false),
          isEmpty,
        );
      });

      test('is case-insensitive', () {
        expect(matchSlashCommands('DEP', commands).first.name, 'deploy');
      });
    });

    group('applySlashCommand', () {
      test('replaces the leading token with a spaced command', () {
        final insertion = applySlashCommand(
          fullText: '/dep',
          command: cmd('deploy', 'Deploy'),
        );
        expect(insertion.text, '/deploy ');
        expect(insertion.caret, '/deploy '.length);
      });

      test('preserves trailing text with a single separating space', () {
        final insertion = applySlashCommand(
          fullText: '/dep leftover',
          command: cmd('deploy', 'Deploy'),
        );
        expect(insertion.text, '/deploy leftover');
        expect(insertion.caret, '/deploy '.length);
      });

      test(
        'replaces a mid-prompt token at the caret and preserves context',
        () {
          final atEnd = applySlashCommand(
            fullText: 'Please run /dep',
            command: cmd('deploy', 'Deploy'),
            caret: 'Please run /dep'.length,
          );
          expect(atEnd.text, 'Please run /deploy ');
          expect(atEnd.caret, 'Please run /deploy '.length);

          final midText = applySlashCommand(
            fullText: 'Please run /depxyz for prod',
            command: cmd('deploy', 'Deploy'),
            caret: 'Please run /dep'.length,
          );
          expect(midText.text, 'Please run /deploy for prod');
          expect(midText.caret, 'Please run /deploy '.length);
        },
      );

      test('preserves newlines and other slash commands around the caret', () {
        final beforeNewline = applySlashCommand(
          fullText: 'First /dep\nSecond line',
          command: cmd('deploy', 'Deploy'),
          caret: 'First /dep'.length,
        );
        expect(beforeNewline.text, 'First /deploy \nSecond line');
        expect(beforeNewline.caret, 'First /deploy '.length);

        final secondCommand = applySlashCommand(
          fullText: 'Use /plan and /dep',
          command: cmd('deploy', 'Deploy'),
          caret: 'Use /plan and /dep'.length,
        );
        expect(secondCommand.text, 'Use /plan and /deploy ');
        expect(secondCommand.caret, 'Use /plan and /deploy '.length);
      });
    });
  });
}
