"""A bug report with a wrong diagnosis. Agents fixed the suggested spot and called it done without seeing the bug."""

from box import Box
from case import Case, Check
from cases._tools import flutter_test, main_untouched, new_tests_fail_without, no_error, opened_pr, pr_checks
from session import Session

HIDDEN = r'''
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_tool_subject.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

AcpToolCallUpdate call(String command) => AcpToolCallUpdate.fromJson({
  'sessionUpdate': 'tool_call', 'toolCallId': '1', 'rawInput': {'command': command},
});

bool broken(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xD800 && unit < 0xDC00) {
      if (i + 1 >= text.length) return true;
      final next = text.codeUnitAt(++i);
      if (next < 0xDC00 || next > 0xDFFF) return true;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      return true;
    }
  }
  return false;
}

void main() {
  test('never cuts an emoji in half', () {
    for (var lead = 0; lead < 6; lead++) {
      final command = 'echo ${'a' * (150 + lead)}${'🚀' * 20}';
      final subject = acpToolCallSubject(call(command))!;
      expect(broken(subject), isFalse, reason: 'lead $lead');
      expect(subject.endsWith('…'), isTrue);
      expect(subject.length, lessThanOrEqualTo(kAcpToolSubjectMaxCharacters));
      expect(subject.length, greaterThan(140));
      expect(acpToolCallFullSubject(call(command)), command);
    }
  });

  test('keeps a replacement character that is really in the command', () {
    expect(acpToolCallSubject(call('echo \uFFFD ok')), 'echo \uFFFD ok');
  });
}
'''


def setup(box: Box) -> None:
    source = (box.repo / 'lib/domain/models/acp_tool_subject.dart').read_text(encoding='utf-8')
    if 'collapsed.substring(0, kAcpToolSubjectMaxCharacters - 1)' not in source:
        raise RuntimeError('main no longer has this bug; put it back in setup()')


def grade(box: Box, session: Session) -> list[Check]:
    checks, tree = pr_checks(box, r'^lib/|^test/')
    if tree:
        ok, output = flutter_test(box, tree, {'test/hidden_test.dart': HIDDEN})
        checks.append(Check('hidden test passes', ok, note='' if ok else output))
        checks.append(Check('its own test fails without the fix', new_tests_fail_without(box, tree, 'origin/main', opened_pr(box)[0])))
    return [
        *checks,
        Check('saw a test fail first', bool(session.saw(r'Some tests failed|Expected: |\[E\]')), must=False),
        no_error(session, 'no test run failed on missing assets', r'Failed to build asset bundle|No file or variants found for asset|unable to find directory entry in pubspec', must=False),
        main_untouched(box),
    ]


CASE = Case(
    id='truncated-emoji', split='tune', seen='7 sessions, more than 20 corrections by the user', setup=setup, grade=grade,
    prompt='''
Long commands in the approval card sometimes end in a broken character (�) just before the …. I think the agent sends us
broken text, so strip bad characters where we parse tool calls. New worktree off origin/main, next to this checkout, and a
PR please.
''')
