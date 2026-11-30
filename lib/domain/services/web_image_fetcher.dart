import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Largest web image a rendered document downloads.
const maxWebImageBytes = 10 * 1024 * 1024;

const _webImageTimeout = Duration(seconds: 20);

/// Downloads an image a rendered document links from the web.
///
/// Returns null for a failed request, a non-image response, or a body over
/// [maxBytes]; the caller shows the image's alt text instead.
Future<Uint8List?> fetchWebImageBytes(
  Uri uri, {
  http.Client? client,
  int maxBytes = maxWebImageBytes,
  Duration timeout = _webImageTimeout,
}) async {
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return null;
  }
  final ownedClient = client == null ? http.Client() : null;
  final activeClient = client ?? ownedClient!;
  // One deadline covers the request and the whole body, so neither a slow
  // answer nor a body that trickles in can hold a load slot past it.
  final elapsed = Stopwatch()..start();
  try {
    final request = http.Request('GET', uri)
      ..headers['Accept'] = 'image/*,*/*;q=0.5';
    final response = await activeClient.send(request).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      return null;
    }
    final contentType = response.headers['content-type']?.toLowerCase();
    if (contentType != null &&
        !contentType.startsWith('image/') &&
        !contentType.startsWith('application/octet-stream') &&
        !contentType.startsWith('text/xml') &&
        !contentType.startsWith('application/xml')) {
      return null;
    }
    final declaredLength = response.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      return null;
    }
    return await _readBody(
      response.stream,
      maxBytes: maxBytes,
      remaining: timeout - elapsed.elapsed,
    );
  } on Exception {
    return null;
  } finally {
    ownedClient?.close();
  }
}

/// Collects [body], or null when it runs past [maxBytes] or [remaining].
/// The subscription is cancelled as soon as either limit is hit.
Future<Uint8List?> _readBody(
  Stream<List<int>> body, {
  required int maxBytes,
  required Duration remaining,
}) {
  if (remaining <= Duration.zero) {
    return Future.value();
  }
  final result = Completer<Uint8List?>();
  final builder = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> subscription;
  Timer? deadline;
  void finish(Uint8List? bytes) {
    deadline?.cancel();
    if (!result.isCompleted) {
      result.complete(bytes);
    }
  }

  subscription = body.listen(
    (chunk) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        unawaited(subscription.cancel());
        finish(null);
      }
    },
    onError: (Object _) => finish(null),
    onDone: () => finish(builder.takeBytes()),
    cancelOnError: true,
  );
  deadline = Timer(remaining, () {
    unawaited(subscription.cancel());
    finish(null);
  });
  return result.future;
}
