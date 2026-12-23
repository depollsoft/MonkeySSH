/// The usage limits an agent reports for its account (unstable
/// `quota/status`), for display.
///
/// Quota is account data: it is shown here and never logged or sent to
/// telemetry.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_quota.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/models/agent_usage.dart';
import '../../domain/services/acp_session_manager.dart';
import 'acp_markdown.dart' show launchAcpLink;
import 'agent_usage_summary.dart';

/// Opens the usage limits [sessionKey]'s agent reports. The agent is asked
/// for the current figures once, and the sheet follows its updates.
Future<void> showAcpQuotaSheet(
  BuildContext context, {
  required AcpSessionKey sessionKey,
  required String providerLabel,
}) {
  unawaited(
    ProviderScope.containerOf(
      context,
      listen: false,
    ).read(acpSessionManagerProvider).refreshQuota(sessionKey),
  );
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => Consumer(
      builder: (context, ref, _) => AcpQuotaView(
        providerLabel: providerLabel,
        quota: ref.watch(
          acpSessionManagerStateProvider.select(
            (state) => state.asData?.value.byKeyValue(sessionKey.value)?.quota,
          ),
        ),
      ),
    ),
  );
}

/// Every pool of [quota] in the agent's order, with its meters.
class AcpQuotaView extends StatelessWidget {
  /// Creates the list of usage limits.
  const AcpQuotaView({
    required this.providerLabel,
    required this.quota,
    this.now,
    super.key,
  });

  /// Agent name for the heading.
  final String providerLabel;

  /// The latest snapshot, or null while the agent reports none.
  final AcpQuotaSnapshot? quota;

  /// Test clock, otherwise the current time.
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final pools = quota?.pools ?? const <AcpQuotaPool>[];
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          FluttyTheme.spacingSm,
          FluttyTheme.spacingMd,
          FluttyTheme.spacingMd,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '$providerLabel usage limits',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            if (pools.isEmpty)
              Text('The agent reports no usage limits.', style: muted),
            for (final pool in pools) _Pool(pool: pool, muted: muted, now: now),
          ],
        ),
      ),
    );
  }
}

class _Pool extends StatelessWidget {
  const _Pool({required this.pool, required this.muted, required this.now});

  final AcpQuotaPool pool;
  final TextStyle? muted;
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final state = switch (pool.state) {
      AcpQuotaPoolState.exhausted => 'Used up',
      AcpQuotaPoolState.unavailable => 'Not available',
      AcpQuotaPoolState.available || null => null,
    };
    final url = pool.url;
    return Padding(
      padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              [pool.title, ?state].join(' · '),
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          if (pool.description case final description?)
            Text(description, style: muted),
          const SizedBox(height: FluttyTheme.spacingXs),
          if (pool.meters.isNotEmpty)
            AgentUsageSummary(
              expanded: true,
              now: now,
              usage: AgentUsage(
                status: AgentUsageStatus.available,
                windows: [
                  for (final meter in pool.meters)
                    meter.toUsageWindow(meter.title),
                ],
              ),
            ),
          if (url != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () => unawaited(launchAcpLink(url.toString())),
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(48, 48),
                ),
                child: Text('Open on ${url.host}'),
              ),
            ),
        ],
      ),
    );
  }
}
