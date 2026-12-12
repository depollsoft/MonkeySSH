import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_usage_limit.dart';
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/agent_usage.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/ssh_service.dart';
import '../providers/agent_usage_rings_provider.dart';
import 'acp_floating_surface.dart';
import 'acp_tool_chrome.dart' show AcpCardMetrics;
import 'acp_turn_recovery_banner.dart' show AcpNoticeLayout;
import 'agent_usage_reset.dart';

/// A single follow-up to a failed turn, independent of periodic usage rings.
class AcpUsageResetBanner extends ConsumerStatefulWidget {
  /// Key this by the originating prompt error.
  const AcpUsageResetBanner({
    required super.key,
    required this.session,
    required this.failedAt,
    required this.target,
    required this.onDismiss,
    required this.isCurrent,
    this.onReviewing,
  });

  /// The chat's own SSH connection.
  final SshSession session;

  /// When the visible turn failed, for detecting a pre-failure cached read.
  final DateTime failedAt;

  /// Confirmed provider and budget from this turn.
  final AcpResetTarget target;

  /// Suppress this notice until a new failed prompt.
  final VoidCallback onDismiss;

  /// Identifies the temporary route used to confirm this particular offer.
  final ValueChanged<bool>? onReviewing;

  /// Stops pending work if the initiating session changes.
  final bool Function() isCurrent;

  @override
  ConsumerState<AcpUsageResetBanner> createState() =>
      _AcpUsageResetBannerState();
}

class _AcpUsageResetBannerState extends ConsumerState<AcpUsageResetBanner> {
  AgentUsageReset? _offer;
  Timer? _expiry;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_check()));
  }

  bool _current() =>
      mounted &&
      widget.isCurrent() &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _check({bool recheck = false}) async {
    if (!_current() ||
        ModalRoute.isCurrentOf(context) == false ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    final target = widget.target;
    final session = widget.session;
    try {
      final usage = await ref
          .read(agentManagementServiceProvider)
          .readUsageForTool(
            session,
            target.tool,
            forceRefresh: true,
            shouldContinue: _current,
          );
      if (!_current() || usage == null) return;
      final now = DateTime.now();
      final offer = resetForFailedTurn(target, usage, now);
      if (offer == null) {
        // A just-polled 99% reading may predate the failed request. Give
        // this failure one more read after the shared refresh floor.
        final checked = usage.checkedAt;
        if (!recheck &&
            !usage.isRateLimited &&
            usage.status == AgentUsageStatus.available &&
            checked != null &&
            checked.isBefore(widget.failedAt)) {
          final wait = checked
              .add(agentUsageForcedRefreshInterval)
              .difference(now);
          _expiry = Timer(
            wait.isNegative ? Duration.zero : wait,
            () => unawaited(_check(recheck: true)),
          );
        }
        return;
      }
      final deadline = [
        widget.failedAt.add(agentUsageRefreshInterval(target.tool)),
        ?offer.expiresAt,
        ?offer.exhausted?.resetsAt,
      ].reduce((a, b) => a.isBefore(b) ? a : b);
      if (!deadline.isAfter(now)) {
        widget.onDismiss();
        return;
      }
      _expiry = Timer(deadline.difference(now), widget.onDismiss);
      setState(() => _offer = offer);
    } on Object {
      // A best-effort lookup must never replace the original prompt error.
    }
  }

  @override
  void dispose() {
    _expiry?.cancel();
    super.dispose();
  }

  Future<AgentResetOutcome> _redeem(String key) async {
    if (!_current() || _busy) return AgentResetOutcome.changed;
    setState(() => _busy = true);
    final session = widget.session;
    final tool = widget.target.tool;
    final service = ref.read(agentManagementServiceProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      return await service.consumeUsageReset(
        session,
        agentDescriptorFor(tool).identity.usageId,
        key,
      );
    } finally {
      // An uncertain write can still have spent a credit. Reload even if
      // the user closed this banner or disabled the usage rings.
      try {
        await service.readUsageForTool(session, tool, forceRefresh: true);
      } on Object {
        // A failed read must not change the result of the write.
      }
      final rings = agentUsageRingsProvider((
        session: session,
        tool: tool,
        modelProvider: null,
      ));
      container.invalidate(rings);
      if (mounted) widget.onDismiss();
    }
  }

  @override
  Widget build(BuildContext context) {
    final reset = _offer;
    if (reset == null) return const SizedBox.shrink();
    final action = reset.key != null ? 'Review' : 'Open usage';
    final budget = reset.exhausted!.label;
    final label = reset.account == 'Claude' || reset.account == 'Codex'
        ? '${reset.account} · $budget'
        : budget;
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      liveRegion: true,
      child: AcpFloatingSurface(
        surfaceKey: const ValueKey('acp-usage-reset'),
        child: Padding(
          padding: const EdgeInsetsDirectional.only(
            start: AcpCardMetrics.inset,
            top: FluttyTheme.spacingXs,
            bottom: FluttyTheme.spacingXs,
          ),
          child: AcpNoticeLayout(
            icon: Icon(
              Icons.restore_rounded,
              size: AcpCardMetrics.leadingExtent,
              color: scheme.onSurfaceVariant,
            ),
            message: Text(
              '$label\n${_busy ? 'Resetting…' : reset.countLabel}',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurface),
            ),
            actionLabels: [action],
            actions: [
              TextButton(
                onPressed: _busy
                    ? null
                    : () {
                        if (!_current()) return;
                        if (reset.key != null) {
                          final reviewing = widget.onReviewing;
                          reviewing?.call(true);
                          unawaited(
                            reviewUsageReset(
                              context,
                              reset,
                              _redeem,
                              onDialogClosed: () => reviewing?.call(false),
                            ),
                          );
                        } else {
                          unawaited(openUsageSettings(context, reset));
                          widget.onDismiss();
                        }
                      },
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                child: Text(action),
              ),
              IconButton(
                tooltip: 'Dismiss reset offer',
                onPressed: widget.onDismiss,
                icon: const Icon(Icons.close_rounded, size: 18),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
