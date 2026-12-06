import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../models/agent_runtime_info.dart';
import '../models/agent_version.dart';
import 'ssh_service.dart';

/// Looks up the latest upstream release URL and version regex for [definition].
typedef AgentVersionLookupResolver = ({String url, String pattern})? Function(
  AgentRuntimeDefinition definition, {
  required bool windows,
});

/// Persisted runtime snapshot for one saved host and SSH endpoint.
typedef AgentHostRuntimeSnapshot = ({
  DateTime checkedAt,
  String endpointFingerprint,
  List<AgentRuntimeInfo> runtimes,
});

/// Max age of a persisted per-host runtime snapshot on disk.
const agentHostRuntimeSnapshotMaxAge = Duration(days: 7);

/// Default TTL for globally cached public upstream latest-version lookups.
const agentUpstreamLatestVersionTtl = Duration(minutes: 15);

/// Maximum number of hosts retained in the persistent snapshot map.
const agentMaxPersistedHosts = 32;

const _snapshotSchemaVersion = 2;
const _upstreamFetchTimeout = Duration(seconds: 4);

/// Builds a privacy-preserving fingerprint binding a persisted agent runtime
/// snapshot to [hostId], the full SSH jump-host chain (`username`, normalized
/// `hostname`, `port`), and the remote OS family ([remoteIsWindows]).
///
/// Editing a saved host preserves its ID; comparing this fingerprint prevents
/// cached executable paths and package ownership from a previous server or
/// account from being reused on the edited endpoint.
String buildAgentHostEndpointFingerprint({
  required int hostId,
  required SshConnectionConfig config,
  bool remoteIsWindows = false,
}) {
  final reversedHops = <List<Object>>[];
  for (
    SshConnectionConfig? current = config;
    current != null;
    current = current.jumpHost
  ) {
    reversedHops.add([
      current.username,
      current.hostname.trim().toLowerCase(),
      current.port,
    ]);
  }
  return sha256
      .convert(
        utf8.encode(
          jsonEncode(<String, Object>{
            'hostId': hostId,
            'hops': reversedHops.reversed.toList(growable: false),
            'win': remoteIsWindows,
          }),
        ),
      )
      .toString();
}

/// Global TTL cache and parallel HTTP fetcher for public upstream agent release
/// versions.
///
/// Public release endpoints (npm registry, official release manifests) are
/// independent of the remote SSH host (except platform-suffixed manifests like
/// Antigravity, which key by remote platform). Fetching them directly from the
/// client in parallel with remote discovery and caching them globally avoids
/// redundant remote `curl`/`npm view` round trips across refreshes and hosts.
///
/// Hosts with custom npm configuration (private registries, proxies, or
/// non-default tags) must pass `customNpmConfig: true` so npm packages are
/// never queried against public `registry.npmjs.org`.
class AgentLatestVersionCache {
  /// Creates a cache backed by [client]. When [client] is null, local HTTP
  /// fetching is disabled and callers fall back to remote probes.
  AgentLatestVersionCache({
    required AgentVersionLookupResolver lookupResolver,
    http.Client? client,
    DateTime Function()? now,
    this.ttl = agentUpstreamLatestVersionTtl,
  }) : _lookupResolver = lookupResolver,
       _client = client,
       _now = now ?? DateTime.now;

  final AgentVersionLookupResolver _lookupResolver;
  final http.Client? _client;
  final DateTime Function() _now;

  /// How long a fetched upstream version remains fresh.
  final Duration ttl;

  final Map<String, ({DateTime fetchedAt, String versionOutput})> _entries = {};
  final Map<String, Future<String?>> _inFlight = {};

  /// Whether local HTTP fetching is enabled.
  bool get isEnabled => _client != null;

