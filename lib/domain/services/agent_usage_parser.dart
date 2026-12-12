import 'dart:convert';

import '../models/agent_catalog.dart';
import '../models/agent_usage.dart';

/// Parses only the small, normalized records emitted by the remote quota probe.
Map<String, AgentUsage> parseAgentUsageOutput(
  String output, {
  required DateTime checkedAt,
}) {
  final result = <String, AgentUsage>{};
  for (final line in const LineSplitter().convert(output)) {
    const marker = '__monkeyssh_usage__=';
    if (!line.startsWith(marker) || line.length > 65536) continue;
    try {
      final data = jsonDecode(line.substring(marker.length));
      if (data is! Map<String, dynamic>) continue;
      final id = data['id'];
      if (!agentSupportedUsageIds.contains(id)) {
        continue;
      }
      final status =
          AgentUsageStatus.values
              .where((value) => value.name == data['status'])
              .firstOrNull ??
          AgentUsageStatus.unavailable;
      final windows = <AgentUsageWindow>[];
      if (data['windows'] case final List<dynamic> entries) {
        for (final entry in entries) {
          if (entry is! Map<String, dynamic>) continue;
          final label = entry['label'];
          if (label is! String || label.isEmpty || label.length > 100) continue;
          final percent = _number(entry['usedPercent']);
          final unlimited = entry['unlimited'] == true;
          final remaining = _number(entry['remaining']);
          final reached = entry['restricted'];
          final reset = entry['resetsAt'] is String
              ? DateTime.tryParse(entry['resetsAt'] as String)?.toUtc()
              : null;
          if (percent != null && percent < 0) continue;
          if (!unlimited &&
              percent == null &&
              remaining == null &&
              reached is! bool &&
              reset == null) {
            continue;
          }
          windows.add(
            AgentUsageWindow(
              label: label.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ''),
              usedPercent: unlimited ? null : percent,
              unlimited: unlimited,
              used: _number(entry['used']),
              limit: _number(entry['limit']),
              overageAllowed: entry['overageAllowed'] == true,
              resetsAt: reset,
              remaining: remaining,
              restricted: reached is bool ? reached : null,
              unit: entry['unit'] == 'USD' ? 'USD' : null,
            ),
          );
        }
      }
      final notices = <AgentUsageNotice>[];
      if (data['notices'] case final List<dynamic> entries) {
        for (final entry in entries) {
          if (entry is! Map<String, dynamic>) continue;
          final provider = entry['provider'];
          if (provider is! String ||
              provider.isEmpty ||
              provider.length > 100) {
            continue;
          }
          final noticeStatus = AgentUsageStatus.values
              .where((value) => value.name == entry['status'])
              .firstOrNull;
          if (noticeStatus == null ||
              noticeStatus == AgentUsageStatus.available) {
            continue;
          }
          notices.add(
            AgentUsageNotice(
              provider: provider.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ''),
              status: noticeStatus,
            ),
          );
        }
      }
      final credits = _count(data['resetCredits']);
      final saved = data['resetCreditsByAccount'];
      final savedClaude = data['claudeResetsByAccount'];
      final resetKey = data['resetKey'];
      final expires = data['resetExpiresAt'];
      final expiry = expires is String
          ? DateTime.tryParse(expires)?.toUtc()
          : null;
      final retryAfter = _number(data['retryAfterSeconds']);
      final throttled =
          status == AgentUsageStatus.rateLimited ||
          notices.any(
            (notice) => notice.status == AgentUsageStatus.rateLimited,
          );
      result[id as String] = AgentUsage(
        status: status == AgentUsageStatus.available && windows.isEmpty
            ? AgentUsageStatus.unavailable
            : status,
        windows: status == AgentUsageStatus.available ? windows : const [],
        notices: notices,
        checkedAt: checkedAt,
        retryAt: throttled && retryAfter != null && retryAfter > 0
            ? checkedAt.add(
                Duration(seconds: retryAfter.clamp(1, 604800).ceil()),
              )
            : null,
        resetCredits: id == 'codex' ? credits : null,
        resetKey:
            id == 'codex' &&
                (credits ?? 0) > 0 &&
                resetKey is String &&
                RegExp(r'^[a-f0-9]{64}$').hasMatch(resetKey) &&
                (expires == null || expiry != null)
            ? resetKey
            : null,
        resetExpiresAt: id == 'codex' ? expiry : null,
        claudeResetsByAccount: {
          if (id == 'claude' && data['claudeResets'] is List)
            'Claude': _claudeGrants(
              data['claudeResets'] as List<dynamic>,
              direct: true,
            ),
          if (const {'pi', 'opencode', 'hermes'}.contains(id) &&
              savedClaude is Map<String, dynamic>)
            for (final entry in savedClaude.entries)
              if (RegExp(r'^Anthropic( · Account [1-9][0-9]*)?$')
                      .hasMatch(entry.key) &&
                  entry.value is List<dynamic>)
                entry.key: _claudeGrants(
                  entry.value as List<dynamic>,
                  direct: false,
                ),
        },
        resetCreditsByAccount: {
          if (saved is Map<String, dynamic>)
            for (final entry in saved.entries)
              if (RegExp(r'^OpenAI( Codex)?( · Account [1-9][0-9]*)?$')
                  .hasMatch(entry.key))
                entry.key: ?_count(entry.value),
        },
      );
    } on Object {
      // Malformed records must not hide results from other providers.
    }
  }
  return result;
}

double? _number(Object? value) =>
    value is num && value.isFinite ? value.toDouble() : null;

int? _count(Object? value) =>
    value is int && value >= 0 && value <= 9007199254740991 ? value : null;

List<ClaudeResetGrant> _claudeGrants(
  List<dynamic> rows, {
  required bool direct,
}) {
  final grants = <ClaudeResetGrant>[];
  const allowed = {'session', 'weekly', 'fable', 'opus', 'sonnet'};
  for (final row in rows) {
    if (row is! Map<String, dynamic>) continue;
    final kind = ClaudeResetKind.values
        .where((k) => k.name == row['kind'])
        .firstOrNull;
    final count = _count(row['count']);
    final scopes = row['clears'];
    if (kind == null ||
        count == null ||
        count == 0 ||
        scopes is! List<dynamic> ||
        scopes.isEmpty ||
        !scopes.every(allowed.contains)) {
      continue;
    }
    final clears = scopes.cast<String>().toSet();
    final valid = switch (kind) {
      ClaudeResetKind.session =>
        clears.length == 1 && clears.contains('session'),
      ClaudeResetKind.weekly =>
        clears.contains('weekly') && !clears.contains('session'),
      ClaudeResetKind.full => clears.containsAll({'weekly', 'session'}),
      ClaudeResetKind.fable =>
        clears.contains('fable') &&
            clears.every(const {'fable', 'session'}.contains),
    };
    final raw = row['expiresAt'];
    final expiry = raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
    if (!valid || (raw != null && expiry == null)) continue;
    final key = row['key'];
    grants.add(
      ClaudeResetGrant(
        kind: kind,
        count: count,
        clears: clears,
        expiresAt: expiry,
        key: direct && key is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(key)
            ? key
            : null,
      ),
    );
  }
  return grants;
}
