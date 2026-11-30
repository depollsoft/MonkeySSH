/// Initial config option values for a new session (unstable ACP
/// `session/options` plus `configOptions` on `session/new`).
library;

import 'acp_protocol.dart';

/// The values of [picks] that differ from what [listed] would start with,
/// in the order [listed] has them, ready to send as a setup request's
/// `configOptions`.
///
/// The agent applies the entries in list order, so a model is set before a
/// reasoning level the model decides on. Only select (`String`) and boolean
/// (`bool`) options are sent; a pick for an option [listed] does not have,
/// or of the wrong type, is dropped.
Map<String, Object> acpInitialConfigOptionPicks(
  List<AcpSessionConfigOption> listed,
  Map<String, Object> picks,
) => <String, Object>{
  for (final option in listed)
    if (picks[option.id] case final value?)
      if (switch (option) {
        AcpSelectConfigOption(:final currentValue) =>
          value is String && value != currentValue,
        AcpBooleanConfigOption(:final currentValue) =>
          value is bool && value != currentValue,
        AcpUnknownConfigOption() => false,
      })
        option.id: value,
};

/// The config ids in [sent] whose value the new session does not have, by
/// the setup response's [result].
///
/// The agent ignores an entry whose id it no longer knows or whose value it
/// no longer allows, and reports what the session actually has, so a value
/// that differs (or an option the response leaves out) was not applied.
List<String> acpIgnoredInitialConfigOptions(
  Map<String, Object> sent,
  List<AcpSessionConfigOption> result,
) {
  final applied = <String, Object>{
    for (final option in result)
      option.id: switch (option) {
        AcpSelectConfigOption(:final currentValue) => currentValue,
        AcpBooleanConfigOption(:final currentValue) => currentValue,
        AcpUnknownConfigOption() => const Object(),
      },
  };
  return [
    for (final MapEntry(:key, :value) in sent.entries)
      if (applied[key] != value) key,
  ];
}

/// A short notice naming the options in [ignored] that the agent did not
/// apply, using the names in [options] (the id only when an option has no
/// name). `null` when nothing was ignored.
String? acpIgnoredInitialConfigNotice(
  List<String> ignored,
  List<AcpSessionConfigOption> options,
) {
  if (ignored.isEmpty) return null;
  final names = <String>[
    for (final id in ignored)
      switch (options.where((option) => option.id == id).firstOrNull?.name) {
        final name? when name.trim().isNotEmpty => name.trim(),
        _ => id,
      },
  ];
  final listed = names.length == 1
      ? names.single
      : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
  return names.length == 1
      ? 'The agent didn’t apply your $listed choice and kept its own.'
      : 'The agent didn’t apply your $listed choices and kept its own.';
}
