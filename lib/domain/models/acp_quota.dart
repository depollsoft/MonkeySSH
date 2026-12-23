import 'package:equatable/equatable.dart';

import 'acp_json.dart';
import 'acp_usage_limit.dart';
import 'agent_catalog.dart';
import 'agent_usage.dart';

/// JSON-RPC code of a prompt that a usage limit stopped (unstable).
const acpQuotaExceededErrorCode = -32003;

/// Whether a [AcpQuotaPool] can be used now.
enum AcpQuotaPoolState {
  /// The pool can be used.
  available,

  /// A limit of the pool was reached, or its balance is used up.
  exhausted,

  /// The pool cannot be used for another reason. Unknown values mean this.
  unavailable;

  static AcpQuotaPoolState? _fromWire(String? value) => switch (value) {
    null => null,
    'available' => available,
    'exhausted' => exhausted,
    _ => unavailable,
  };
}

/// One measurement of a [AcpQuotaPool], such as a weekly window or a balance.
///
/// Only what the agent reported is set. A missing value is unknown, never 0.
final class AcpQuotaMeter extends Equatable {
  /// Creates a meter.
  const AcpQuotaMeter({
    required this.id,
    this.label,
    this.usedPercent,
    this.used,
    this.limit,
    this.remaining,
    this.unit,
    this.window,
    this.resetsAt,
    this.exceeded = false,
  });

  /// Parses a `QuotaMeter`.
  factory AcpQuotaMeter.fromJson(AcpJsonMap json) => AcpQuotaMeter(
    id: AcpJson.identifier(json, 'meterId') ?? '',
    label: _text(json, 'label'),
    usedPercent: _amount(json, 'usedPercent'),
    used: _amount(json, 'used'),
    limit: _amount(json, 'limit'),
    remaining: _amount(json, 'remaining'),
    unit: _text(json, 'unit'),
    window: _text(json, 'window'),
    resetsAt: _time(json, 'resetsAt'),
    exceeded: AcpJson.string(json, 'status') == 'exceeded',
  );

  /// Identifies the meter within its pool.
  final String id;

  /// Name to show.
  final String? label;

  /// Share of the limit that is used. Above 100 with overage.
  final double? usedPercent;

  /// Amount used, in [unit].
  final double? used;

  /// Size of the limit, in [unit].
  final double? limit;

  /// Amount left, in [unit].
  final double? remaining;

  /// An ISO 4217 currency code, or a lowercase unit such as `credits`.
  final String? unit;

  /// ISO 8601 length of the window, such as `PT5H`.
  final String? window;

  /// When the window resets, in UTC.
  final DateTime? resetsAt;

  /// Whether the limit was reached.
  final bool exceeded;

  /// [label], or a name for the [window] or the [id].
  String get title =>
      label ??
      switch (window) {
        _ when _isFiveHours => '5-hour limit',
        _ when _isWeek => 'Weekly limit',
        'P1D' || 'PT24H' => 'Daily limit',
        'P1M' || 'P30D' => 'Monthly limit',
        _ => id.replaceAll('_', ' '),
      };

  bool get _isFiveHours => window == 'PT5H' || window == 'PT300M';
  bool get _isWeek => window == 'P7D' || window == 'P1W' || window == 'PT168H';

  /// Share used, worked out from the amounts when only those are reported. A
  /// limit that was reached is used in full.
  double? get _percent {
    if (usedPercent != null) return usedPercent;
    if (used case final used? when (limit ?? 0) > 0) {
      return used / limit! * 100;
    }
    return exceeded && remaining == null ? 100 : null;
  }

  /// The meter as [AgentUsageWindow], named [name].
  AgentUsageWindow toUsageWindow(String name) => AgentUsageWindow(
    label: name,
    usedPercent: _percent,
    used: used,
    limit: limit,
    remaining: remaining,
    unit: unit,
    resetsAt: resetsAt,
    restricted: exceeded ? true : null,
  );

  @override
  List<Object?> get props => [
    id,
    label,
    usedPercent,
    used,
    limit,
    remaining,
    unit,
    window,
    resetsAt,
    exceeded,
  ];
}