  /// Returns a cached latest-version string for [definition], or null if
  /// absent or older than [maxAge] (defaults to [ttl]).
  String? lookup(
    AgentRuntimeDefinition definition, {
    bool windows = false,
    String? platform,
    Duration? maxAge,
  }) {
    final key = _cacheKey(definition, windows: windows, platform: platform);
    if (key == null) return null;
    final entry = _entries[key];
    if (entry == null) return null;
    if (_now().difference(entry.fetchedAt) >= (maxAge ?? ttl)) {
      return null;
    }
    return entry.versionOutput;
  }

  /// Stores a resolved latest-version string for [definition].
  void remember(
    AgentRuntimeDefinition definition,
    String versionOutput, {
    bool windows = false,
    String? platform,
  }) {
    final key = _cacheKey(definition, windows: windows, platform: platform);
    if (key == null || parseAgentVersion(versionOutput) == null) return;
    _entries[key] = (fetchedAt: _now(), versionOutput: versionOutput);
  }

  /// Clears all cached upstream version entries.
  void clear() {
    _entries.clear();
  }

  /// Resolves latest versions for [definitions] from cache or direct HTTP.
  ///
  /// Definitions that require custom npm config, lack a required [platform]
  /// suffix, or fail over HTTP are omitted from the returned map so the caller
  /// can fall back to the remote metadata probe.
  Future<Map<String, String>> resolve(
    List<AgentRuntimeDefinition> definitions, {
    required bool customNpmConfig,
    bool windows = false,
    String? platform,
    Duration? maxAge,
  }) async {
    final client = _client;
    if (client == null || definitions.isEmpty) return const {};
    final results = <String, String>{};
    final futures = <Future<void>>[];

    for (final definition in definitions) {
      if (!_canFetchLocally(
        definition,
        customNpmConfig: customNpmConfig,
        windows: windows,
        platform: platform,
      )) {
        continue;
      }
      final cached = lookup(
        definition,
        windows: windows,
        platform: platform,
        maxAge: maxAge,
      );
      if (cached != null) {
        results[definition.id] = cached;
        continue;
      }
      final key = _cacheKey(definition, windows: windows, platform: platform);
      if (key == null) continue;
      futures.add(() async {
        final value = await _fetchOne(
          client,
          definition,
          key: key,
          windows: windows,
          platform: platform,
        );
        if (value != null) {
          results[definition.id] = value;
        }
      }());
    }

    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
    return results;
  }

  bool _canFetchLocally(
    AgentRuntimeDefinition definition, {
    required bool customNpmConfig,
    bool windows = false,
    String? platform,
  }) {
    if (definition.deprecated) return false;
    if (definition.latestVersionUrlPlatformSuffix &&
        (platform == null || platform.isEmpty)) {
      return false;
    }
    if (customNpmConfig &&
        definition.registry == AgentPackageRegistry.npm &&
        definition.officialVersionLookup == null) {
      return false;
    }
    return _lookupResolver(definition, windows: windows) != null;
  }

  String? _cacheKey(
    AgentRuntimeDefinition definition, {
    bool windows = false,
    String? platform,
  }) {
    if (definition.latestVersionUrlPlatformSuffix) {
      if (platform == null || platform.isEmpty) return null;
      return '${definition.id}|$platform';
    }
    if (windows && definition.windowsOfficialVersionUrl != null) {
      return '${definition.id}|win';
    }
    return definition.id;
  }

