/// The agent's signed-in accounts (unstable `auth/status`), for display.
///
/// Account names, email addresses, and organizations are user data: they are
/// shown here and never logged or sent to telemetry.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_session_manager.dart';

/// Longest account text shown on one line before it is cut.
const _maxAccountTextCharacters = 120;

String? _clean(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return trimmed.length <= _maxAccountTextCharacters
      ? trimmed
      : '${trimmed.substring(0, _maxAccountTextCharacters - 1)}…';
}

/// The account's most readable identity: its holder's name, then email,
/// then its label.
String acpAuthAccountTitle(AcpAuthAccount account) =>
    _clean(account.name) ??
    _clean(account.email) ??
    _clean(account.label) ??
    'Account';

/// The account's other details, joined with " · ", without repeating the
/// title. `null` when there is nothing else to show.
String? acpAuthAccountDetail(AcpAuthAccount account) {
  final title = acpAuthAccountTitle(account);
  final parts = <String>[];
  for (final part in [
    _clean(account.label),
    _clean(account.email),
    _clean(account.organization),
    _clean(account.description),
  ]) {
    if (part != null && part != title && !parts.contains(part)) {
      parts.add(part);
    }
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

/// The account the agent uses by default: the first one marked active, or
/// the first one listed.
AcpAuthAccount? acpPrimaryAuthAccount(AcpAuthStatus? status) {
  final accounts = status?.accounts ?? const <AcpAuthAccount>[];
  return accounts.where((account) => account.active ?? false).firstOrNull ??
      accounts.firstOrNull;
}

/// What the chat menu says about the signed-in account.
typedef AcpSignedInSummary = ({String title, String? detail});

/// Summarizes [status] for the chat menu, or `null` unless the agent is
/// signed in and lists at least one account.
AcpSignedInSummary? acpSignedInSummary(AcpAuthStatus? status) {
  if (status?.state != AcpAuthState.authenticated) return null;
  final primary = acpPrimaryAuthAccount(status);
  if (primary == null) return null;
  final person = _clean(primary.name) ?? _clean(primary.email);
  final title = person == null
      ? 'Signed in with ${acpAuthAccountTitle(primary)}'
      : 'Signed in as $person';
  final others = status!.accounts.length - 1;
  final detail = [
    ?acpAuthAccountDetail(primary),
    if (others > 0) '+$others\u00a0more',
  ].join(' · ');
  return (title: title, detail: detail.isEmpty ? null : detail);
}

/// Opens the list of [sessionKey]'s signed-in accounts. The list follows
/// `auth/status_update` while it is open. [onRefresh], when given, adds a
/// header action to re-query the agent's auth status. [onSignOut], when given,
/// adds a sign-out button that closes the sheet first.
Future<void> showAcpAuthAccountsSheet(
  BuildContext context, {
  required AcpSessionKey sessionKey,
  required String providerLabel,
  Future<void> Function()? onRefresh,
  VoidCallback? onSignOut,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) => Consumer(
    builder: (context, ref, _) {
      final status = ref.watch(
        acpSessionManagerStateProvider.select(
          (state) =>
              state.asData?.value.byKeyValue(sessionKey.value)?.authStatus,
        ),
      );
      return AcpAuthAccountsList(
        providerLabel: providerLabel,
        status: status,
        onRefresh: onRefresh,
        onSignOut: onSignOut == null
            ? null
            : () {
                Navigator.of(context).pop();
                onSignOut();
              },
      );
    },
  ),
);

/// The accounts [status] lists, with the ones in use marked.
class AcpAuthAccountsList extends StatefulWidget {
  /// Creates the account list.
  const AcpAuthAccountsList({
    required this.providerLabel,
    required this.status,
    this.onRefresh,
    this.onSignOut,
    super.key,
  });

  /// Agent name for the heading.
  final String providerLabel;

  /// Latest sign-in state.
  final AcpAuthStatus? status;

  /// Re-queries the agent's sign-in state, when supported.
  final Future<void> Function()? onRefresh;

  /// Signs the agent out, when it supports that.
  final VoidCallback? onSignOut;

  @override
  State<AcpAuthAccountsList> createState() => _AcpAuthAccountsListState();
}

class _AcpAuthAccountsListState extends State<AcpAuthAccountsList> {
  var _refreshing = false;

  Future<void> _refresh() async {
    final onRefresh = widget.onRefresh;
    if (onRefresh == null || _refreshing) return;
    setState(() => _refreshing = true);
    try {
      await onRefresh();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final signedIn = widget.status?.state == AcpAuthState.authenticated;
    final accounts = signedIn
        ? widget.status!.accounts
        : const <AcpAuthAccount>[];
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                FluttyTheme.spacingMd,
                FluttyTheme.spacingSm,
                FluttyTheme.spacingSm,
                FluttyTheme.spacingSm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${widget.providerLabel} account${accounts.length == 1 ? '' : 's'}',
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (widget.onRefresh != null)
                    IconButton(
                      tooltip: 'Refresh sign-in status',
                      onPressed: _refreshing
                          ? null
                          : () => unawaited(_refresh()),
                      icon: _refreshing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh),
                    ),
                ],
              ),
            ),
            if (accounts.isEmpty)
              Padding(
                padding: const EdgeInsets.all(FluttyTheme.spacingMd),
                child: Text(
                  signedIn ? 'Signed in.' : 'Not signed in.',
                  style: muted,
                ),
              ),
            for (final account in accounts)
              _AccountTile(account: account, muted: muted),
            if (widget.onSignOut != null)
              Padding(
                padding: const EdgeInsets.all(FluttyTheme.spacingMd),
                child: OutlinedButton.icon(
                  onPressed: widget.onSignOut,
                  icon: const Icon(Icons.logout),
                  label: Text('Sign out of ${widget.providerLabel}'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _AccountTile extends StatelessWidget {
  const _AccountTile({required this.account, required this.muted});

  final AcpAuthAccount account;
  final TextStyle? muted;

  @override
  Widget build(BuildContext context) {
    final detail = acpAuthAccountDetail(account);
    final active = account.active ?? false;
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: const Icon(Icons.account_circle_outlined),
      title: Text(acpAuthAccountTitle(account)),
      subtitle: detail == null ? null : Text(detail, style: muted),
      trailing: active
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.check, size: 16, color: scheme.primary),
                const SizedBox(width: FluttyTheme.spacingXs),
                Text('In use', style: muted),
              ],
            )
          : null,
    );
  }
}
