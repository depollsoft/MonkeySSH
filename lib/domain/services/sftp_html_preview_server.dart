import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as path;

import 'remote_file_service.dart';

/// A read-only, short-lived web origin for one remote document and its folder.
/// The WebView resolves URLs itself, including resources relative to a CSS
/// file, query strings, fragments and links between nested documents.
class SftpHtmlPreviewServer {
  SftpHtmlPreviewServer._(
    this._server,
    this._sftp,
    this._document,
    this._maxBytes,
    this._draft,
  ) {
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(24, (_) => random.nextInt(256)),
    );
    entry = Uri(
      scheme: 'http',
      host: _server.address.address,
      port: _server.port,
      pathSegments: [token, path.posix.basename(_document)],
    );
    _server.listen((request) => unawaited(_handle(request)));
  }

  /// Binds only to loopback. [draft] shadows the entry file in the editor,
  /// including when the file has never been saved.
  static Future<SftpHtmlPreviewServer> start({
    required SftpClient sftp,
    required String remotePath,
    required int maxBytes,
    String? draft,
  }) async => SftpHtmlPreviewServer._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    sftp,
    remotePath,
    maxBytes,
    draft,
  );

  final HttpServer _server;
  final SftpClient _sftp;
  final String _document;
  final int _maxBytes;
  final String? _draft;
  bool _closed = false;
  int _pending = 0;

  /// URL of the selected file, including a random per-view capability.
  late final Uri entry;

  /// Stops serving this preview without closing the browser's SFTP session.
  Future<void> close() async {
    _closed = true;
    await _server.close(force: true);
  }

  /// Only the preview origin may replace the document in the WebView.
  bool owns(Uri uri) =>
      uri.scheme == entry.scheme && uri.authority == entry.authority;

  bool _hasToken(Uri uri) {
    if (!owns(uri)) return false;
    try {
      return uri.pathSegments.firstOrNull == entry.pathSegments.first;
    } on FormatException {
      // A malformed UTF-8 escape in a link is not a remote filename.
      return false;
    }
  }

  /// Resolves only literal path components below the selected folder.
  /// Decode once, before validating, including on Windows OpenSSH hosts.
  String? remotePath(Uri uri) {
    if (!_hasToken(uri)) return null;
    final parts = uri.pathSegments.skip(1);
    if (parts.isEmpty ||
        parts.any(
          (part) =>
              part.isEmpty ||
              part == '.' ||
              part == '..' ||
              part.contains(RegExp(r'[/\\:\x00]')),
        )) {
      return null;
    }
    final target = joinRemotePath(parentSftpPath(_document), parts.join('/'));
    if (target != _document && parts.any((part) => part.startsWith('.'))) {
      return null;
    }
    return target;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      response.headers
        ..set('Cache-Control', 'no-store')
        ..set('Referrer-Policy', 'same-origin')
        ..set('X-Content-Type-Options', 'nosniff')
        ..set('Cross-Origin-Resource-Policy', 'same-origin')
        ..set(
          'Content-Security-Policy',
          "default-src 'none'; base-uri 'self'; form-action 'none'; "
              "frame-ancestors 'none'; style-src 'self' 'unsafe-inline'; "
              "img-src 'self' data:; font-src 'self' data:; media-src 'self'",
        );
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      final uri = request.requestedUri;
      if (!owns(uri) || request.headers.host != entry.host) {
        response.statusCode = HttpStatus.forbidden;
        return;
      }
      if (!_hasToken(uri)) {
        // Root-relative URLs drop the token. Only a referring page or CSS
        // file from this very preview can put them back under its root.
        final from = Uri.tryParse(request.headers.value('Referer') ?? '');
        if (from == null || !_hasToken(from)) {
          response.statusCode = HttpStatus.forbidden;
          return;
        }
        _redirect(
          response,
          uri.replace(
            pathSegments: [entry.pathSegments.first, ...uri.pathSegments],
          ),
        );
        return;
      }
      if (_pending >= 8) {
        response.statusCode = HttpStatus.serviceUnavailable;
        return;
      }
      _pending++;
      final timer = Stopwatch()..start();
      try {
        await _serve(uri, response, timer).timeout(_timeout);
      } finally {
        timer.stop();
        _pending--;
      }
    } on TimeoutException {
      _error(
        response,
        HttpStatus.gatewayTimeout,
        'The SFTP request timed out.',
      );
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) {
        _missing(response);
      } else {
        _error(response, HttpStatus.forbidden, 'Cannot read this file.');
      }
    } on Object {
      // Never send a raw SSH exception or a remote path to the page.
      _error(
        response,
        HttpStatus.badGateway,
        'Could not load this file over SFTP.',
      );
    } finally {
      // Navigation can cancel outstanding resource requests at any time.
      try {
        await response.close();
      } on IOException {
        // The WebView stopped listening.
      }
    }
  }

  static const _timeout = Duration(seconds: 30);

  Future<void> _serve(Uri uri, HttpResponse response, Stopwatch timer) async {
    if (uri.path.endsWith('/') || uri.pathSegments.length == 1) {
      _redirect(
        response,
        uri.replace(
          pathSegments: [
            ...uri.pathSegments.where((s) => s.isNotEmpty),
            'index.html',
          ],
        ),
      );
      return;
    }
    final target = remotePath(uri);
    if (target == null) return _missing(response);
    final mime = lookupMimeType(target);
    final draft = _draft;
    final Uint8List bytes;
    if (target == _document && draft != null) {
      bytes = utf8.encode(draft);
    } else {
      // Never follow a symlink in a page-supplied path, including a link
      // masquerading as a directory partway down the tree.
      var current = parentSftpPath(_document);
      late SftpFileAttrs attrs;
      for (final part in uri.pathSegments.skip(1)) {
        if (_closed || !timer.isRunning) return;
        current = joinRemotePath(current, part);
        attrs = await _sftp.stat(current, followLink: false);
        if (attrs.isSymbolicLink || (current != target && !attrs.isDirectory)) {
          return _missing(response);
        }
      }
      if (attrs.isDirectory) {
        _redirect(
          response,
          uri.replace(pathSegments: [...uri.pathSegments, 'index.html']),
        );
        return;
      }
      if (!attrs.isFile || !_allowedType(mime)) {
        return _missing(response);
      }
      if ((attrs.size ?? 0) > _maxBytes) return _tooLarge(response);
      if (_closed || !timer.isRunning) return;
      final file = await _sftp.open(target);
      try {
        if (_closed || !timer.isRunning) return;
        bytes = await file
            .readBytes(length: _maxBytes + 1)
            .timeout(_timeout - timer.elapsed);
      } finally {
        await file.close();
      }
    }
    if (_closed || !timer.isRunning) return;
    if (bytes.length > _maxBytes) return _tooLarge(response);
    response
      ..headers.contentType = ContentType.parse(
        mime == 'text/html' || mime == 'text/css'
            ? '$mime; charset=utf-8'
            : mime!,
      )
      ..contentLength = bytes.length
      ..add(bytes);
  }

  static bool _allowedType(String? mime) =>
      mime == 'text/html' ||
      mime == 'text/css' ||
      (mime != null &&
          (mime.startsWith('image/') ||
              mime.startsWith('font/') ||
              mime.startsWith('audio/') ||
              mime.startsWith('video/')));

  static void _redirect(HttpResponse response, Uri location) {
    response
      ..statusCode = HttpStatus.found
      ..headers.set(HttpHeaders.locationHeader, location.toString());
  }

  static void _missing(HttpResponse response) => _error(
    response,
    HttpStatus.notFound,
    'File not found in this preview folder.',
  );

  static void _tooLarge(HttpResponse response) => _error(
    response,
    HttpStatus.requestEntityTooLarge,
    'File too large to preview.',
  );

  static void _error(HttpResponse response, int status, String message) {
    response
      ..statusCode = status
      ..headers.contentType = ContentType.text
      ..write(message);
  }
}
