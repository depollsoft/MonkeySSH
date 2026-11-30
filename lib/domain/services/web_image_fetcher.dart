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
    // A server that trickles bytes would reset a per-chunk timeout forever,
    // so the whole body shares one deadline.
    final elapsed = Stopwatch()..start();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(timeout)) {
      builder.add(chunk);
      if (builder.length > maxBytes || elapsed.elapsed > timeout) {
        return null;
      }
    }
    return builder.takeBytes();
  } on Exception {
    return null;
  } finally {
    ownedClient?.close();
  }
}
