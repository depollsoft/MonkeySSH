import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;

/// Largest web image a rendered document downloads.
const maxWebImageBytes = 10 * 1024 * 1024;

/// How long the server may send nothing.
const _webImageSilence = Duration(seconds: 20);

/// How long an image may take in all, however steadily it arrives.
const _webImageLimit = Duration(minutes: 3);

/// Downloads an image a rendered document links from the web.
///
/// Returns null for a failed request, a non-image response, or a body over
/// [maxBytes]; the caller shows the image's alt text instead. So it does when
/// nothing arrived for [silence] or the image was not complete after [limit].
/// Its body is read no further once [wanted] says that nobody waits for the
/// image any more.
Future<Uint8List?> fetchWebImageBytes(
  Uri uri, {
  http.Client? client,
  int maxBytes = maxWebImageBytes,
  Duration silence = _webImageSilence,
  Duration limit = _webImageLimit,
  bool Function()? wanted,
}) async {
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    return null;
  }
  final ownedClient = client == null ? http.Client() : null;
  final activeClient = client ?? ownedClient!;
  // A slow link needs time for a large image, so only silence ends a load
  // early. The limit covers the request and the whole body, so that a body
  // that trickles in cannot hold a load slot past it.
  final elapsed = clock.stopwatch()..start();
  try {
    final request = http.Request('GET', uri)
      ..headers['Accept'] = 'image/*,*/*;q=0.5';
    final response = await activeClient.send(request).timeout(silence);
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
      silence: silence,
      remaining: limit - elapsed.elapsed,
      wanted: wanted,
    );
  } on Exception {
    return null;
  } finally {
    ownedClient?.close();
  }
}

/// Collects [body], or null when it runs past [maxBytes] or [remaining],
/// pauses for [silence] or is not [wanted] any more. The subscription is
/// cancelled as soon as one of these happens.
Future<Uint8List?> _readBody(
  Stream<List<int>> body, {
  required int maxBytes,
  required Duration silence,
  required Duration remaining,
  required bool Function()? wanted,
}) {
  final result = Completer<Uint8List?>();
  final builder = BytesBuilder(copy: false);
  late final StreamSubscription<List<int>> subscription;
  Timer? quiet;
  Timer? deadline;
  void finish(Uint8List? bytes) {
    quiet?.cancel();
    deadline?.cancel();
    if (!result.isCompleted) {
      result.complete(bytes);
    }
  }

  void giveUp() {
    unawaited(subscription.cancel());
    finish(null);
  }

  subscription = body.listen(
    (chunk) {
      quiet?.cancel();
      quiet = Timer(silence, giveUp);
      builder.add(chunk);
      if (builder.length > maxBytes || !(wanted?.call() ?? true)) giveUp();
    },
    onError: (Object _) => finish(null),
    onDone: () => finish(builder.takeBytes()),
    cancelOnError: true,
  );
  quiet = Timer(silence, giveUp);
  deadline = Timer(remaining, giveUp);
  return result.future;
}
