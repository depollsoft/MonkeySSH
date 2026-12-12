import 'acp_protocol.dart';
import 'acp_session_state.dart';
import 'agent_catalog.dart';
import 'agent_usage.dart';

/// One independently reported allowance, expressed as a percentage remaining.
typedef AgentUsageRingSegment = ({String label, double remaining});

/// Remaining percentage at or below which an allowance shows as a warning.
const agentUsageLowRemainingPercent = 15.0;

/// Reported allowances around the current agent icon.
class AgentUsageRings {
  /// Creates the familiar five-hour/weekly pair or a provider's labeled groups.
  const AgentUsageRings({
    this.shortTerm,
    this.resetOffer,
    this.weekly,
    List<AgentUsageRingSegment> segments = const [],
  }) : _segments = segments;

  /// An exhausted allowance with a confirmed balance for this provider.
  final AgentUsageReset? resetOffer;

  /// Reported five-hour percentage remaining, when applicable.
  final double? shortTerm;

  /// Reported account-wide weekly percentage remaining, when applicable.
  final double? weekly;

  final List<AgentUsageRingSegment> _segments;

  /// Actual reported quotas only. Missing quotas do not occupy empty segments.
  List<AgentUsageRingSegment> get segments => _segments.isNotEmpty
      ? _segments
      : [
          if (shortTerm != null) (label: '5-hour', remaining: shortTerm!),
          if (weekly != null) (label: 'weekly', remaining: weekly!),
        ];

  /// Whether at least one numerical allowance is available.
  bool get isAvailable =>
      shortTerm != null || weekly != null || _segments.isNotEmpty;

  /// Whether any reported allowance is at or below the warning level.
  bool get isLow => segments.any(
    (segment) => segment.remaining <= agentUsageLowRemainingPercent,
  );
}

/// Reads the live provider-qualified model selection (`provider/model`) for an
/// agent whose usage rings are scoped by model provider.
///
/// Never falls back to a saved default; returns `null` for agents that do not
/// support provider-scoped usage rings or when the active provider is unknown.
String? usageModelProviderForSession(AcpSessionState? session) {
  if (session == null) return null;
  final descriptor = agentDescriptorForAcpProviderId(session.key.providerId);
  if (descriptor == null || !descriptor.usage.supportsModelProvider) {
    return null;
  }
  final option = session.configOptions
      .whereType<AcpSelectConfigOption>()
      .where((option) => option.category?.toLowerCase() == 'model')
      .firstOrNull;
  final model = option?.currentValue ?? session.modelState?.currentModelId;
  if (model == null) return null;
  final separator = model.indexOf('/');
  if (separator <= 0 || separator == model.length - 1) return null;
  final provider = model.substring(0, separator);
  return switch (descriptor.usage.ringStrategy) {
    MultiProviderScopedRingStrategy(:final providerLabels) =>
      providerLabels.containsKey(provider) ? provider : null,
    _ => provider,
  };
}

/// Reads Pi's live provider-qualified model selection, never a saved default.
String? piUsageModelProvider(AcpSessionState? session) {
  if (session == null ||
      session.key.providerId !=
          agentDescriptorFor(AgentLaunchTool.pi).identity.acpProviderId) {
    return null;
  }
  return usageModelProviderForSession(session);
}

/// Agents with numerical quota readers, including multi-provider agents with a
/// known active model provider.
bool supportsAgentUsageRings(AgentLaunchTool tool, {String? modelProvider}) =>
    switch (agentDescriptorFor(tool).usage.ringStrategy) {
      AccountWindowsRingStrategy() ||
      NamedWindowRingStrategy() ||
      AllGroupSegmentsRingStrategy() => true,
      MultiProviderScopedRingStrategy(:final providerLabels) =>
        providerLabels.containsKey(modelProvider),
      NoUsageRingsStrategy() => false,
    };

bool _usesAccountWindows(
  AgentUsageRingStrategy strategy,
  String? modelProvider,
) => switch (strategy) {
  AccountWindowsRingStrategy() => true,
  MultiProviderScopedRingStrategy(:final accountWindowProviders) =>
    accountWindowProviders.contains(modelProvider),
  NamedWindowRingStrategy() ||
  AllGroupSegmentsRingStrategy() ||
  NoUsageRingsStrategy() => false,
};

String? _ringWindowLabel(
  AgentUsageRingStrategy strategy,
  AgentUsageWindow window,
  String? modelProvider,
) => switch (strategy) {
  MultiProviderScopedRingStrategy(:final providerLabels) => () {
    final provider = providerLabels[modelProvider];
    if (provider == null || !window.label.startsWith('$provider · ')) {
      return null;
    }
    return window.label.substring(provider.length + 3);
  }(),
  _ => window.label,
};

