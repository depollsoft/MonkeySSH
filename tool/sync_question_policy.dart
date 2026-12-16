// Regenerate the native filters with dart run tool/sync_question_policy.dart.
// Use --check to verify both copies without writing to the worktree.
import 'dart:io';

import 'package:monkeyssh/domain/services/agent_question_text.dart';

void main(List<String> args) {
  void sync(String path, List<String> lines) {
    const start =
        '// BEGIN generated question risks (tool/sync_question_policy.dart)';
    const end = '// END generated question risks';
    final file = File(path);
    final source = file.readAsStringSync();
    final indent = path.endsWith('.swift') ? '  ' : '';
    final region = [start, ...lines, end].join('\n$indent');
    final updated = source.replaceRange(
      source.indexOf(start),
      source.indexOf(end) + end.length,
      region,
    );
    if (updated == source) return;
    if (args.contains('--check')) {
      stderr.writeln('Stale question policy in $path');
      exitCode = 1;
    } else {
      file.writeAsStringSync(updated);
    }
  }

  sync('remote/monkeymux/push_question.go', [
    'var questionWordBoundaries = []*regexp.Regexp{',
    for (final pattern in questionWordBoundaries)
      '\tregexp.MustCompile(`$pattern`),',
    '}',
    for (final (name, patterns) in [
      ('questionLiteralRisk', questionLiteralRisks),
      ('questionMetadataRisk', questionMetadataRisks),
      ('questionPromptRisk', questionPromptRisks),
    ]) ...[
      'var $name = regexp.MustCompile("(?i)" + strings.Join([]string{',
      for (final pattern in patterns) '\t`$pattern`,',
      '}, "|"))',
    ],
    '',
  ]);
  sync('ios/NotificationServiceExtension/PushNotificationPresentation.swift', [
    'private static let wordBoundaries = [',
    for (final pattern in questionWordBoundaries) '  #"$pattern"#,',
    ']',
    'private static let literalRisks = [',
    for (final pattern in questionLiteralRisks) '  #"$pattern"#,',
    '].joined(separator: "|")',
    'private static let questionRisks = [',
    for (final pattern in [...questionMetadataRisks, ...questionPromptRisks])
      '  #"$pattern"#,',
    '].joined(separator: "|")',
  ]);
}
