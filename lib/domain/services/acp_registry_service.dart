import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../models/acp_registry.dart';
import 'diagnostics_log_service.dart';

/// Default network timeout for fetching the Official ACP Registry catalog.
const defaultAcpRegistryTimeout = Duration(seconds: 15);

/// Default in-memory cache lifetime for the fetched ACP Registry catalog.
const defaultAcpRegistryCacheTtl = Duration(minutes: 15);

/// Maximum accepted response payload size for `registry.json` (4 MiB).
const defaultAcpRegistryMaxResponseBytes = 4 * 1024 * 1024;

/// Maximum number of HTTPS redirects followed while fetching the registry.
const _maxRegistryRedirects = 5;

/// Error raised when the Official ACP Registry catalog cannot be fetched or
/// decoded safely.
final class AcpRegistryFetchException implements Exception {
  /// Creates a registry fetch exception with a user-facing [message].
  const AcpRegistryFetchException(
    this.message, {
    this.statusCode,
    this.isTimeout = false,
  });

  /// Short, user-facing failure description.
  final String message;

  /// Optional HTTP status code when the server returned a non-200 response.
  final int? statusCode;

  /// Whether the failure was caused by a request timeout.
  final bool isTimeout;

  @override
  String toString() => 'AcpRegistryFetchException($message)';
}