/// An allowance that usage counts against, such as a plan or a credit balance.
final class AcpQuotaPool extends Equatable {
  /// Creates a pool.
  const AcpQuotaPool({
    required this.id,
    this.label,
    this.description,
    this.url,
    this.state,
    this.meters = const <AcpQuotaMeter>[],
  });

  /// Parses a `QuotaPool`.
  factory AcpQuotaPool.fromJson(AcpJsonMap json) => AcpQuotaPool(
    id: AcpJson.identifier(json, 'poolId') ?? '',
    label: _text(json, 'label'),
    description: _text(json, 'description'),
    url: _webUrl(_text(json, 'url')),
    state: AcpQuotaPoolState._fromWire(AcpJson.string(json, 'state')),
    meters: List<AcpQuotaMeter>.unmodifiable([
      for (final meter in AcpJson.objectList(
        json['meters'],
        AcpQuotaMeter.fromJson,
        limit: _maxMeters,
      ))
        if (meter.id.isNotEmpty) meter,
    ]),
  );

  /// Identifies the pool within the snapshot.
  final String id;

  /// Name to show.
  final String? label;

  /// Short text shown with [label], such as why the pool is unavailable.
  final String? description;

  /// Web page where the user can see or manage this pool.
  final Uri? url;

  /// Whether the pool can be used, when the agent knows.
  final AcpQuotaPoolState? state;

  /// The pool's meters, in display order.
  final List<AcpQuotaMeter> meters;

  /// [label], or the [id] when the agent gave no name.
  String get title => label ?? id.replaceAll('_', ' ');

  @override
  List<Object?> get props => [id, label, description, url, state, meters];
}

/// The pool with the account-wide windows of agents whose usage rings show
/// those.
const _accountPools = {
  AgentLaunchTool.claudeCode: 'plan',
  AgentLaunchTool.codex: 'codex',
};

/// Whether [AcpQuotaSnapshot.ringUsage] can report anything for [tool].
bool acpQuotaFillsUsageRings(AgentLaunchTool tool) =>
    _accountPools.containsKey(tool);

/// Everything an agent reported about its account's limits (unstable
/// `quota/status` and `quota/status_update`).
///
/// Quota is account data: show it, never log it or send it to telemetry.
final class AcpQuotaSnapshot extends Equatable {
  /// Creates a snapshot.
  const AcpQuotaSnapshot({required this.pools, required this.receivedAt});

  /// Parses a snapshot received at [receivedAt], or returns null when [json]
  /// is not one.
  static AcpQuotaSnapshot? tryFromJson(
    AcpJsonMap json, {
    required DateTime receivedAt,
  }) {
    if (json['pools'] is! List) return null;
    return AcpQuotaSnapshot(
      receivedAt: receivedAt,
      pools: List<AcpQuotaPool>.unmodifiable([
        for (final pool in AcpJson.objectList(
          json['pools'],
          AcpQuotaPool.fromJson,
          limit: _maxPools,
        ))
          if (pool.id.isNotEmpty) pool,
      ]),
    );
  }

  /// Every pool the agent knows about, in display order.
  final List<AcpQuotaPool> pools;

  /// When this device received the snapshot. The agent sends no time.
  final DateTime receivedAt;

  /// The account-wide windows for the usage rings of [tool], named as the
  /// host's usage reader names them, or null when the agent reports none.
  ///
  /// Only for agents whose rings show those windows. A window is told by its
  /// length: `primary` in Codex's `codex` pool can be a week.
  AgentUsage? ringUsage(AgentLaunchTool tool) {
    final poolId = _accountPools[tool];
    final meters = [
      for (final pool in pools)
        if (pool.id == poolId) ...pool.meters,
    ];
    final fiveHours = meters.where((meter) => meter._isFiveHours).firstOrNull;
    final weekly = meters.where((meter) => meter._isWeek).firstOrNull;
    if (fiveHours == null && weekly == null) return null;
    return AgentUsage(
      status: AgentUsageStatus.available,
      checkedAt: receivedAt,
      windows: [
        ?fiveHours?.toUsageWindow('5 hours'),
        ?weekly?.toUsageWindow('Weekly'),
      ],
    );
  }

