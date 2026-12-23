import 'package:flutter/widget_previews.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/agent_usage.dart';
import 'agent_usage_reset.dart';

/// Compact account quotas under an installed runtime's version information.
class AgentUsageSummary extends StatelessWidget {
  /// Creates a summary with optional details and an injectable clock.
  const AgentUsageSummary({
    required this.usage,
    this.checking = false,
    this.expanded = false,
    this.onExpand,
    this.now,
    this.usageId,
    this.onRedeem,
    this.resettingKey,
    super.key,
  });

  /// Most recent account snapshot.
  final AgentUsage? usage;

  /// Whether a new check is in progress.
  final bool checking;

  /// Whether to include counts, snapshot age, and reset credits.
  final bool expanded;

  /// Opens the details in the enclosing runtime row.
  final VoidCallback? onExpand;

  /// Installed CLI whose account is shown.
  final String? usageId;

  /// Redeems an explicitly confirmed reset.
  final Future<AgentResetOutcome> Function(String)? onRedeem;

  /// A reset request is pending.
  final String? resettingKey;

  /// Test clock, otherwise the current local time.
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final snapshot = usage;
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: scheme.onSurfaceVariant);
    Widget more(int count) {
      if (onExpand == null) return Text(_moreDetailsLabel(count), style: style);
      return TextButton(
        onPressed: onExpand,
        style: TextButton.styleFrom(
          padding: EdgeInsets.zero,
          minimumSize: const Size(48, 48),
          foregroundColor: scheme.onSurfaceVariant,
        ),
        child: Text('Show $count more ${count == 1 ? 'detail' : 'details'}'),
      );
    }

    final clock = now ?? DateTime.now();
    final retryAt = snapshot?.retryAt;
    String? retryLabel;
    if (!checking &&
        (snapshot?.isRateLimited ?? false) &&
        retryAt != null &&
        retryAt.isAfter(clock)) {
      final local = retryAt.toLocal();
      final localNow = clock.toLocal();
      final localizations = MaterialLocalizations.of(context);
      final time = localizations.formatTimeOfDay(
        TimeOfDay.fromDateTime(local),
        alwaysUse24HourFormat:
            MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
      );
      final sameDay =
          local.year == localNow.year &&
          local.month == localNow.month &&
          local.day == localNow.day;
      final when = sameDay
          ? time
          : '${localizations.formatShortDate(local)}, $time';
      retryLabel = 'Next usage check after $when';
    }
    if (checking && snapshot == null) {
      // Same metrics as one quota window below, so the most common result
      // fills this space instead of pushing every later row down.
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Checking usage…',
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 12,
                color: scheme.onSurfaceVariant,
              ),
            ),
            ExcludeSemantics(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: SizedBox(
                        height: 4,
                        width: double.infinity,
                        child: ColoredBox(
                          color: scheme.onSurface.withValues(alpha: 0.16),
                        ),
                      ),
                    ),
                  ),
                  // Holds the reset line's height; an empty Text lays out at 0.
                  Text(' ', style: style),
                ],
              ),
            ),
          ],
        ),
      );
    }
    if (snapshot == null || snapshot.status != AgentUsageStatus.available) {
      final notices = snapshot?.notices ?? const <AgentUsageNotice>[];
      final visible = expanded ? notices : notices.take(1);
      final hidden = notices.length - visible.length;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (checking || snapshot == null || snapshot.notices.isEmpty)
            Text(
              checking ? 'Checking usage…' : _statusLabel(snapshot?.status),
              style: style,
            ),
          if (!checking && snapshot != null)
            for (final notice in visible)
              Text(
                '${notice.provider} · ${_statusLabel(notice.status)}',
                style: style,
              ),
          if (!checking && hidden > 0) more(hidden),
          if (retryLabel != null) Text(retryLabel, style: style),
        ],
      );
    }
    final resets = usageId == null
        ? const <AgentUsageReset>[]
        : agentUsageResets(usageId!, snapshot, clock);
    // Show one normal allowance, but never hide a limit that requires a
    // decision. The open view retains the provider's original order.
    bool atLimit(AgentUsageWindow window) =>
        !window.unlimited &&
        (window.restricted == true || (window.usedPercent ?? 0) >= 100) &&
        (window.resetsAt?.isAfter(clock) ?? true);
    final reached = snapshot.windows.where(atLimit).toList(growable: false);
    final windows = expanded
        ? snapshot.windows
        : reached.isNotEmpty
        ? reached
        : snapshot.windows.take(1);
    final showInventory = expanded || reached.isNotEmpty || resets.length <= 1;
    final notices = expanded ? snapshot.notices : snapshot.notices.take(1);
    final hidden =
        snapshot.windows.length +
        snapshot.notices.length -
        windows.length -
        notices.length +
        (showInventory ? 0 : resets.length);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final window in windows) ...[
          Builder(
            builder: (context) {
              final resetPassed =
                  window.resetsAt != null && !window.resetsAt!.isAfter(clock);
              final exhausted = atLimit(window);
              final remainingPercent = window.usedPercent == null
                  ? null
                  : (100 - window.usedPercent!).clamp(0.0, 100.0);
              final amount = window.unlimited
                  ? 'Unlimited'
                  : window.usedPercent != null
                  ? '${_number(remainingPercent!)}% remaining'
                  : window.remaining != null
                  ? '${_amount(window.remaining!, window.unit)} remaining'
                  : window.restricted != null
                  ? resetPassed
                        ? 'Previous limit status'
                        : window.restricted!
                        ? 'Usage restricted'
                        : 'No restriction reported'
                  : 'Usage amount not reported';
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${window.label} · $amount${exhausted && (window.usedPercent ?? window.remaining) != null ? ' · Limit reached' : ''}',
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12,
                        color: exhausted
                            ? scheme.onTertiaryContainer
                            : scheme.onSurfaceVariant,
                        fontWeight: exhausted ? FontWeight.w600 : null,
                      ),
                    ),
                    if (!window.unlimited && remainingPercent != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: LinearProgressIndicator(
                            value: remainingPercent / 100,
                            minHeight: 4,
                            backgroundColor: scheme.onSurface.withValues(
                              alpha: 0.16,
                            ),
                            color: resetPassed
                                ? scheme.outline
                                : remainingPercent <= 15
                                ? scheme.onTertiaryContainer
                                : scheme.onSurfaceVariant,
                            semanticsLabel:
                                '${window.label} allowance remaining',
                            semanticsValue: '${_number(remainingPercent)}%',
                          ),
                        ),
                      ),
                    if (expanded && (window.usedPercent ?? 0) > 100)
                      Text(
                        '${_number(window.usedPercent!)}% used including overage',
                        style: style,
                      ),
                    if (!window.unlimited &&
                        (window.remaining == null ||
                            window.usedPercent != null ||
                            window.used != null ||
                            window.limit != null ||
                            window.restricted != null ||
                            window.resetsAt != null))
                      Text(
                        agentUsageResetLabel(context, window.resetsAt, clock),
                        style: style,
                      ),
                    if (expanded && window.used != null && window.limit != null)
                      Text(
                        '${_amount(window.used!, window.unit)} / ${_amount(window.limit!, window.unit)}',
                        style: style,
                      ),
                    if (expanded && window.overageAllowed)
                      Text('Additional paid usage allowed', style: style),
                  ],
                ),
              );
            },
          ),
        ],
        for (final notice in notices)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '${notice.provider} · ${_statusLabel(notice.status)}',
              style: style,
            ),
          ),
        if (hidden > 0) more(hidden),
        if (retryLabel != null) Text(retryLabel, style: style),
        if (showInventory)
          for (final reset in resets)
            AgentUsageResetRow(
              key: ValueKey((
                reset.account,
                reset.grant?.group,
                reset.exhausted?.label,
                reset.exhausted?.resetsAt,
              )),
              reset: reset,
              expanded: expanded,
              primary:
                  resets.firstWhere((r) => r.account == reset.account) == reset,
              onRedeem: checking || resettingKey != null ? null : onRedeem,
              busy: resettingKey != null && resettingKey == reset.key,
            ),
        if (resets.isEmpty && expanded && snapshot.resetCredits != null)
          Text(
            '${snapshot.resetCredits} ${snapshot.resetCredits == 1 ? 'reset' : 'resets'} available',
            style: style,
          ),
        if (snapshot.checkedAt != null &&
            (expanded || checking || snapshot.isRateLimited))
          Text(
            checking
                ? 'Updating usage…'
                : 'Usage checked ${_age(clock.difference(snapshot.checkedAt!))}',
            style: style,
          ),
      ],
    );
  }
}