/// Fetches, validates, and caches the Official ACP Registry catalog.
class AcpRegistryService {
  /// Creates an [AcpRegistryService].
  ///
  /// [registryUri] defaults to [defaultAcpRegistryUri] and must use `https://`.
  AcpRegistryService({
    http.Client? client,
    Uri? registryUri,
    Duration timeout = defaultAcpRegistryTimeout,
    Duration cacheTtl = defaultAcpRegistryCacheTtl,
    int maxResponseBytes = defaultAcpRegistryMaxResponseBytes,
    DateTime Function() clock = DateTime.now,
    DiagnosticsLogger diagnostics = const NoopDiagnosticsLogger(),
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _registryUri = _validateRegistryUri(
         registryUri ?? defaultAcpRegistryUri,
       ),
       _timeout = timeout,
       _cacheTtl = cacheTtl,
       _maxResponseBytes = maxResponseBytes,
       _clock = clock,
       _diagnostics = diagnostics {
    if (_timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be positive.');
    }
    if (_cacheTtl < Duration.zero) {
      throw ArgumentError.value(cacheTtl, 'cacheTtl', 'Must be non-negative.');
    }
    if (_maxResponseBytes <= 0) {
      throw ArgumentError.value(
        maxResponseBytes,
        'maxResponseBytes',
        'Must be positive.',
      );
    }
  }

  final http.Client _client;
  final bool _ownsClient;
  final Uri _registryUri;
  final Duration _timeout;
  final Duration _cacheTtl;
  final int _maxResponseBytes;
  final DateTime Function() _clock;
  final DiagnosticsLogger _diagnostics;

  AcpRegistryCatalog? _cachedCatalog;
  DateTime? _cachedAt;
  Future<AcpRegistryCatalog>? _pendingFetch;
  var _fetchGeneration = 0;

  /// Returns the cached catalog if still fresh, or fetches it from the
  /// Official ACP Registry.
  ///
  /// Pass `forceRefresh: true` to bypass the in-memory TTL cache.
  Future<AcpRegistryCatalog> fetchCatalog({bool forceRefresh = false}) async {
    final now = _clock();
    if (!forceRefresh &&
        _cachedCatalog != null &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < _cacheTtl) {
      _diagnostics.debug(
        'acp_registry',
        'fetch_cache_hit',
        fields: <String, Object?>{'agentCount': _cachedCatalog!.agents.length},
      );
      return _cachedCatalog!;
    }

    if (!forceRefresh && _pendingFetch != null) {
      return _pendingFetch!;
    }

    final generation = ++_fetchGeneration;
    final fetchFuture = _performFetch(
      forceRefresh: forceRefresh,
      generation: generation,
    );
    _pendingFetch = fetchFuture;
    try {
      return await fetchFuture;
    } finally {
      if (identical(_pendingFetch, fetchFuture)) {
        _pendingFetch = null;
      }
    }
  }

  /// Clears any cached catalog so the next [fetchCatalog] fetches fresh data.
  void clearCache() {
    _fetchGeneration += 1;
    _cachedCatalog = null;
    _cachedAt = null;
  }

  /// Releases the underlying HTTP client when owned by this service.
  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }

  Future<AcpRegistryCatalog> _performFetch({
    required bool forceRefresh,
    required int generation,
  }) async {
    final startedAt = _clock();
    final stopwatch = Stopwatch()..start();
    _diagnostics.debug(
      'acp_registry',
      'fetch_started',
      fields: <String, Object?>{'forceRefresh': forceRefresh},
    );

    try {
      final streamedResponse = await _sendWithValidatedRedirects(
        stopwatch: stopwatch,
      );
      final statusCode = streamedResponse.statusCode;
      if (statusCode != 200) {
        // Best-effort cancellation of unread error response streams without
        // blocking error propagation.
        unawaited(_drainSafely(streamedResponse.stream));
        _logFailure(errorType: 'http_status', statusCode: statusCode);
        throw AcpRegistryFetchException(
          'ACP Registry returned HTTP $statusCode.',
          statusCode: statusCode,
        );
      }

      final declaredLength = streamedResponse.contentLength;
      if (declaredLength != null && declaredLength > _maxResponseBytes) {
        unawaited(_drainSafely(streamedResponse.stream));
        _logFailure(errorType: 'response_too_large');
        throw const AcpRegistryFetchException(
          'ACP Registry response exceeded the maximum allowed size.',
        );
      }

      final bytes = await _readBoundedBody(
        streamedResponse.stream,
        remaining: _timeout - stopwatch.elapsed,
      );

      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        _logFailure(errorType: 'invalid_json');
        throw const AcpRegistryFetchException(
          'ACP Registry returned invalid JSON.',
        );
      }

      final AcpRegistryCatalog catalog;
      try {
        catalog = AcpRegistryCatalog.fromJson(decoded, skipInvalidAgents: true);
      } on FormatException {
        _logFailure(errorType: 'invalid_schema');
        throw const AcpRegistryFetchException(
          'ACP Registry catalog format was not recognized.',
        );
      }

      final completedAt = _clock();
      if (generation == _fetchGeneration) {
        _cachedCatalog = catalog;
        _cachedAt = completedAt;
      }
      _diagnostics.info(
        'acp_registry',
        'fetch_succeeded',
        fields: <String, Object?>{
          'agentCount': catalog.agents.length,
          'skippedCount': catalog.skippedAgentCount,
          'bytes': bytes.length,
          'durationMs': completedAt.difference(startedAt).inMilliseconds,
        },
      );
      return catalog;
    } on AcpRegistryFetchException {
      rethrow;
    } on TimeoutException {
      _logFailure(errorType: 'timeout', timedOut: true);
      throw const AcpRegistryFetchException(
        'Timed out while loading the ACP Registry. Try again.',
        isTimeout: true,
      );
    } on http.ClientException {
      _logFailure(errorType: 'network_error');
      throw const AcpRegistryFetchException(
        'Could not reach the ACP Registry. Check your connection and try '
        'again.',
      );
    } on Object {
      _logFailure(errorType: 'unexpected_error');
      throw const AcpRegistryFetchException(
        'Could not load the ACP Registry. Try again.',
      );
    }
  }