  @override
  List<Object?> get props => [pools, receivedAt];
}

/// The limit that stopped a prompt, as far as the agent named it.
final class AcpReachedLimit extends Equatable {
  /// Creates a reached limit.
  const AcpReachedLimit({
    this.label,
    this.resetsAt,
    this.url,
    this.kind,
    this.namesPool = false,
  });

  /// Reads the [data] of an [acpQuotaExceededErrorCode] error, and looks up
  /// the pool and the meter it names in [snapshot].
  factory AcpReachedLimit.fromErrorData(
    Object? data,
    AcpQuotaSnapshot? snapshot,
  ) {
    final json = AcpJson.object(data) ?? const <String, Object?>{};
    final poolId = AcpJson.identifier(json, 'poolId');
    final meterId = AcpJson.identifier(json, 'meterId');
    final pool = snapshot?.pools.where((pool) => pool.id == poolId).firstOrNull;
    final meter = pool?.meters.where((m) => m.id == meterId).firstOrNull;
    final accountWide = _accountPools.containsValue(poolId);
    return AcpReachedLimit(
      // The pool of one model is named after it, and its only meter just
      // says "Weekly limit".
      label: accountWide || (pool?.meters.length ?? 0) > 1
          ? meter?.title ?? pool?.label
          : pool?.label ?? meter?.title,
      resetsAt: _time(json, 'resetsAt') ?? meter?.resetsAt,
      url: pool?.url,
      namesPool: poolId != null,
      kind: switch (poolId) {
        'seven_day_fable' => AcpUsageLimit.fable,
        'seven_day_opus' => AcpUsageLimit.opus,
        'seven_day_sonnet' => AcpUsageLimit.sonnet,
        _ when !accountWide => null,
        _ when meter?._isFiveHours ?? false => AcpUsageLimit.session,
        _ when meter?._isWeek ?? false => AcpUsageLimit.weekly,
        _ => AcpUsageLimit.account,
      },
    );
  }

  /// Name of the limit.
  final String? label;

  /// When a retry can work, in UTC.
  final DateTime? resetsAt;

  /// Web page where the user can manage the limit.
  final Uri? url;

  /// Which of the account's known allowances this is.
  final AcpUsageLimit? kind;

  /// Whether the agent said which pool it is. Without a [kind], that is one
  /// of which the app knows no more than its name.
  final bool namesPool;

  /// The allowance that stopped the prompt, given what the error's words
  /// [said]. They only add to a pool that is not named, or to an account
  /// whose window is not: "usage limit reached" can also be about one model.
  AcpUsageLimit? resolveKind(AcpUsageLimit? said) => switch (kind) {
    null => namesPool ? null : said,
    AcpUsageLimit.account => said ?? kind,
    _ => kind,
  };

  @override
  List<Object?> get props => [label, resetsAt, url, kind, namesPool];
}

const _maxPools = 32;
const _maxMeters = 16;
const _maxTextLength = 120;

String? _text(AcpJsonMap json, String key) {
  final text = AcpJson.string(
    json,
    key,
  )?.replaceAll(RegExp(r'[\s\x00-\x1F\x7F]+'), ' ').trim();
  if (text == null || text.isEmpty) return null;
  // A cut link would lead elsewhere; [_webUrl] bounds those.
  return key == 'url' || text.length <= _maxTextLength
      ? text
      : '${text.substring(0, _maxTextLength - 1)}…';
}

double? _amount(AcpJsonMap json, String key) {
  final value = AcpJson.number(json, key)?.toDouble();
  return value != null && value.isFinite && value >= 0 ? value : null;
}

DateTime? _time(AcpJsonMap json, String key) {
  final text = AcpJson.string(json, key);
  return text == null ? null : DateTime.tryParse(text)?.toUtc();
}

Uri? _webUrl(String? text) {
  if (text == null || text.length > 2048) return null;
  final uri = Uri.tryParse(text);
  return uri != null && uri.isScheme('https') && uri.host.isNotEmpty
      ? uri
      : null;
}
