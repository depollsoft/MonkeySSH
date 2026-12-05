import 'agent_catalog.dart';

/// Extracts a normalized version from common CLI output.
String? parseAgentVersion(String output) {
  for (final descriptor in agentCatalog) {
    final pattern = descriptor.identity.versionOutputPattern;
    if (pattern == null) continue;
    final match = pattern.firstMatch(output);
    if (match != null) return match.group(1);
  }
  final match = RegExp(
    r'(?<![A-Za-z0-9.])[vV]?(\d+(?:\.\d+){1,3}(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)',
  ).firstMatch(output.replaceAll(RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), ''));
  return match?.group(1);
}

/// Compares two semantic-style versions.
///
/// Returns a negative value when [left] is older than [right].
int compareAgentVersions(String left, String right) {
  ({List<int> numbers, String? pre}) split(String value) {
    final coreAndPre = value.replaceFirst(RegExp('^[vV]'), '').split('+').first;
    final dash = coreAndPre.indexOf('-');
    final core = dash < 0 ? coreAndPre : coreAndPre.substring(0, dash);
    return (
      numbers: core.split('.').map((part) => int.tryParse(part) ?? 0).toList(),
      pre: dash < 0 ? null : coreAndPre.substring(dash + 1),
    );
  }

  final a = split(left);
  final b = split(right);
  final count = a.numbers.length > b.numbers.length
      ? a.numbers.length
      : b.numbers.length;
  for (var index = 0; index < count; index++) {
    final av = index < a.numbers.length ? a.numbers[index] : 0;
    final bv = index < b.numbers.length ? b.numbers[index] : 0;
    if (av != bv) return av.compareTo(bv);
  }
  if (a.pre == b.pre) return 0;
  if (a.pre == null) return 1;
  if (b.pre == null) return -1;
  // Muse release revisions use R-prefixed integers, not lexical prereleases.
  if (RegExp(r'^R\d+(?:\.\d+)?$').hasMatch(a.pre!) &&
      RegExp(r'^R\d+(?:\.\d+)?$').hasMatch(b.pre!)) {
    return compareAgentVersions(a.pre!.substring(1), b.pre!.substring(1));
  }
  final aParts = a.pre!.split('.');
  final bParts = b.pre!.split('.');
  for (var index = 0; index < aParts.length && index < bParts.length; index++) {
    final av = aParts[index];
    final bv = bParts[index];
    if (av == bv) continue;
    final an = int.tryParse(av);
    final bn = int.tryParse(bv);
    if (an != null && bn != null) return an.compareTo(bn);
    if (an != null) return -1;
    if (bn != null) return 1;
    return av.compareTo(bv);
  }
  return aParts.length.compareTo(bParts.length);
}