  Future<http.StreamedResponse> _sendWithValidatedRedirects({
    required Stopwatch stopwatch,
  }) async {
    var currentUri = _registryUri;
    for (var redirectCount = 0; ; redirectCount++) {
      final remaining = _timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('ACP Registry request timed out.');
      }

      final request = http.Request('GET', currentUri)
        ..followRedirects = false
        ..maxRedirects = 0
        ..headers['Accept'] = 'application/json'
        ..headers['User-Agent'] = 'MonkeySSH';

      final response = await _client.send(request).timeout(remaining);
      final responseUrl = response.request?.url;
      if (responseUrl != null) {
        try {
          _validateRegistryUri(responseUrl);
        } on FormatException {
          unawaited(_drainSafely(response.stream));
          _logFailure(
            errorType: 'insecure_redirect',
            statusCode: response.statusCode,
          );
          throw AcpRegistryFetchException(
            'ACP Registry redirected to an insecure or invalid URL.',
            statusCode: response.statusCode,
          );
        }
      }

      if (!_isRedirectStatus(response.statusCode)) {
        return response;
      }

      unawaited(_drainSafely(response.stream));
      final location = _headerValue(response.headers, 'location')?.trim();
      if (location == null || location.isEmpty) {
        _logFailure(
          errorType: 'invalid_redirect',
          statusCode: response.statusCode,
        );
        throw AcpRegistryFetchException(
          'ACP Registry returned a redirect without a destination.',
          statusCode: response.statusCode,
        );
      }

      final Uri nextUri;
      try {
        nextUri = _validateRegistryUri(currentUri.resolve(location));
      } on FormatException {
        _logFailure(
          errorType: 'insecure_redirect',
          statusCode: response.statusCode,
        );
        throw AcpRegistryFetchException(
          'ACP Registry redirected to an insecure or invalid URL.',
          statusCode: response.statusCode,
        );
      }

      if (redirectCount >= _maxRegistryRedirects) {
        _logFailure(
          errorType: 'too_many_redirects',
          statusCode: response.statusCode,
        );
        throw AcpRegistryFetchException(
          'ACP Registry returned too many redirects.',
          statusCode: response.statusCode,
        );
      }

      currentUri = nextUri;
    }
  }

  static bool _isRedirectStatus(int statusCode) =>
      statusCode == 301 ||
      statusCode == 302 ||
      statusCode == 303 ||
      statusCode == 307 ||
      statusCode == 308;

  static String? _headerValue(Map<String, String> headers, String name) {
    final direct = headers[name];
    if (direct != null) {
      return direct;
    }
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) {
        return entry.value;
      }
    }
    return null;
  }

  Future<Uint8List> _readBoundedBody(
    http.ByteStream stream, {
    required Duration remaining,
  }) async {
    final builder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>();
    late final StreamSubscription<List<int>> subscription;

    if (remaining <= Duration.zero) {
      unawaited(_drainSafely(stream));
      throw TimeoutException('ACP Registry read timed out.');
    }

    final timer = Timer(remaining, () {
      if (!completer.isCompleted) {
        unawaited(subscription.cancel());
        completer.completeError(
          TimeoutException('ACP Registry read timed out.'),
        );
      }
    });

    subscription = stream.listen(
      (chunk) {
        if (builder.length + chunk.length > _maxResponseBytes) {
          timer.cancel();
          unawaited(subscription.cancel());
          if (!completer.isCompleted) {
            _logFailure(errorType: 'response_too_large');
            completer.completeError(
              const AcpRegistryFetchException(
                'ACP Registry response exceeded the maximum allowed size.',
              ),
            );
          }
          return;
        }
        builder.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.complete(builder.takeBytes());
        }
      },
      cancelOnError: true,
    );

    return completer.future;
  }

  Future<void> _drainSafely(http.ByteStream stream) async {
    try {
      await stream.listen((_) {}).cancel();
    } on Object {
      // Best-effort cleanup of unread response streams.
    }
  }

  void _logFailure({
    required String errorType,
    int? statusCode,
    bool timedOut = false,
  }) {
    _diagnostics.warning(
      'acp_registry',
      'fetch_failed',
      fields: <String, Object?>{
        'errorType': errorType,
        'timedOut': timedOut,
        'statusCode': ?statusCode,
      },
    );
  }

  static Uri _validateRegistryUri(Uri uri) {
    validateAcpRegistryHttpsUrl(uri.toString(), fieldName: 'registryUri');
    return uri;
  }
}

/// Provider for [AcpRegistryService].
final acpRegistryServiceProvider = Provider<AcpRegistryService>((ref) {
  final service = AcpRegistryService(
    diagnostics: ref.watch(diagnosticsLoggerProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

/// Provider for the currently fetched [AcpRegistryCatalog].
final acpRegistryCatalogProvider =
    FutureProvider.autoDispose<AcpRegistryCatalog>(
      (ref) => ref.watch(acpRegistryServiceProvider).fetchCatalog(),
    );
