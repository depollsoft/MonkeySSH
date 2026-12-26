// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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
          timeout: const Duration(milliseconds: 20),
        ),
        isNull,
      );
    });

    test('gives up when a trickling body outlasts the deadline', () async {
      // Each chunk arrives well inside the timeout, but together they take
      // far longer than it.
      final body = Stream<List<int>>.periodic(
        const Duration(milliseconds: 15),
        (index) => [index],
      ).take(40);
      final stopwatch = Stopwatch()..start();
      expect(
        await fetchWebImageBytes(
          _image,
          client: _stream(body),
          timeout: const Duration(milliseconds: 60),
        ),
        isNull,
      );
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 400)));
    });

    test('a chunk just before the deadline does not extend it', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      Timer(const Duration(milliseconds: 350), () => body.add([1]));
      final stopwatch = Stopwatch()..start();
      expect(
        await fetchWebImageBytes(
          _image,
          client: _stream(body.stream),
          timeout: const Duration(milliseconds: 400),
        ),
        isNull,
      );
      // A deadline that started again at the chunk would end at 750 ms.
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 700)));
    });

    test('gives up when the body stalls', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      body.add([1, 2, 3]);
      expect(
        await fetchWebImageBytes(
          _image,
          client: _stream(body.stream),
          timeout: const Duration(milliseconds: 20),
        ),
        isNull,
      );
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
      await fetchWebImageBytes(
        Uri.parse('https://img.example.com/missing.png'),
        client: client,
      );

      expect(client.closed, isFalse);
    });
  });
}