bool _hasBlockingNotice(
  AgentUsageRingStrategy strategy,
  List<AgentUsageNotice> notices,
  String? modelProvider,
) => switch (strategy) {
  MultiProviderScopedRingStrategy(:final providerLabels) => () {
    final providerLabel = providerLabels[modelProvider];
    return notices.any(
      (notice) =>
          notice.provider == providerLabel ||
          notice.provider.startsWith('$providerLabel · '),
    );
  }(),
  _ => notices.isNotEmpty,
};

/// Categories used by the ring and its reset scheduler.
/// Paid spending/prepaid balances remain separate from included allowances.
bool isAgentUsageRingWindow(
  AgentLaunchTool tool,
  AgentUsageWindow window, {
  String? modelProvider,
}) {
  final strategy = agentDescriptorFor(tool).usage.ringStrategy;
  final label = _ringWindowLabel(strategy, window, modelProvider);
  if (label == null) return false;
  if (_usesAccountWindows(strategy, modelProvider)) {
    return label == '5 hours' || label == 'Weekly';
  }
  return switch (strategy) {
    final NamedWindowRingStrategy named => named.matches(label),
    AllGroupSegmentsRingStrategy() || MultiProviderScopedRingStrategy() => true,
    AccountWindowsRingStrategy() || NoUsageRingsStrategy() => false,
  };
}

/// Hard display-age limit, independent of how long an SSH request is queued.
Duration agentUsageSnapshotMaxAge(AgentLaunchTool tool) {
  final refreshGrace =
      agentDescriptorFor(tool).usage.refreshInterval +
      const Duration(minutes: 1);
  return refreshGrace > const Duration(minutes: 5)
      ? refreshGrace
      : const Duration(minutes: 5);
}

/// Projects the same reported numerical allowances used by Agent Management.
/// Account-window agents do not substitute scoped model limits for account-wide
/// limits. Group-segment agents show their reported groups rather than guessing
/// an active model.
AgentUsageRings? resolveAgentUsageRings(
  AgentLaunchTool tool,
  AgentUsage? usage, {
  required DateTime now,
  String? modelProvider,
}) {
  final strategy = agentDescriptorFor(tool).usage.ringStrategy;
  final staleAfter = agentUsageSnapshotMaxAge(tool);
  if (!supportsAgentUsageRings(tool, modelProvider: modelProvider) ||
      usage == null ||
      usage.status != AgentUsageStatus.available ||
      usage.checkedAt == null ||
      now.difference(usage.checkedAt!) >= staleAfter ||
      _hasBlockingNotice(strategy, usage.notices, modelProvider)) {
    return null;
  }

  final eligible = usage.windows
      .where(
        (window) =>
            isAgentUsageRingWindow(tool, window, modelProvider: modelProvider),
      )
      .toList();
  double? remaining(AgentUsageWindow window) {
    final used = window.usedPercent;
    if (window.unlimited ||
        used == null ||
        !used.isFinite ||
        used < 0 ||
        (window.resetsAt != null && !window.resetsAt!.isAfter(now))) {
      return null;
    }
    return (100 - used).clamp(0.0, 100.0);
  }

  double? named(String label) {
    final matches = eligible
        .where(
          (window) =>
              _ringWindowLabel(strategy, window, modelProvider) == label,
        )
        .toList();
    return matches.length == 1 ? remaining(matches.single) : null;
  }

  final AgentUsageRings rings;
  if (_usesAccountWindows(strategy, modelProvider)) {
    final shortTerm = named('5 hours');
    final weekly = named('Weekly');
    final exhausted = shortTerm == 0 || weekly == 0;
    final offer = exhausted && !usage.isRateLimited
        ? agentUsageResets(
                agentDescriptorFor(tool).identity.usageId,
                usage,
                now,
              )
              .where(
                (reset) => reset.offerNow && eligible.contains(reset.exhausted),
              )
              .firstOrNull
        : null;
    rings = AgentUsageRings(
      shortTerm: shortTerm,
      weekly: weekly,
      resetOffer: offer,
    );
  } else {
    final segments = <AgentUsageRingSegment>[];
    for (final window in eligible) {
      // Duplicate labels cannot be reliably associated with one meter.
      if (eligible.where((other) => other.label == window.label).length != 1) {
        continue;
      }
      final value = remaining(window);
      if (value != null) segments.add((label: window.label, remaining: value));
    }
    // API response order can change. Keep group positions stable between reads.
    segments.sort((a, b) => a.label.compareTo(b.label));
    rings = AgentUsageRings(segments: List.unmodifiable(segments));
  }
  return rings.isAvailable ? rings : null;
}