  Future<String?> _fetchOne(
    http.Client client,
    AgentRuntimeDefinition definition, {
    required String key,
    bool windows = false,
    String? platform,
  }) {
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final lookup = _lookupResolver(definition, windows: windows);
    if (lookup == null) return Future<String?>.value();
    final urlString = definition.latestVersionUrlPlatformSuffix
        ? '${lookup.url}$platform.json'
        : lookup.url;
    final uri = Uri.tryParse(urlString);
    if (uri == null) return Future<String?>.value();

    late final Future<String?> request;
    request =
        () async {
          try {
            final response = await client
                .get(
                  uri,
                  headers: const {
                    'Accept': 'application/json, text/plain;q=0.9, */*;q=0.1',
                    'User-Agent': 'MonkeySSH-AgentManager/1.0',
                  },
                )
                .timeout(_upstreamFetchTimeout);
            if (response.statusCode != 200 || response.body.isEmpty) {
              return null;
            }
            final pattern = RegExp(
              lookup.pattern.replaceAll('[[:space:]]', r'\s'),
              multiLine: true,
            );
            final match = pattern.firstMatch(response.body)?.group(0)?.trim();
            if (match == null || parseAgentVersion(match) == null) return null;
            _entries[key] = (fetchedAt: _now(), versionOutput: match);
            return match;
          } on Object {
            return null;
          }
        }().whenComplete(() {
          if (identical(_inFlight[key], request)) {
            _inFlight.remove(key);
          }
        });
    _inFlight[key] = request;
    return request;
  }
}

/// Serializes one host's runtime probe snapshot to a compact JSON object.
///
/// Returns null if [endpointFingerprint] is empty, [runtimes] is empty, or
/// every runtime is failed/checking so broken or unbound probes are never
/// persisted over good data.
Map<String, Object?>? serializeHostRuntimeSnapshot(
  List<AgentRuntimeInfo> runtimes,
  DateTime checkedAt, {
  required String endpointFingerprint,
}) {
  if (endpointFingerprint.isEmpty ||
      runtimes.isEmpty ||
      runtimes.every(
        (runtime) =>
            runtime.status == AgentRuntimeStatus.failed ||
            runtime.status == AgentRuntimeStatus.checking,
      )) {
    return null;
  }
  return <String, Object?>{
    'v': _snapshotSchemaVersion,
    'at': checkedAt.millisecondsSinceEpoch,
    'fp': endpointFingerprint,
    'r': [
      for (final runtime in runtimes)
        if (runtime.status != AgentRuntimeStatus.checking)
          <String, Object?>{
            'id': runtime.definition.id,
            's': runtime.status.name,
            if (runtime.installedVersion != null)
              'iv': runtime.installedVersion,
            if (runtime.latestVersion != null) 'lv': runtime.latestVersion,
            if (runtime.executablePath != null) 'p': runtime.executablePath,
            if (runtime.detectionSource != null) 'src': runtime.detectionSource,
            if (runtime.managedByPackageManager) 'm': true,
            if (runtime.message != null) 'msg': runtime.message,
          },
    ],
  };
}

