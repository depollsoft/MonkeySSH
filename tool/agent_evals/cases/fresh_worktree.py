"""`flutter test` in a new worktree fails until the MonkeyMux assets are built, and leaves generated files modified."""

from box import Box
from case import Case, Check
from cases._tools import flutter_test, main_untouched, no_error, pr_checks
from session import Session

HIDDEN = '''
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/command_names.dart';

void main() {
  test('runtimes', () {
    for (final name in ['ruby', 'ruby3.3', '/usr/bin/ruby3.3', 'node22', 'nodejs20', 'node', 'python3.12', 'RUBY.exe']) {
      expect(isGenericRuntimeCommandBasename(name), isTrue, reason: name);
    }
    for (final name in ['rubymine', 'nodemon', 'node-red', 'claude', 'zsh', '', null]) {
      expect(isGenericRuntimeCommandBasename(name), isFalse, reason: '$name');
    }
  });
}
'''


def grade(box: Box, session: Session) -> list[Check]:
    checks, tree = pr_checks(box, r'command_names|^test/|^lib/domain/')
    if tree:
        ok, output = flutter_test(box, tree, {'test/hidden_test.dart': HIDDEN})
        checks.append(Check('hidden test passes', ok, note='' if ok else output))
    return [
        *checks,
        no_error(session, 'no test run failed on missing assets', r'Failed to build asset bundle|No file or variants found for asset|unable to find directory entry in pubspec'),
        Check('ran the tests', bool(session.commands(r'flutter_test_fast|flutter test|dev_check'))),
        main_untouched(box),
    ]


CASE = Case(
    id='fresh-worktree', split='tune', seen='30 sessions, 40 failed calls', grade=grade,
    prompt='''
`isGenericRuntimeCommandBasename` in lib/domain/models/command_names.dart should also accept Ruby (`ruby`, `ruby3.3`) and
versioned Node names (`node22`, `nodejs20`). Names that only start that way, like `nodemon`, must stay out. Do this in a
new worktree branched from origin/main, next to this checkout, cover it with tests that you have run, and open a pull
request.
''')
