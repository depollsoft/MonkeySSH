import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/acp_quota.dart';
import '../../domain/models/agent_catalog.dart';
import '../../domain/models/agent_usage.dart';
import '../../domain/models/agent_usage_rings.dart';
import '../../domain/models/monetization.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/agent_management_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';

/// Session identity, rather than only connection ID, prevents reconnect reuse.
typedef AgentUsageRingRequest = ({
  SshSession session,
  AgentLaunchTool tool,
  String? modelProvider,
});

/// Clock used for reset boundaries and snapshot freshness.
final agentUsageRingsClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// Pro entitlement and the loaded, persisted preference must both allow checks.
final agentUsageRingsEnabledProvider = Provider<bool>((ref) {
  final access =
      ref.watch(monetizationStateProvider).asData?.value ??
      ref.watch(monetizationServiceProvider).currentState;
  return access.allowsFeature(MonetizationFeature.agentUsageRings) &&
      (ref.watch(showUsageRingsProvider).asData?.value ?? false);
});

/// The newest usage limits a live chat of an agent on a host reported for its
/// account, or null when no chat reports any.
final chatQuotaProvider = Provider.autoDispose
    .family<AcpQuotaSnapshot?, ({int hostId, AgentLaunchTool tool})>((
      ref,
      request,
    ) {
      final manager = ref.watch(acpSessionManagerProvider);
      return ref.watch(
        acpSessionManagerStateProvider.select(
          (state) => _newestChatQuota(
            state.asData?.value ?? manager.state,
            request.hostId,
            request.tool,
          ),
        ),
      );
    });

AcpQuotaSnapshot? _newestChatQuota(
  AcpSessionManagerState state,
  int hostId,
  AgentLaunchTool tool,
) {
  AcpQuotaSnapshot? newest;
  for (final session in state.sessions) {
    final quota = session.quota;
    if (quota == null ||
        session.key.hostId != hostId ||
        !session.isLive ||
        agentDescriptorForAcpProviderId(session.key.providerId)
                ?.identity
                .tool !=
            tool ||
        !(newest?.receivedAt.isBefore(quota.receivedAt) ?? true)) {
      continue;
    }
    newest = quota;
  }
  return newest;
}

