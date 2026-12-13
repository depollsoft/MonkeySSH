import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../domain/models/agent_usage.dart';
import 'terminal_overlay_focus.dart';

/// One account's balance and the action applicable to that account.
class AgentUsageResetRow extends StatefulWidget {
  /// Shows the offer inline so the alternative scheduled refill stays visible.
  const AgentUsageResetRow({
    required this.reset,
    required this.expanded,
    required this.onRedeem,
    required this.busy,
    required this.primary,
    super.key,
  });

  /// The account and any verified credit.
  final AgentUsageReset reset;

  /// Only one automatic suggestion per account. All choices remain in details.
  final bool primary;

  /// Whether to show options before exhaustion.
  final bool expanded;

  /// Disabled while another action is running.
  final Future<AgentResetOutcome> Function(String)? onRedeem;

  /// A redemption is pending.
  final bool busy;

  @override
  State<AgentUsageResetRow> createState() => _AgentUsageResetRowState();
}

class _AgentUsageResetRowState extends State<AgentUsageResetRow> {
  bool _dismissed = false;

  @override
  Widget build(BuildContext context) {
    final AgentUsageResetRow(:reset, :expanded, :busy, :onRedeem) = widget;
    final theme = Theme.of(context);
    final count = reset.credits;
    final direct = reset.key != null;
    final showAction =
        count != 0 &&
        (expanded ||
            (widget.primary && !_dismissed && reset.exhausted != null));
    if (!showAction && !expanded && (count ?? 0) == 0) {
      return const SizedBox.shrink();
    }
    final highlighted = widget.primary && reset.offerNow;
    final name = reset.account;
    final prefix = name == 'Claude' || name == 'Codex' ? '' : '$name · ';
    final label = count == null
        ? '${prefix}Check for resets'
        : '$prefix${reset.countLabel}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: highlighted ? FontWeight.w600 : null,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
                if (reset.expiresAt case final expiry? when reset.grant != null)
                  Text(
                    '${reset.grant!.count == count ? 'Expires' : 'Next expires'} ${MaterialLocalizations.of(context).formatShortDate(expiry.toLocal())}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            if (showAction)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  if (direct)
                    FilledButton.icon(
                      onPressed: onRedeem == null
                          ? null
                          : () => reviewUsageReset(context, reset, onRedeem),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        backgroundColor: highlighted
                            ? null
                            : theme.colorScheme.surface,
                        foregroundColor: highlighted
                            ? null
                            : theme.colorScheme.onSurface,
                        side: highlighted
                            ? null
                            : BorderSide(
                                color: theme.colorScheme.outlineVariant,
                              ),
                      ),
                      icon: busy
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.restore_rounded, size: 18),
                      label: Text(
                        busy ? 'Resetting…' : 'Use reset',
                        semanticsLabel: !busy && reset.grant != null
                            ? 'Use ${reset.grant!.kind.label} reset'
                            : null,
                      ),
                    )
                  else
                    TextButton.icon(
                      onPressed: () => openUsageSettings(context, reset),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 48),
                      ),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: Text(
                        reset.claude ? 'Claude usage' : 'ChatGPT usage',
                      ),
                    ),
                  if (!expanded && !busy)
                    IconButton(
                      tooltip: 'Dismiss reset offer',
                      onPressed: () => setState(() => _dismissed = true),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// Opens only an app-defined destination. No account data accompanies the URL.
Future<void> openUsageSettings(BuildContext context, AgentUsageReset reset) =>
    _openSettings(ScaffoldMessenger.of(context), reset);

Future<void> _openSettings(
  ScaffoldMessengerState messenger,
  AgentUsageReset reset,
) async {
  try {
    if (await launchUrl(reset.settings, mode: LaunchMode.externalApplication)) {
      return;
    }
  } on Object {
    // A device may not have a browser.
  }
  if (!messenger.mounted) return;
  messenger.showSnackBar(
    SnackBar(content: Text('Open ${reset.settings} to check for resets.')),
  );
}

/// Always confirm a host-side write, even when the limit prompted the offer.
Future<void> reviewUsageReset(
  BuildContext context,
  AgentUsageReset reset,
  Future<AgentResetOutcome> Function(String) redeem, {
  VoidCallback? onDialogClosed,
}) async {
  final key = reset.key;
  if (key == null) return;
  final provider = reset.account;
  final grant = reset.grant;
  final messenger = ScaffoldMessenger.of(context);
  final approved = await showDialog<bool>(
    context: context,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (context) {
      String when(DateTime time) {
        final local = time.toLocal();
        return '${MaterialLocalizations.of(context).formatShortDate(local)}, '
            '${TimeOfDay.fromDateTime(local).format(context)}';
      }

      final type = grant == null ? '' : '${grant.kind.label} ';
      final cost = reset.credits == 1
          ? 'your last ${type}reset'
          : '1 of your ${reset.credits} ${type}resets';
      final refill = reset.exhausted?.resetsAt ?? reset.nextRefill;
      final expiry = grant == null ? reset.expiresAt : grant.expiresAt;
      return AlertDialog(
        scrollable: true,
        title: Text(
          grant == null
              ? 'Reset Codex usage?'
              : 'Use a ${grant.kind.label} reset?',
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Text(
            [
              if (grant != null) _claudeEffect(grant),
              'This uses $cost for the $provider account on this host. You can’t undo it.',
              if (refill != null) 'Scheduled refill\n${when(refill)}',
              if (expiry != null) 'Reset expires\n${when(expiry)}',
            ].join('\n\n'),
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: Theme.of(context).colorScheme.onSurface),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Use 1 reset'),
          ),
        ],
      );
    },
  ).whenComplete(() => onDialogClosed?.call());
  if (approved != true || !context.mounted) return;
  AgentResetOutcome result;
  try {
    result = await redeem(key);
  } on Object {
    result = AgentResetOutcome.unknown;
  }
  if (!messenger.mounted) return;
  final message = switch (result) {
    AgentResetOutcome.reset =>
      '$provider reset applied. Usage may take a moment to update.',
    AgentResetOutcome.nothingToReset => '$provider doesn’t need a reset yet.',
    AgentResetOutcome.noCredit => 'No matching $provider reset available.',
    AgentResetOutcome.alreadyRedeemed =>
      'That $provider reset was already used.',
    AgentResetOutcome.cooldown =>
      '$provider needs more time. Check usage again later.',
    AgentResetOutcome.changed =>
      'Usage changed. Review the latest limits before trying again.',
    AgentResetOutcome.unknown =>
      'Couldn’t confirm the reset. Check $provider usage before trying again.',
  };
  messenger.showSnackBar(
    SnackBar(
      content: Text(message),
      persist: false,
      action: grant != null && result != AgentResetOutcome.reset
          ? SnackBarAction(
              label: 'Open usage',
              onPressed: () => _openSettings(messenger, reset),
            )
          : null,
    ),
  );
}

String _claudeEffect(ClaudeResetGrant grant) {
  if (grant.kind == ClaudeResetKind.fable) {
    final session = grant.clears.contains('session')
        ? ' and the 5-hour allowance'
        : '';
    return 'Refills Fable$session. Usage from other models still counts toward the weekly limit.';
  }
  final names = [
    if (grant.clears.contains('session')) '5-hour',
    if (grant.clears.contains('weekly')) 'weekly',
    if (grant.clears.contains('fable')) 'Fable',
    if (grant.clears.contains('sonnet')) 'Sonnet',
    if (grant.clears.contains('opus')) 'Opus',
  ];
  if (names.length == 1) return 'Refills the ${names.single} allowance.';
  return 'Refills the ${names.take(names.length - 1).join(', ')} and ${names.last} allowances.';
}
