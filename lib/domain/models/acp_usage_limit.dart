import 'acp_active_model.dart';
import 'agent_catalog.dart';
import 'agent_usage.dart';

/// Only a failed prompt can supply this signal. No transcript text, error
/// details or account identifiers are retained.
enum AcpUsageLimit {
  /// A main allowance with no reported duration.
  account,

  /// The five-hour session allowance.
  session,

  /// The account's weekly allowance.
  weekly,

  /// Claude's separate weekly Fable budget.
  fable,

  /// Claude's separate weekly Opus budget.
  opus,

  /// Claude's separate weekly Sonnet budget.
  sonnet,
}

/// Distinguish a hard quota stop from throttling, retry notices, context
/// length errors and payment failures. Only inspect remote prompt errors.
AcpUsageLimit? classifyAcpUsageLimit(String message, Object? data) {
  final fields = data is Map ? data : const {};
  final error = fields['error'];
  final nested = error is Map ? error : const {};
  final text = [
    message,
    if (data is String) data,
    for (final map in [fields, nested])
      for (final key in [
        'type',
        'code',
        'message',
        'detail',
        'details',
        'limit_type',
      ])
        if (map[key] case final String value) value,
  ].join(' ').toLowerCase().replaceAll('_', ' ');
  const budget =
      '(?:usage|session|weekly|five[- ]hour|5[- ]hour|fable|opus|sonnet)';
  final hardStop = RegExp(
    '\\b$budget (?:usage )?limit (?:has been )?(?:reached|exceeded)\\b'
    '|\\b(?:reached|hit|exceeded) (?:the |your )?(?:claude |codex )?$budget(?: $budget)? limit\\b'
    r"|\b(?:you've|you’ve|you have) hit your limit\b"
    r'|\busagelimit(?:reached|exceeded)\b',
  );
  if (!hardStop.hasMatch(text)) return null;
  if (text.contains('fable')) return AcpUsageLimit.fable;
  if (text.contains('opus')) return AcpUsageLimit.opus;
  if (text.contains('sonnet')) return AcpUsageLimit.sonnet;
  if (text.contains('weekly')) return AcpUsageLimit.weekly;
  if (RegExp(r'\b(session|five[- ]hour|5[- ]hour)\b').hasMatch(text)) {
    return AcpUsageLimit.session;
  }
  return AcpUsageLimit.account;
}

/// Built-in identity and the exact quota to check for this failed turn.
typedef AcpResetTarget = ({
  AgentLaunchTool tool,
  String account,
  AcpUsageLimit limit,
  String? fableVersion,
});

/// Retain only the numerical scope, never the raw model or its display label.
String? _fableVersion(String model) {
  final match = RegExp(
    r'\bfable[- ._](\d+)(?:[-.](\d+))?\b',
    caseSensitive: false,
  ).firstMatch(model);
  if (match == null) return null;
  return [match[1]!, ?match[2]].join('.');
}

/// Never substitute another provider or a default credential for an
/// unidentified model on a multi-provider runtime.
AcpResetTarget? acpResetTarget({
  required String providerId,
  required AcpActiveModel? model,
  required AcpUsageLimit limit,
}) {
  var id = model?.id ?? '';
  var agent = agentDescriptorForAcpProviderId(providerId);
  if (providerId == kAgentAnyProviderId) {
    final slash = id.indexOf('/');
    if (slash <= 0) return null;
    final prefix = id.substring(0, slash);
    agent =
        agentDescriptorForHandoffId(prefix) ??
        agentDescriptorForAcpProviderId(prefix);
    id = id.substring(slash + 1);
  }
  if (agent == null) return null;
  final tool = agent.identity.tool;
  // Hermes prefixes model IDs with provider: and the model itself may
  // contain a slash. Other multi-provider agents use provider/model.
  final separator = tool == AgentLaunchTool.hermes
      ? id.indexOf(RegExp('[:/]'))
      : id.indexOf('/');
  final provider = separator > 0 && separator < id.length - 1
      ? id.substring(0, separator)
      : null;
  final account = switch (tool) {
    AgentLaunchTool.codex => 'Codex',
    AgentLaunchTool.claudeCode => 'Claude',
    AgentLaunchTool.pi ||
    AgentLaunchTool.openCode ||
    AgentLaunchTool.hermes ||
    AgentLaunchTool.openclaw =>
      kPiAccountWindowProviders.contains(provider)
          ? kPiUsageProviders[provider]
          : null,
    _ => null,
  };
  if (account == null) return null;
  final claude = account == 'Claude' || account == 'Anthropic';
  final selected = '$id ${model?.label ?? ''}'.toLowerCase();
  for (final scoped in [
    AcpUsageLimit.fable,
    AcpUsageLimit.opus,
    AcpUsageLimit.sonnet,
  ]) {
    if (limit == scoped && (!claude || !selected.contains(scoped.name))) {
      return null;
    }
  }
  // A generic Fable refusal must not route to a depleted main weekly meter.
  final fable =
      claude &&
      selected.contains('fable') &&
      (limit == AcpUsageLimit.account || limit == AcpUsageLimit.weekly);
  final scope = fable ? AcpUsageLimit.fable : limit;
  return (
    tool: tool,
    account: account,
    limit: scope,
    fableVersion: scope == AcpUsageLimit.fable ? _fableVersion(selected) : null,
  );
}

/// Cross-check the failed prompt against a current exhausted window. Multiple
/// saved accounts with anonymous suffixes cannot be matched to a live model.
AgentUsageReset? resetForFailedTurn(
  AcpResetTarget target,
  AgentUsage usage,
  DateTime now,
) {
  final prefix = target.account == 'Claude' || target.account == 'Codex'
      ? ''
      : '${target.account} · ';
  // Accept an unversioned family allowance only when the account reports
  // no version-specific windows. Never guess between versions.
  final versioned =
      target.limit == AcpUsageLimit.fable &&
      usage.windows.any((w) => w.label.startsWith('${prefix}Weekly · Fable '));
  final matches = agentUsageResets(
    agentDescriptorFor(target.tool).identity.usageId,
    usage,
    now,
    appliesTo: (label) => switch (target.limit) {
      AcpUsageLimit.session => label == '5 hours',
      AcpUsageLimit.weekly => label == 'Weekly',
      AcpUsageLimit.account => label == '5 hours' || label == 'Weekly',
      AcpUsageLimit.fable =>
        versioned
            ? target.fableVersion != null &&
                  label == 'Weekly · Fable ${target.fableVersion}'
            : label == 'Weekly · Fable',
      AcpUsageLimit.opus => label == 'Weekly · Opus',
      AcpUsageLimit.sonnet => label == 'Weekly · Sonnet',
    },
  );
  return matches.where((reset) {
    if (reset.account != target.account || !reset.offerNow) return false;
    final grant = reset.grant;
    if (grant == null) return true;
    // A session-only refill won't unblock a simultaneously depleted week.
    for (final window in usage.windows) {
      if (!window.label.startsWith(prefix) ||
          (window.usedPercent ?? 0) < 100 ||
          window.unlimited ||
          window.overageAllowed ||
          !(window.resetsAt?.isAfter(now) ?? true)) {
        continue;
      }
      final label = window.label.substring(prefix.length);
      if ((label == 'Weekly' || label == '5 hours') && !grant.covers(label)) {
        return false;
      }
    }
    return true;
  }).firstOrNull;
}