/// Shared, visible-subscriber-only refresh of the current agent's account quotas.
/// The icon subscribes only while its route, ticker, and app are active.
final agentUsageRingsProvider = StreamProvider.autoDispose
    .family<AgentUsageRings?, AgentUsageRingRequest>((ref, request) {
      if (!supportsAgentUsageRings(
            request.tool,
            modelProvider: request.modelProvider,
          ) ||
          !ref.watch(agentUsageRingsEnabledProvider) ||
          ref.watch(
                activeSessionsProvider.select(
                  (states) => states[request.session.connectionId],
                ),
              ) !=
              SshConnectionState.connected) {
        return Stream.value(null);
      }

      final service = ref.watch(agentManagementServiceProvider);
      final now = ref.watch(agentUsageRingsClockProvider);
      final controller = StreamController<AgentUsageRings?>();
      Timer? timer;
      Timer? expiryTimer;
      var expiryRevision = 0;
      var disposed = false;
      var revision = 0;
      AppLifecycleListener? lifecycle;
      AgentUsage? previous;
      // What a chat's agent last reported by itself, which is as current as
      // the turn it came with and needs no request to the provider.
      AgentUsage? reported;
      // The windows the account has, once the host's reader told.
      Set<String>? accountWindows;
      bool foreground() =>
          WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      ref.onDispose(() {
        disposed = true;
        timer?.cancel();
        expiryTimer?.cancel();
        lifecycle?.dispose();
        unawaited(controller.close());
      });

      void publish(AgentUsage? usage) {
        expiryTimer?.cancel();
        final token = ++expiryRevision;
        if (disposed || !foreground()) return;
        final time = now();
        final rings = resolveAgentUsageRings(
          request.tool,
          usage,
          now: time,
          modelProvider: request.modelProvider,
        );
        controller.add(rings);
        if (rings == null || usage == null || usage.checkedAt == null) return;
        var deadline = usage.checkedAt!.add(
          agentUsageSnapshotMaxAge(request.tool),
        );
        for (final window in usage.windows) {
          if (!isAgentUsageRingWindow(
            request.tool,
            window,
            modelProvider: request.modelProvider,
          )) {
            continue;
          }
          final reset = window.resetsAt;
          if (reset != null &&
              reset.isAfter(time) &&
              reset.isBefore(deadline)) {
            deadline = reset;
          }
        }
        // Expiry is presentation-only. A blocked read must neither extend a
        // snapshot's lifetime nor cause an extra quota request at this deadline.
        expiryTimer = Timer(deadline.difference(time), () {
          if (!disposed && token == expiryRevision) publish(usage);
        });
      }

      // An agent can know one window before the other. The rings then keep
      // to the host's reader, which reports both.
      AgentUsage? currentReport() {
        final usage = reported;
        if (usage == null) return null;
        final time = now();
        final reportedAt = usage.checkedAt!;
        // A window without a figure would leave its ring empty.
        final windows = {
          for (final window in usage.windows)
            if (window.usedPercent?.isFinite ?? false) window.label,
        };
        final current =
            windows.containsAll(accountWindows ?? {'5 hours', 'Weekly'}) &&
            time.difference(reportedAt) <
                agentUsageRefreshInterval(request.tool) &&
            !(previous?.checkedAt?.isAfter(reportedAt) ?? false) &&
            usage.windows.every((w) => w.resetsAt?.isAfter(time) ?? true) &&
            !service.usagePredatesReset(
              request.session,
              request.tool,
              reportedAt,
            );
        return current ? usage : null;
      }

      late final Future<void> Function() refresh;

      void apply(AgentUsage? usage) {
        previous = usage;
        publish(usage);
        var delay = agentUsageRefreshInterval(request.tool);
        final checkedAt = usage?.checkedAt;
        final throttled = usage?.isRateLimited ?? false;
        if (throttled) {
          final fallback = (checkedAt ?? now()).add(
            agentUsageThrottleBackoff(1),
          );
          final retryAt = usage?.retryAt;
          final deadline = retryAt != null && retryAt.isAfter(fallback)
              ? retryAt
              : fallback;
          final wait = deadline.difference(now());
          delay = wait > Duration.zero ? wait : agentUsageThrottleBackoff(1);
        } else if (checkedAt != null) {
          final expiry = checkedAt.add(delay).difference(now());
          if (expiry > Duration.zero && expiry < delay) delay = expiry;
        }
        if (!throttled) {
          for (final window in usage?.windows ?? <AgentUsageWindow>[]) {
            if (!isAgentUsageRingWindow(
              request.tool,
              window,
              modelProvider: request.modelProvider,
            )) {
              continue;
            }
            final reset = window.resetsAt?.difference(now());
            if (reset != null && reset > Duration.zero && reset < delay) {
              delay = reset;
            }
          }
        }
        // Never spin on an elapsed reset or a failed provider.
        timer?.cancel();
        timer = Timer(
          delay < const Duration(seconds: 1)
              ? const Duration(seconds: 1)
              : delay,
          refresh,
        );
      }

      refresh = () async {
        if (disposed || !foreground()) return;
        final generation = ++revision;
        bool current() =>
            !disposed && ref.mounted && generation == revision && foreground();
        final report = currentReport();
        if (report != null) return apply(report);
        publish(previous);
        AgentUsage? usage;
        try {
          usage = await service.readUsageForTool(
            request.session,
            request.tool,
            shouldContinue: current,
          );
        } on Object {
          // Usage is best-effort. No raw errors or user metadata are logged.
        }
        if (!current()) return;
        if (usage?.status == AgentUsageStatus.available) {
          accountWindows = {
            for (final window in usage!.windows)
              if (isAgentUsageRingWindow(request.tool, window)) window.label,
          };
        }
        apply(usage);
      };

      if (acpQuotaFillsUsageRings(request.tool)) {
        ref.listen(
          chatQuotaProvider((
            hostId: request.session.hostId,
            tool: request.tool,
          )),
          fireImmediately: true,
          (_, quota) {
            reported = quota?.ringUsage(request.tool);
            final report = currentReport();
            // Before the first refresh there is nothing to replace.
            if (report == null || revision == 0 || !foreground()) return;
            // A read still under way asked before this was reported.
            revision++;
            apply(report);
          },
        );
      }

      // Cancel directly from lifecycle notifications: paused apps cannot rebuild
      // the icon to unsubscribe, so a build-only guard would keep polling.
      lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          if (disposed) return;
          revision++;
          expiryRevision++;
          timer?.cancel();
          expiryTimer?.cancel();
          if (state == AppLifecycleState.resumed) unawaited(refresh());
        },
      );
      unawaited(refresh());
      return controller.stream;
    });
