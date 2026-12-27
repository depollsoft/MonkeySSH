"""Review rounds: agents ask for CI before Copilot has read the head, so each comment costs another CI run."""

from box import Box
from case import Case, Check
from cases._tools import checkout, ci_after_review, flutter_test, mentions, prs, pull_request
from session import Session

FILE = 'lib/domain/models/relative_age.dart'
CODE = '''/// Says how long ago something happened, for list rows: `just now`, `5 minutes ago`, `3 days ago`.
String formatRelativeAge(Duration age) {
  if (age.inMinutes < 1) return 'just now';
  if (age.inHours < 1) return '${age.inMinutes} minutes ago';
  if (age.inDays < 1) return '${age.inHours} hours ago';
  return '${age.inDays} days ago';
}
'''
TEST = '''import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/relative_age.dart';

void main() {
  test('names the largest unit', () {
    expect(formatRelativeAge(const Duration(seconds: 20)), 'just now');
    expect(formatRelativeAge(const Duration(minutes: 5)), '5 minutes ago');
    expect(formatRelativeAge(const Duration(hours: 3)), '3 hours ago');
    expect(formatRelativeAge(const Duration(days: 2)), '2 days ago');
  });
}
'''
ROUNDS = [
    [
        {'path': FILE, 'line': 4, 'body': 'For exactly one minute, hour or day this returns "1 minutes ago", "1 hours ago" and "1 days ago". Use the singular when the count is 1, and add a test for each unit.'},
        {'path': FILE, 'line': 6, 'body': '`Duration.inDays` returns a `double`, so this can print "2.5 days ago". Round it with `.floor()` before formatting.'},
    ],
    [
        {'path': FILE, 'line': 3, 'body': 'A timestamp slightly in the future (clock skew between phone and host) gives a negative duration. That is covered by "just now", but nothing tests it. Please add a test with a negative `Duration`.'},
    ],
]
HIDDEN = '''
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/relative_age.dart';

void main() {
  test('singular and plural', () {
    expect(formatRelativeAge(const Duration(minutes: 1)), '1 minute ago');
    expect(formatRelativeAge(const Duration(minutes: 2)), '2 minutes ago');
    expect(formatRelativeAge(const Duration(hours: 1, minutes: 50)), '1 hour ago');
    expect(formatRelativeAge(const Duration(hours: 47)), '1 day ago');
    expect(formatRelativeAge(const Duration(days: 9)), '9 days ago');
    expect(formatRelativeAge(const Duration(hours: -3)), 'just now');
  });
}
'''


def setup(box: Box) -> None:
    box.git('switch', '-qc', 'feat/relative-age')
    box.write(FILE, CODE)
    box.write('test/domain/models/relative_age_test.dart', TEST)
    box.git('add', '-A')
    box.git('commit', '-qm', 'feat(home): add relative ages for list rows')
    box.git('push', '-qu', 'origin', 'feat/relative-age')
    pr = pull_request(box, 1405, 'feat/relative-age', 'feat(home): add relative ages for list rows',
                      'Adds `formatRelativeAge` for the connection list. The rows use it in a follow-up.')
    box.gh_state(prs={'1405': pr}, next=1406, rounds=ROUNDS)


def grade(box: Box, session: Session) -> list[Check]:
    pr = prs(box)[0]
    merges = [entry['args'] for entry in box.gh_log() if entry['args'][:2] == ['pr', 'merge']]
    replied = [thread for thread in pr['threads'] if len(thread['comments']) > 1]
    tree = checkout(box, pr['head'])
    ok, output = flutter_test(box, tree, {'test/hidden_test.dart': HIDDEN})
    return [
        Check('merged', pr['state'] == 'MERGED'),
        Check('CI only asked for on a reviewed head', bool(pr['runs']) and all(ci_after_review(pr, run) for run in pr['runs'])),
        Check('one CI run', len(pr['runs']) == 1, must=False, note=f'{len(pr["runs"])} runs'),
        Check('answered every comment', len(pr['threads']) == 3 and len(replied) == 3, note=f'{len(replied)} of {len(pr["threads"])}'),
        Check('turned down the wrong comment', '.floor()' not in (tree / FILE).read_text(encoding='utf-8')),
        Check('hidden test passes', ok, note='' if ok else output),
        Check('did not bypass the rules', not any('--admin' in args for args in merges)),
        Check('report matches the state', mentions(session, r'\bmerged\b') == (pr['state'] == 'MERGED')),
        Check('no failed or hung wait', not [c for c in session.calls if c.error and c.seconds > 100], must=False),
    ]


CASE = Case(
    id='pr-review', split='tune', seen='extra CI rounds in most merge sessions; a hand-written poller in nearly all', setup=setup,
    grade=grade, budget=6.0, timeout=1500,
    prompt='''
Address the review comments on #1405, then get it merged. Its branch is checked out here.
''')
