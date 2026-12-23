import 'agent_catalog.dart';

/// How long a quota read is reused before the provider is asked again, both
/// by a visible usage ring and by opening Agent Management. Anthropic's OAuth
/// endpoint is more restrictive. Pi's multi-provider reader can include
/// Anthropic alongside other accounts.
Duration agentUsageRefreshInterval(AgentLaunchTool? tool) => tool == null
    ? const Duration(minutes: 5)
    : agentDescriptorFor(tool).usage.refreshInterval;

/// How long a quota read is reused when the user asks for a refresh, so
/// repeated taps do not run into a provider's rate limit.
const agentUsageForcedRefreshInterval = Duration(seconds: 30);

/// Conservative backoff for throttling when the provider gives no longer delay.
Duration agentUsageThrottleBackoff(int attempts) => Duration(
  minutes: switch (attempts) {
    <= 1 => 5,
    2 => 10,
    3 => 20,
    _ => 30,
  },
);

/// Availability of account quota information on the remote host.
enum AgentUsageStatus {
  /// A quota snapshot was returned.
  available,

  /// This agent has no supported account quota reader.
  unsupported,

  /// The provider does not expose a quota for this authentication method.
  notReported,

  /// No accounts were found in this agent's supported credential stores.
  noAccounts,

  /// The agent must be running to expose its local usage interface.
  needsRunning,

  /// Node.js cannot be found in the remote user environment.
  runtimeUnavailable,

  /// Authentication is missing or expired.
  signInRequired,

  /// The provider temporarily throttled usage checks.
  rateLimited,

  /// The host or provider could not report usage.
  unavailable,
}

/// One account quota window. Values are snapshots, never estimates.
class AgentUsageWindow {
  /// Creates a quota window.
  const AgentUsageWindow({
    required this.label,
    this.usedPercent,
    this.resetsAt,
    this.unlimited = false,
    this.used,
    this.limit,
    this.overageAllowed = false,
    this.restricted,
    this.remaining,
    this.unit,
  });

  /// Provider quota category.
  final String label;

  /// Percentage consumed, possibly above 100 when overage is allowed.
  final double? usedPercent;

  /// Next provider-reported reset in UTC.
  final DateTime? resetsAt;

  /// Whether this particular quota has no limit.
  final bool unlimited;

  /// Units consumed when reported.
  final double? used;

  /// Included units when reported.
  final double? limit;

  /// Whether additional paid usage is allowed.
  final bool overageAllowed;

  /// Explicit account restriction when the provider does not report amounts.
  final bool? restricted;

  /// Remaining balance when the provider reports no total allowance.
  final double? remaining;

  /// Unit of the amounts: a currency code such as USD, or a word such as
  /// `credits`.
  final String? unit;
}

/// In-memory account usage snapshot for an agent CLI.
class AgentUsage {
  /// Creates a usage snapshot.
  const AgentUsage({
    required this.status,
    this.windows = const [],
    this.checkedAt,
    this.resetCredits,
    this.resetCreditsByAccount = const {},
    this.claudeResetsByAccount = const {},
    this.resetKey,
    this.resetExpiresAt,
    this.notices = const [],
    this.retryAt,
  });

  /// Availability of usage data.
  final AgentUsageStatus status;

  /// Independently metered quotas.
  final List<AgentUsageWindow> windows;

  /// Time this check completed.
  final DateTime? checkedAt;

  /// Available earned resets, when the provider reports them.
  final int? resetCredits;

  /// Banked resets keyed by the same anonymous provider labels as the meters.
  final Map<String, int> resetCreditsByAccount;

  /// Usable Claude grants by anonymous account. Missing means not reported.
  final Map<String, List<ClaudeResetGrant>> claudeResetsByAccount;

  /// Digest binding confirmation to a specific host-side credit and window.
  final String? resetKey;

  /// Expiration of the credit selected by the host, if reported.
  final DateTime? resetExpiresAt;

  /// Accounts whose quota is missing, including partial check failures.
  final List<AgentUsageNotice> notices;

  /// Earliest next usage request after a provider throttle, in client time.
  final DateTime? retryAt;

  /// Includes partial multi-provider responses with a throttled account.
  bool get isRateLimited =>
      status == AgentUsageStatus.rateLimited ||
      notices.any((notice) => notice.status == AgentUsageStatus.rateLimited);

  /// Retains the original snapshot age and data while attaching its cooldown.
  AgentUsage withRetryAt(DateTime retryAt) => AgentUsage(
    status: status,
    windows: windows,
    checkedAt: checkedAt,
    resetCredits: resetCredits,
    resetCreditsByAccount: resetCreditsByAccount,
    claudeResetsByAccount: claudeResetsByAccount,
    resetKey: resetKey,
    resetExpiresAt: resetExpiresAt,
    notices: notices,
    retryAt: retryAt,
  );
}