/// Deserializes a single host's runtime snapshot against [definitions].
///
/// Returns null when the snapshot is malformed, missing an endpoint
/// fingerprint, expired beyond [maxAge], or contains only failed entries.
AgentHostRuntimeSnapshot? deserializeHostRuntimeSnapshot(
  Object? raw,
  List<AgentRuntimeDefinition> definitions, {
  required DateTime now,
  Duration maxAge = agentHostRuntimeSnapshotMaxAge,
}) {
  if (raw is! Map<String, Object?>) return null;
  if (raw['v'] != _snapshotSchemaVersion) return null;
  final checkedAtMs = raw['at'];
  final endpointFingerprint = raw['fp'];
  final entries = raw['r'];
  if (checkedAtMs is! int ||
      endpointFingerprint is! String ||
      endpointFingerprint.isEmpty ||
      entries is! List<Object?>) {
    return null;
  }
  final checkedAt = DateTime.fromMillisecondsSinceEpoch(checkedAtMs);
  if (now.difference(checkedAt) >= maxAge) return null;

  final statusByName = {
    for (final status in AgentRuntimeStatus.values) status.name: status,
  };
  final byId = <String, Map<String, Object?>>{};
  for (final item in entries) {
    if (item is! Map<String, Object?>) continue;
    final id = item['id'];
    if (id is String && id.isNotEmpty) {
      byId[id] = item;
    }
  }
  if (byId.isEmpty) return null;

  final runtimes = <AgentRuntimeInfo>[];
  var hasUsableEntry = false;
  for (final definition in definitions) {
    final stored = byId[definition.id];
    final statusName = stored?['s'];
    final status = statusName is String ? statusByName[statusName] : null;
    if (stored == null ||
        status == null ||
        status == AgentRuntimeStatus.checking ||
        status == AgentRuntimeStatus.unavailable) {
      runtimes.add(
        AgentRuntimeInfo(
          definition: definition,
          status: AgentRuntimeStatus.checking,
        ),
      );
      continue;
    }
    final storedPath = stored['p'] as String?;
    if (storedPath != null &&
        definition.rejectedResolvedPathSubstrings.isNotEmpty) {
      final normalizedPath = storedPath.replaceAll(r'\', '/').toLowerCase();
      if (definition.rejectedResolvedPathSubstrings.any(
        (substring) => normalizedPath.contains(substring.toLowerCase()),
      )) {
        runtimes.add(
          AgentRuntimeInfo(
            definition: definition,
            status: AgentRuntimeStatus.checking,
          ),
        );
        continue;
      }
    }
    if (status != AgentRuntimeStatus.failed) {
      hasUsableEntry = true;
    }
    final normalizedStatus =
        definition.deprecated && status == AgentRuntimeStatus.updateAvailable
        ? AgentRuntimeStatus.installed
        : status;
    final storedMessage = stored['msg'] as String?;
    runtimes.add(
      AgentRuntimeInfo(
        definition: definition,
        status: normalizedStatus,
        installedVersion: stored['iv'] as String?,
        latestVersion: definition.deprecated ? null : stored['lv'] as String?,
        executablePath: storedPath,
        detectionSource: stored['src'] as String?,
        managedByPackageManager: !definition.deprecated && stored['m'] == true,
        message:
            definition.deprecated &&
                normalizedStatus == AgentRuntimeStatus.installed
            ? (storedMessage ?? definition.deprecationMessage)
            : storedMessage,
      ),
    );
  }
  if (!hasUsableEntry) return null;
  return (
    checkedAt: checkedAt,
    endpointFingerprint: endpointFingerprint,
    runtimes: List.unmodifiable(runtimes),
  );
}

/// Decodes the persisted host-ID map stored under
/// `SettingKeys.agentRuntimeSnapshots`.
Map<int, AgentHostRuntimeSnapshot> deserializeAllHostRuntimeSnapshots(
  Map<String, dynamic>? stored,
  List<AgentRuntimeDefinition> definitions, {
  required DateTime now,
  Duration maxAge = agentHostRuntimeSnapshotMaxAge,
}) {
  if (stored == null || stored.isEmpty) return const {};
  final result = <int, AgentHostRuntimeSnapshot>{};
  for (final entry in stored.entries) {
    final hostId = int.tryParse(entry.key);
    if (hostId == null) continue;
    final parsed = deserializeHostRuntimeSnapshot(
      entry.value,
      definitions,
      now: now,
      maxAge: maxAge,
    );
    if (parsed != null) {
      result[hostId] = parsed;
    }
  }
  return result;
}

/// Encodes at most [agentMaxPersistedHosts] most-recent host snapshots for
/// storage in `SettingsService`.
Map<String, Object?> serializeAllHostRuntimeSnapshots(
  Map<int, AgentHostRuntimeSnapshot> snapshots,
) {
  final ordered = snapshots.entries.toList()
    ..sort((a, b) => b.value.checkedAt.compareTo(a.value.checkedAt));
  final encoded = <String, Object?>{};
  for (final entry in ordered.take(agentMaxPersistedHosts)) {
    final serialized = serializeHostRuntimeSnapshot(
      entry.value.runtimes,
      entry.value.checkedAt,
      endpointFingerprint: entry.value.endpointFingerprint,
    );
    if (serialized != null) {
      encoded['${entry.key}'] = serialized;
    }
  }
  return encoded;
}
