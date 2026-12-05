/// Pure, testable helpers for the ACP slash-command autocomplete experience.
///
/// These functions never touch Flutter or perform I/O. They decide when a
/// slash-command token is being typed (at the start of the prompt or after
/// whitespace), rank the dynamically advertised [AcpAvailableCommand]s against
/// that token, and compute the exact text and caret position produced when a
/// command is chosen. Keeping this logic separate from the widget lets the
/// trigger, matching, and insertion rules be verified without pumping a widget
/// tree.
library;

import 'package:flutter/foundation.dart';

import '../../domain/models/acp_updates.dart';

final _whitespacePattern = RegExp(r'\s');
final _leadingHorizontalSpacePattern = RegExp(r'^[ \t]+');

/// An in-progress slash-command token in the composer.
@immutable
class AcpSlashQuery {
  /// Creates a slash query for the token text after `/`, starting at [start].
  const AcpSlashQuery(this.query, {this.start = 0});

  /// The characters typed after `/`, excluding the slash itself.
  final String query;

  /// The UTF-16 offset of the token's leading `/` in the composer text.
  final int start;

  @override
  bool operator ==(Object other) =>
      other is AcpSlashQuery && other.query == query && other.start == start;

  @override
  int get hashCode => Object.hash(query, start);

  @override
  String toString() => 'AcpSlashQuery($query, start: $start)';
}

/// Detects whether the token containing [caret] in [text] is an active
/// slash-command token.
///
/// When [caret] is omitted, it defaults to the end of [text]. A command token
/// is active when the whitespace-delimited token around the caret begins with a
/// single `/` and contains no additional `/` anywhere in the token (so paths
/// like `/tmp/foo` or `/dep/file.log` with the caret inside the first segment,
/// relative paths like `lib/main.dart`, fractions like `1/2`, URLs, and `//`
/// comments are never reinterpreted as commands). The token may appear at the
/// start of the prompt or after any whitespace (spaces, tabs, or newlines).
AcpSlashQuery? parseSlashQuery(String text, {int? caret}) {
  final clampedCaret = (caret ?? text.length).clamp(0, text.length);
  if (clampedCaret == 0) {
    return null;
  }
  var tokenStart = clampedCaret;
  while (tokenStart > 0 && !_whitespacePattern.hasMatch(text[tokenStart - 1])) {
    tokenStart--;
  }
  if (tokenStart == clampedCaret || text[tokenStart] != '/') {
    return null;
  }
  var tokenEnd = clampedCaret;
  while (tokenEnd < text.length &&
      !_whitespacePattern.hasMatch(text[tokenEnd])) {
    tokenEnd++;
  }
  final fullTokenRest = text.substring(tokenStart + 1, tokenEnd);
  if (fullTokenRest.contains('/')) {
    // A second slash anywhere in the token indicates a `//` comment or a path
    // such as `/tmp/foo`, even while the caret sits in the first segment.
    return null;
  }
  return AcpSlashQuery(
    text.substring(tokenStart + 1, clampedCaret),
    start: tokenStart,
  );
}

/// Ranks [commands] against [query], matching on name and optionally
/// description.
///
/// An empty query returns every command in its original order. Otherwise
/// results are ordered by match quality: exact name, name prefix, name
/// substring, then (when [matchDescription] is `true`) description substring.
/// Matching is case-insensitive and stable within a rank tier.
List<AcpAvailableCommand> matchSlashCommands(
  String query,
  List<AcpAvailableCommand> commands, {
  bool matchDescription = true,
}) {
  final normalized = query.toLowerCase();
  if (normalized.isEmpty) {
    return List<AcpAvailableCommand>.unmodifiable(commands);
  }

  final ranked = <({int rank, int index, AcpAvailableCommand command})>[];
  for (var i = 0; i < commands.length; i++) {
    final command = commands[i];
    final name = command.name.toLowerCase();
    final description = command.description.toLowerCase();
    int? rank;
    if (name == normalized) {
      rank = 0;
    } else if (name.startsWith(normalized)) {
      rank = 1;
    } else if (name.contains(normalized)) {
      rank = 2;
    } else if (matchDescription && description.contains(normalized)) {
      rank = 3;
    }
    if (rank != null) {
      ranked.add((rank: rank, index: i, command: command));
    }
  }

  ranked.sort((a, b) {
    final byRank = a.rank.compareTo(b.rank);
    return byRank != 0 ? byRank : a.index.compareTo(b.index);
  });

  return List<AcpAvailableCommand>.unmodifiable(
    ranked.map((entry) => entry.command),
  );
}

/// The text and caret position produced by choosing a slash command.
@immutable
class AcpSlashInsertion {
  /// Creates a slash insertion result.
  const AcpSlashInsertion({required this.text, required this.caret});

  /// The full composer text after the command is inserted.
  final String text;

  /// The caret offset within [text] after insertion.
  final int caret;

  @override
  bool operator ==(Object other) =>
      other is AcpSlashInsertion && other.text == text && other.caret == caret;

  @override
  int get hashCode => Object.hash(text, caret);

  @override
  String toString() => 'AcpSlashInsertion($text, $caret)';
}

/// Computes the composer text after inserting [command] for the active slash
/// token at [caret] (or the leading token when [caret] is omitted).
///
/// The active `/token` in [fullText] is replaced with `/<name> ` so the caret
/// lands after a single separating space, ready for arguments. Text before the
/// token is preserved verbatim, same-line text after the token keeps a single
/// separating space, and any trailing newline after the token is preserved.
AcpSlashInsertion applySlashCommand({
  required String fullText,
  required AcpAvailableCommand command,
  int? caret,
}) {
  final int tokenStart;
  final int searchFrom;
  if (caret == null) {
    final trimmedStart = fullText.length - fullText.trimLeft().length;
    tokenStart = trimmedStart;
    searchFrom = trimmedStart;
  } else {
    final clampedCaret = caret.clamp(0, fullText.length);
    final query = parseSlashQuery(fullText, caret: clampedCaret);
    tokenStart = query?.start ?? clampedCaret;
    searchFrom = clampedCaret;
  }
  final whitespace = fullText.indexOf(_whitespacePattern, searchFrom);
  final tokenEnd = whitespace >= 0 ? whitespace : fullText.length;
  final before = fullText.substring(0, tokenStart);
  final after = fullText.substring(tokenEnd);
  final trailing = after.replaceFirst(_leadingHorizontalSpacePattern, '');
  final inserted = '/${command.name} ';
  final text = '$before$inserted$trailing';
  return AcpSlashInsertion(text: text, caret: before.length + inserted.length);
}