String _moreDetailsLabel(int count) =>
    '$count more usage ${count == 1 ? 'detail' : 'details'} · expand above';

String _statusLabel(AgentUsageStatus? status) => switch (status) {
  AgentUsageStatus.unsupported => 'Usage reporting not supported',
  AgentUsageStatus.notReported => 'Quota not reported by provider',
  AgentUsageStatus.noAccounts => 'No accounts found in saved credentials',
  AgentUsageStatus.runtimeUnavailable =>
    'Usage checks need Node.js on the host',
  AgentUsageStatus.needsRunning => 'Start the agent on the host to check usage',
  AgentUsageStatus.signInRequired => 'Usage unavailable · sign in on the host',
  AgentUsageStatus.rateLimited => 'Usage check rate limited · try again later',
  _ => 'Usage unavailable · re-check to retry',
};

final _currencyCode = RegExp(r'^[A-Z]{3}$');

String _amount(double value, String? unit) => switch (unit) {
  null => _number(value),
  'USD' => '\$${value.toStringAsFixed(2)}',
  // A currency code stands before the amount, any other unit after it.
  _ when _currencyCode.hasMatch(unit) => '$unit ${value.toStringAsFixed(2)}',
  _ => '${_number(value)} $unit',
};

String _number(double value) => value == value.roundToDouble()
    ? value.toInt().toString()
    : value.toStringAsFixed(1);