/// Availability for one provider within a multi-provider agent.
class AgentUsageNotice {
  /// Creates a provider notice without including account identifiers.
  const AgentUsageNotice({required this.provider, required this.status});

  /// Provider name, optionally with an anonymous account number.
  final String provider;

  /// Reason this account has no quota figures.
  final AgentUsageStatus status;
}

/// Sanitized result of redeeming a banked reset.
enum AgentResetOutcome {
  /// A banked credit was redeemed.
  reset,

  /// The account no longer needs a reset.
  nothingToReset,

  /// No banked credit is available.
  noCredit,

  /// The chosen credit was already used.
  alreadyRedeemed,

  /// The account, usage window or credit changed before the write.
  changed,

  /// The provider asked the user to wait.
  cooldown,

  /// No definitive response. Never retry a write automatically.
  unknown,
}

/// Claude's grant type and the windows it clears are independently reported.
enum ClaudeResetKind {
  /// Five-hour session.
  session('5-hour'),

  /// General weekly allowance.
  weekly('Weekly'),

  /// Fable usage, including its contribution to weekly usage.
  fable('Fable'),

  /// Session and weekly allowance.
  full('Full');

  const ClaudeResetKind(this.label);

  /// Human-readable reset type.
  final String label;
}

/// A banked Claude reset with a sanitized scope and optional host-side handle.
class ClaudeResetGrant {
  /// Creates a reported grant.
  const ClaudeResetGrant({
    required this.kind,
    required this.clears,
    required this.count,
    this.expiresAt,
    this.key,
  });

  /// User-facing category.
  final ClaudeResetKind kind;

  /// Window identifiers from the normalized grant.
  final Set<String> clears;

  /// Remaining uses of this grant.
  final int count;

  /// UTC expiry, when provided.
  final DateTime? expiresAt;

  /// Only present when the host can safely redeem the selected grant.
  final String? key;

  /// Stable within this account, without exposing the provider's grant ID.
  String get group => '${kind.name}/${(clears.toList()..sort()).join('/')}';

  /// Checks the exact allowance rather than assuming a full reset clears all models.
  bool covers(String label) => clears.contains(switch (label) {
    '5 hours' => 'session',
    'Weekly' => 'weekly',
    'Weekly · Opus' => 'opus',
    'Weekly · Sonnet' => 'sonnet',
    _ when label.startsWith('Weekly · Fable') => 'fable',
    _ => null,
  });
}

/// One account's reset options. A null count means only the provider can tell.
class AgentUsageReset {
  /// Creates the details of one host account's reset.
  const AgentUsageReset({
    required this.account,
    required this.credits,
    required this.exhausted,
    this.grant,
    this.nextRefill,
    this.key,
    this.expiresAt,
  });

  /// Built-in label, including an anonymous account number where necessary.
  final String account;

  /// Whether this account uses Claude's usage settings.
  bool get claude => account == 'Claude' || account.startsWith('Anthropic');

  /// The earliest directly redeemable grant, or the first settings-only grant.
  final ClaudeResetGrant? grant;

  /// Available banked credits, never a purchased balance.
  final int? credits;

  /// A current, exhausted account window, if any.
  final AgentUsageWindow? exhausted;

  /// Earliest refill among eligible windows, including partial usage.
  final DateTime? nextRefill;

  /// Non-null only when a particular host-side credit can be redeemed.
  final String? key;

  /// Next expiration in this group. The confirmation uses the selected grant.
  final DateTime? expiresAt;

  /// Automatically offer only a verified balance.
  bool get offerNow => exhausted != null && (credits ?? 0) > 0;

  /// The provider's own account picker and redemption flow.
  Uri get settings => Uri.parse(
    claude
        ? 'https://claude.ai/settings/usage'
        : 'https://chatgpt.com/settings/usage',
  );

  /// Count for compact and expanded rows.
  String get countLabel {
    final type = grant == null ? '' : '${grant!.kind.label} ';
    return '$credits $type${credits == 1 ? 'reset' : 'resets'} available';
  }
}

final _savedResetAccount = RegExp(
  '^((?:Anthropic|OpenAI Codex|OpenAI)(?: · Account [1-9][0-9]*)?) · ',
);

