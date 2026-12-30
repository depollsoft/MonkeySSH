// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:monkeyssh/domain/services/web_image_fetcher.dart';

final _image = Uri.parse('https://img.example.com/badge.png');
final _bytes = Uint8List.fromList(List<int>.generate(64, (i) => i));

MockClient _respond(
  List<int> body, {
  int status = 200,
  String? contentType = 'image/png',
  void Function(http.BaseRequest request)? onRequest,
}) => MockClient((request) async {
  onRequest?.call(request);
  return http.Response.bytes(
    body,
    status,
    headers: {'content-type': ?contentType},
  );
});

/// Streams [chunks] with no declared length, as a chunked response does.
MockClient _stream(
  Stream<List<int>> chunks, {
  String contentType = 'image/png',
}) => MockClient.streaming(
  (request, _) async => http.StreamedResponse(
    chunks,
    200,
    headers: {'content-type': contentType},
  ),
);

class _TrackingClient extends http.BaseClient {
  _TrackingClient(this._inner);

  final http.Client _inner;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closed = true;
    _inner.close();
  }
}

void main() {
  group('fetchWebImageBytes', () {
    test('returns the body of an image response', () async {
      http.BaseRequest? sent;
      final bytes = await fetchWebImageBytes(
        _image,
        client: _respond(_bytes, onRequest: (request) => sent = request),
      );

      expect(bytes, _bytes);
      expect(sent!.method, 'GET');
      expect(sent!.url, _image);
      expect(sent!.headers['Accept'], 'image/*,*/*;q=0.5');
    });

    test('fetches plain http too', () async {
      expect(
        await fetchWebImageBytes(
          Uri.parse('http://img.example.com/a.png'),
          client: _respond(_bytes),
        ),
        _bytes,
      );
    });

    for (final uri in [
      'file:///etc/passwd',
      'ftp://example.com/a.png',
      'data:image/png;base64,AAAA',
      '/relative/a.png',
    ]) {
      test('does not request $uri', () async {
        var requests = 0;
        final bytes = await fetchWebImageBytes(
          Uri.parse(uri),
          client: _respond(_bytes, onRequest: (_) => requests++),
        );

        expect(bytes, isNull);
        expect(requests, 0);
      });
    }

    for (final status in [301, 304, 403, 404, 500, 503]) {
      test('returns null for status $status', () async {
        expect(
          await fetchWebImageBytes(
            _image,
            client: _respond(_bytes, status: status),
          ),
          isNull,
        );
      });
    }

    for (final contentType in [
      'image/png',
      'IMAGE/JPEG',
      'image/svg+xml; charset=utf-8',
      'application/octet-stream',
      'text/xml',
      'application/xml',
      null,
    ]) {
      test('accepts content type $contentType', () async {
        expect(
          await fetchWebImageBytes(
            _image,
            client: _respond(_bytes, contentType: contentType),
          ),
          _bytes,
        );
      });
    }

    for (final contentType in [
      'text/html; charset=utf-8',
      'application/json',
      'text/plain',
    ]) {
      test('rejects content type $contentType', () async {
        expect(
          await fetchWebImageBytes(
            _image,
            client: _respond(_bytes, contentType: contentType),
          ),
          isNull,
        );
      });
    }

    test('rejects a body whose declared length is over the limit', () async {
      expect(
        await fetchWebImageBytes(
          _image,
          client: _respond(_bytes),
          maxBytes: _bytes.length - 1,
        ),
        isNull,
      );
    });

    test('accepts a body exactly at the limit', () async {
      expect(
        await fetchWebImageBytes(
          _image,
          client: _respond(_bytes),
          maxBytes: _bytes.length,
        ),
        _bytes,
      );
    });

    test('joins the chunks of a streamed body', () async {
      expect(
        await fetchWebImageBytes(
          _image,
          client: _stream(
            Stream.fromIterable([
              [1, 2],
              [3],
              [4, 5, 6],
            ]),
          ),
        ),
        [1, 2, 3, 4, 5, 6],
      );
    });

    test('stops reading a streamed body that grows past the limit', () async {
      var chunksRead = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          chunksRead++;
          yield List<int>.filled(16, 7);
        }
      }

      expect(
        await fetchWebImageBytes(
          _image,
          client: _stream(endless()),
          maxBytes: 40,
        ),
        isNull,
      );
      expect(chunksRead, lessThan(10));
    });

    test('gives up when the server does not answer in time', () async {
      final never = Completer<http.StreamedResponse>();
      expect(
        await fetchWebImageBytes(
          _image,
          client: MockClient.streaming((request, _) => never.future),
          silence: const Duration(milliseconds: 20),
        ),
        isNull,
      );
    });

    /// Loads a body whose chunk N of one byte arrives [every] after the last,
    /// and tells when the load ended, with what, and how many were read.
    ({Duration at, Uint8List? bytes, int read}) load({
      required Duration every,
      required int chunks,
      Duration answersAfter = Duration.zero,
    }) => fakeAsync((async) {
      Uint8List? bytes;
      Duration? at;
      var read = 0;
      unawaited(
        fetchWebImageBytes(
          _image,
          client: MockClient.streaming((request, _) async {
            await Future<void>.delayed(answersAfter);
            final body = StreamController<List<int>>();
            Timer.periodic(every, (timer) {
              if (body.hasListener) body.add([read++]);
              if (body.hasListener && read < chunks) return;
              timer.cancel();
              unawaited(body.close());
            });
            return http.StreamedResponse(
              body.stream,
              200,
              headers: {'content-type': 'image/png'},
            );
          }),
        ).then((result) {
          at = async.elapsed;
          bytes = result;
        }),
      );
      async.elapse(const Duration(hours: 1));
      return (at: at!, bytes: bytes, read: read);
    });

    test('takes the time a slow link needs', () {
      final result = load(every: const Duration(seconds: 15), chunks: 10);
      expect(result.bytes, [for (var i = 0; i < 10; i++) i]);
      expect(result.at, const Duration(seconds: 150));
    });

    test('gives up once nothing arrived for 20 seconds', () {
      final result = load(every: const Duration(seconds: 21), chunks: 10);
      expect(result.bytes, isNull);
      expect(result.at, const Duration(seconds: 20));
      expect(result.read, 0);
    });

    test('counts the silence from the last chunk', () {
      fakeAsync((async) {
        final body = StreamController<List<int>>();
        Duration? at;
        unawaited(
          fetchWebImageBytes(
            _image,
            client: _stream(body.stream),
          ).then((_) => at = async.elapsed),
        );
        Timer(const Duration(seconds: 19), () => body.add([1]));
        async.elapse(const Duration(seconds: 38));
        expect(at, isNull);
        expect(body.hasListener, isTrue);
        async.elapse(const Duration(seconds: 1));
        expect(at, const Duration(seconds: 39));
        expect(body.hasListener, isFalse);
        unawaited(body.close());
      });
    });

    test('stops reading once nobody wants the image', () {
      fakeAsync((async) {
        final body = StreamController<List<int>>();
        var wanted = true;
        final results = <Uint8List?>[];
        unawaited(
          fetchWebImageBytes(
            _image,
            client: _stream(body.stream),
            wanted: () => wanted,
          ).then(results.add),
        );
        body.add([1]);
        async.elapse(const Duration(seconds: 1));
        expect(results, isEmpty);
        wanted = false;
        body.add([2]);
        async.flushMicrotasks();
        expect(results, [null]);
        expect(body.hasListener, isFalse);
        unawaited(body.close());
      });
    });

    test('ends a body that trickles in after three minutes', () {
      final result = load(
        every: const Duration(seconds: 10),
        chunks: 1000,
        answersAfter: const Duration(seconds: 15),
      );
      expect(result.bytes, isNull);
      // The wait for the answer counts as well.
      expect(result.at, const Duration(minutes: 3));
      expect(result.read, 16);
    });

    for (final (label, error) in [
      ('a client failure', http.ClientException('connection reset')),
      ('a socket failure', const SocketException('no route to host')),
      ('a TLS failure', const HandshakeException('bad certificate')),
    ]) {
      test('returns null on $label', () async {
        expect(
          await fetchWebImageBytes(
            _image,
            client: MockClient((_) async => throw error),
          ),
          isNull,
        );
      });
    }

    test('a body that fails midway returns null', () async {
      Stream<List<int>> failing() async* {
        yield [1, 2];
        throw http.ClientException('connection reset');
      }

      expect(
        await fetchWebImageBytes(_image, client: _stream(failing())),
        isNull,
      );
    });

    test('leaves a client the caller passed open', () async {
      final client = _TrackingClient(_respond(_bytes));

      await fetchWebImageBytes(_image, client: client);

      expect(client.closed, isFalse);
    });
  });
}