String _age(Duration age) => age.inMinutes < 1
    ? 'just now'
    : age.inMinutes < 60
    ? '${age.inMinutes} min ago'
    : '${age.inHours} hr ago';

/// When an allowance resets, such as "Resets Dec 24, 2026, 9:00 AM".
String agentUsageResetLabel(
  BuildContext context,
  DateTime? reset,
  DateTime now,
) {
  if (reset == null) return 'Reset time not reported';
  if (!reset.isAfter(now)) return 'Reset time passed · re-check usage';
  final local = reset.toLocal();
  final date = MaterialLocalizations.of(context).formatShortDate(local);
  final time = MaterialLocalizations.of(context).formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
  return 'Resets $date, $time';
}

/// Illustrative usage values for previewing narrow layouts.
@Preview(name: 'Agent usage', size: Size(320, 240))
Widget agentUsagePreview() => MaterialApp(
  theme: FluttyTheme.light,
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(16),
      child: AgentUsageSummary(
        expanded: true,
        usage: AgentUsage(
          status: AgentUsageStatus.available,
          checkedAt: DateTime.now(),
          resetCredits: 2,
          windows: [
            AgentUsageWindow(
              label: '5 hours',
              usedPercent: 100,
              resetsAt: DateTime.now().add(const Duration(hours: 2)),
            ),
            AgentUsageWindow(
              label: 'Weekly',
              usedPercent: 42,
              resetsAt: DateTime.now().add(const Duration(days: 3)),
            ),
          ],
        ),
      ),
    ),
  ),
);

/// Illustrative failed accounts for checking compact and expanded disclosure.
@Preview(name: 'Unavailable usage', size: Size(320, 240))
Widget unavailableAgentUsagePreview() => MaterialApp(
  theme: FluttyTheme.light,
  home: const Scaffold(
    body: Padding(
      padding: EdgeInsets.all(16),
      child: AgentUsageSummary(
        usage: AgentUsage(
          status: AgentUsageStatus.unavailable,
          notices: [
            AgentUsageNotice(
              provider: 'Anthropic',
              status: AgentUsageStatus.signInRequired,
            ),
            AgentUsageNotice(
              provider: 'OpenAI Codex',
              status: AgentUsageStatus.unavailable,
            ),
          ],
        ),
      ),
    ),
  ),
);