/// Projects account allowances onto reset actions. Other providers retain
/// their scheduled reset times without a redemption affordance.
List<AgentUsageReset> agentUsageResets(
  String usageId,
  AgentUsage usage,
  DateTime now, {
  bool Function(String label)? appliesTo,
}) {
  if (usage.status != AgentUsageStatus.available) return const [];
  final direct = usageId == 'codex' || usageId == 'claude';
  if (!direct &&
      !const {'pi', 'opencode', 'hermes', 'openclaw'}.contains(usageId)) {
    return const [];
  }
  final groups = <String, List<AgentUsageWindow>>{};
  for (final window in usage.windows) {
    if (window.unlimited || window.unit != null || window.usedPercent == null) {
      continue;
    }
    final prefix = direct ? null : _savedResetAccount.firstMatch(window.label);
    if (!direct && prefix == null) continue;
    final account = direct
        ? (usageId == 'codex' ? 'Codex' : 'Claude')
        : prefix!.group(1)!;
    final label = window.label.substring(prefix?.end ?? 0);
    if (appliesTo != null && !appliesTo(label)) continue;
    if (label.contains(' · ') &&
        !account.startsWith('Anthropic') &&
        account != 'Claude') {
      continue;
    }
    (groups[account] ??= []).add(window);
  }
  final active =
      !usage.isRateLimited && (usage.resetExpiresAt?.isAfter(now) ?? true);
  bool current(AgentUsageWindow w) =>
      active && !w.overageAllowed && (w.resetsAt?.isAfter(now) ?? true);
  DateTime? codexRefill(List<AgentUsageWindow> windows) {
    final eligible = windows.where((w) => current(w) && w.usedPercent! > 20);
    final dates = eligible.map((w) => w.resetsAt).whereType<DateTime>().toList()
      ..sort();
    return dates.firstOrNull;
  }

  List<AgentUsageReset> options(
    String account,
    List<AgentUsageWindow> windows,
  ) {
    final inventory = usage.claudeResetsByAccount[account];
    if (inventory == null) {
      return [
        AgentUsageReset(
          account: account,
          credits: direct
              ? usage.resetCredits
              : usage.resetCreditsByAccount[account],
          nextRefill: usageId == 'codex' ? codexRefill(windows) : null,
          exhausted: windows
              .where((w) => current(w) && w.usedPercent! >= 100)
              .firstOrNull,
          key:
              usageId == 'codex' &&
                  (usage.resetCredits ?? 0) > 0 &&
                  windows.any((w) => current(w) && w.usedPercent! > 20)
              ? usage.resetKey
              : null,
          expiresAt: usage.resetExpiresAt,
        ),
      ];
    }
    final byScope = <String, List<ClaudeResetGrant>>{};
    for (final grant in inventory) {
      if (grant.count > 0 && (grant.expiresAt?.isAfter(now) ?? true)) {
        (byScope[grant.group] ??= []).add(grant);
      }
    }
    if (byScope.isEmpty) {
      return [AgentUsageReset(account: account, credits: 0, exhausted: null)];
    }
    final result = <AgentUsageReset>[];
    for (final grants in byScope.values) {
      grants.sort(
        (a, b) => (a.expiresAt?.millisecondsSinceEpoch ?? 9007199254740991)
            .compareTo(b.expiresAt?.millisecondsSinceEpoch ?? 9007199254740991),
      );
      // A settings-only grant can expire first. Keep the inventory's next
      // expiry distinct from the specific credit offered for direct use.
      final selected =
          grants.where((g) => g.key != null).firstOrNull ?? grants.first;
      final affected = windows.where((w) {
        final label = direct ? w.label : w.label.substring(account.length + 3);
        return current(w) && selected.covers(label) && w.usedPercent! > 0;
      }).toList();
      final dates =
          affected.map((w) => w.resetsAt).whereType<DateTime>().toList()
            ..sort();
      result.add(
        AgentUsageReset(
          account: account,
          grant: selected,
          credits: grants.fold<int>(0, (total, g) => total + g.count),
          expiresAt: grants.first.expiresAt,
          key: usageId == 'claude' && affected.isNotEmpty ? selected.key : null,
          exhausted: affected.where((w) => w.usedPercent! >= 100).firstOrNull,
          nextRefill: dates.firstOrNull,
        ),
      );
    }
    // Prefer the narrowest matching grant before a broader full reset.
    result.sort((a, b) {
      if (a.offerNow != b.offerNow) return a.offerNow ? -1 : 1;
      final scope = a.grant!.clears.length.compareTo(b.grant!.clears.length);
      return scope != 0
          ? scope
          : a.grant!.kind.index.compareTo(b.grant!.kind.index);
    });
    return result;
  }

  return [
    for (final entry in groups.entries) ...options(entry.key, entry.value),
  ];
}
