import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:html/parser.dart' as html;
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
    this._siteRoot,
    this._maxBytes,
    this._maxDocumentBytes,
    this._draft,
    this._timeout,
  ) {
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(24, (_) => random.nextInt(256)),
    );
    entry = Uri(
      scheme: 'http',
      host: _server.address.address,
      port: _server.port,
      pathSegments: [
        token,
        ...path.posix.relative(_document, from: _siteRoot).split('/'),
      ],
    );
    _server.listen((request) => unawaited(_handle(request)));
  }

  /// Binds only to loopback. [draft] shadows the entry file in the editor,
  /// including when the file has never been saved. [siteRoot] keeps links
  /// relative to the same site when editing a nested page. [maxDocumentBytes]
  /// overrides [maxBytes] only for the selected, saved HTML document.
  static Future<SftpHtmlPreviewServer> start({
    required SftpClient sftp,
    required String remotePath,
    required int maxBytes,
    int? maxDocumentBytes,
    String? draft,
    String? siteRoot,
    Duration requestTimeout = const Duration(seconds: 30),
  }) async {
    final root = siteRoot ?? parentSftpPath(remotePath);
    if (!path.posix.isWithin(root, remotePath)) {
      throw ArgumentError(
        'The preview document must be inside its site folder.',
      );
    }
    return SftpHtmlPreviewServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      sftp,
      remotePath,
      root,
      maxBytes,
      maxDocumentBytes ?? maxBytes,
      draft,
      requestTimeout,
    );
  }

  final HttpServer _server;
  final SftpClient _sftp;
  final String _document;
  final String _siteRoot;
  final int _maxBytes;
  final int _maxDocumentBytes;
  final String? _draft;
  final Duration _timeout;
  bool _closed = false;

  // The SFTP client is shared with the editor. Reopening a preview must not
  // reset the limit while operations from its predecessor are still pending.
  static final _pending = Expando<int>();
  static final _largeDocument = Expando<HttpResponse>();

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
    final target = joinRemotePath(_siteRoot, parts.join('/'));
    if (target != _document && parts.any((part) => part.startsWith('.'))) {
      return null;
    }
    return target;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      // Run local scripts in an opaque sandbox. No fetch/XHR, remote
      // subresources, frames, form submissions or access to origin storage.
      final origin = entry.origin;
      response.headers
        ..set('Cache-Control', 'no-store')
        ..set('Referrer-Policy', 'same-origin')
        ..set('X-Content-Type-Options', 'nosniff')
        ..set(
          'Content-Security-Policy',
          "sandbox allow-scripts; default-src 'none'; frame-ancestors 'none'; "
              "base-uri $origin; form-action 'none'; connect-src 'none'; "
              "script-src $origin 'unsafe-inline'; worker-src 'none'; "
              "style-src $origin 'unsafe-inline'; img-src $origin data:; "
              'font-src $origin data:; media-src $origin',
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
      if (_closed) return;
      final pending = _pending[_sftp] ?? 0;
      if (pending >= 8) {
        response.statusCode = HttpStatus.serviceUnavailable;
        return;
      }
      _pending[_sftp] = pending + 1;
      var expired = false;
      // A timeout ends the HTTP response, not the underlying SFTP request.
      // Release the slot only once that operation and any handle close finish.
      final operation = _serve(uri, request, () => expired || _closed);
      try {
        await operation
            .whenComplete(() {
              _pending[_sftp] = _pending[_sftp]! - 1;
              if (identical(_largeDocument[_sftp], response)) {
                // Keep the extra allowance reserved until both SFTP and
                // the HTTP write finish, even when one side times out.
                response.done
                    .whenComplete(() => _largeDocument[_sftp] = null)
                    .ignore();
              }
            })
            .timeout(_timeout);
      } finally {
        expired = true;
      }
    } on TimeoutException {
      if (_closed) return;
      _error(
        response,
        HttpStatus.gatewayTimeout,
        'The SFTP request timed out.',
      );
    } on SftpStatusError catch (error) {
      if (_closed) return;
      if (error.code == SftpStatusCode.noSuchFile) {
        _missing(response);
      } else {
        _error(response, HttpStatus.forbidden, 'Cannot read this file.');
      }
    } on Object {
      if (_closed) return;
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

  Future<void> _serve(
    Uri uri,
    HttpRequest request,
    bool Function() cancelled,
  ) async {
    final response = request.response;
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
    final chunks = <Uint8List>[];
    var length = 0;
    final isDraft = target == _document && draft != null;
    if (isDraft) {
      if (draft.length > _maxBytes) return _tooLarge(response);
      final bytes = utf8.encode(draft);
      if (bytes.length > _maxBytes) return _tooLarge(response);
      chunks.add(bytes);
      length = bytes.length;
    } else {
      // Never follow a symlink in a page-supplied path, including a link
      // masquerading as a directory partway down the tree.
      var current = _siteRoot;
      late SftpFileAttrs attrs;
      for (final part in uri.pathSegments.skip(1)) {
        current = joinRemotePath(current, part);
        attrs = await _sftp.stat(current, followLink: false);
        if (cancelled()) return;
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
      final limit = target == _document && mime == 'text/html'
          ? _maxDocumentBytes
          : _maxBytes;
      if ((attrs.size ?? 0) > limit) return _tooLarge(response);
      if (!_reserveSpace(response, attrs.size ?? 0)) return;
      final file = await _sftp.open(target);
      try {
        if (cancelled()) return;
        // Validate the entire response before exposing any executable
        // content. Sizes may be absent or stale. Keep the original chunks
        // so a large gallery needs no second contiguous copy.
        await for (final chunk in _readAsset(file, attrs.size, limit)) {
          if (cancelled()) return;
          length += chunk.length;
          if (length > limit) break;
          if (!_reserveSpace(response, length)) return;
          chunks.add(chunk);
        }
      } finally {
        await file.close();
      }
      if (cancelled()) return;
      if (length > limit) return _tooLarge(response);
    }
    // Module and font loads from an opaque sandbox require CORS. Only
    // authorize those resource destinations, never a script's fetch/XHR.
    final destination = request.headers.value('Sec-Fetch-Dest');
    if (request.headers.value('Origin') == 'null' &&
        ((destination == 'script' && mime == 'text/javascript') ||
            (destination == 'font' &&
                mime != null &&
                mime.startsWith('font/')))) {
      response.headers.set('Access-Control-Allow-Origin', 'null');
    }
    // Only editor text was encoded here. Saved pages can declare their
    // own encoding, which an HTTP charset would override.
    response.headers.contentType = isDraft
        ? ContentType.html
        : ContentType.parse(mime!);
    // Never decode or build a DOM for a large standalone document. Its
    // relative URLs still resolve normally, and rooted requests still
    // require a referring URL with the preview token.
    final roots = switch (mime) {
      'text/html' => _htmlRoots,
      'text/css' => _cssRoots,
      _ => null,
    };
    if (length <= _maxBytes && roots != null) {
      final bytes = BytesBuilder(copy: false);
      chunks.forEach(bytes.add);
      final body = _rootedLinks(bytes.takeBytes(), roots);
      response
        ..contentLength = body.length
        ..add(body);
    } else {
      response.contentLength = length;
      chunks.forEach(response.add);
    }
  }

  // Ask for a small file and a single byte past it in the same round trip.
  // A file that grew after stat still has to pass the normal size check.
  Stream<Uint8List> _readAsset(SftpFile file, int? size, int limit) async* {
    var offset = 0;
    if (size != null && size > 0 && size <= 64 * 1024) {
      await for (final chunk in file.read(length: size + 1, chunkSize: size)) {
        offset += chunk.length;
        yield chunk;
      }
      if (offset <= size || offset > limit) return;
    }
    yield* file.read(
      offset: offset,
      length: limit + 1 - offset,
      maxPendingRequests: 16,
    );
  }

  // A page can request itself repeatedly. Let only one request per SFTP
  // client exceed the normal resource budget, including across previews.
  bool _reserveSpace(HttpResponse response, int size) {
    if (size <= _maxBytes) return true;
    if (identical(_largeDocument[_sftp] ??= response, response)) return true;
    response.statusCode = HttpStatus.serviceUnavailable;
    return false;
  }

  // Sandboxed documents can omit the referrer needed for a root-relative
  // request. Prefix the URLs themselves with this preview's token. Use one
  // character per byte for offsets, leaving the source encoding intact.
  Uint8List _rootedLinks(
    Uint8List bytes,
    Iterable<int> Function(String) findRoots,
  ) {
    final offsets = findRoots(latin1.decode(bytes))
        .where((offset) => bytes[offset] == 0x2f)
        .toSet();
    final prefix = ascii.encode('/${entry.pathSegments.first}');
    if (offsets.isEmpty ||
        bytes.length + offsets.length * prefix.length > _maxBytes) {
      return bytes;
    }
    final result = BytesBuilder(copy: false);
    var start = 0;
    for (final offset in offsets.toList()..sort()) {
      result
        ..add(Uint8List.sublistView(bytes, start, offset))
        ..add(prefix);
      start = offset;
    }
    return (result..add(Uint8List.sublistView(bytes, start))).takeBytes();
  }

  static final _hasRootedLink = RegExp(
    r'''(?:href|src|poster)\s*=\s*["']?\s*/(?!/)|srcset\s*=|\burl\(|@import''',
    caseSensitive: false,
  );

  static Iterable<int> _htmlRoots(String source) sync* {
    if (!_hasRootedLink.hasMatch(source)) return;
    // The parser folds CRLF to LF before reporting offsets. Replace CR in
    // its private copy so spans still index the original bytes.
    final document = html.parse(
      source.replaceAll('\r', ' '),
      generateSpans: true,
    );
    for (final node in document.querySelectorAll(
      '[href], [src], [poster], [srcset], [imagesrcset], [style], style',
    )) {
      if (node.localName == 'style' && node.sourceSpan != null) {
        final start = node.sourceSpan!.end.offset;
        for (final index in _cssRoots(node.text)) {
          yield start + index;
        }
      }
      final spans = node.attributeValueSpans;
      if (spans == null) continue;
      for (final attr in spans.entries) {
        final span = attr.value;
        switch (attr.key) {
          case 'src' || 'href' || 'poster':
            final value = span.text.trimLeft();
            if (value.startsWith('/') && !value.startsWith('//')) {
              yield span.end.offset - value.length;
            }
          case 'srcset' || 'imagesrcset':
            for (final index in _srcsetRoots(span.text)) {
              yield span.start.offset + index;
            }
          case 'style':
            for (final index in _cssRoots(span.text)) {
              yield span.start.offset + index;
            }
        }
      }
    }
  }

  // A URL candidate runs to whitespace. Commas inside the URL (notably in
  // data URLs) are part of it. A trailing comma ends a descriptorless URL.
  static final _srcsetUrl = RegExp(r'[^,\s]\S*');

  static Iterable<int> _srcsetRoots(String value) sync* {
    var cursor = 0;
    while (cursor < value.length) {
      final url = _srcsetUrl.allMatches(value, cursor).firstOrNull;
      if (url == null) return;
      if (value.startsWith('/', url.start) &&
          !value.startsWith('//', url.start)) {
        yield url.start;
      }
      cursor = url.end;
      if (value[cursor - 1] == ',') continue;
      final comma = value.indexOf(',', cursor);
      if (comma < 0) return;
      cursor = comma + 1;
    }
  }

  // Consume whole strings, including closing quotes, so consecutive URLs
  // stay separate. Capture a prefix only for quoted URLs/imports (group 1)
  // and unquoted URLs (group 2), skipping plain strings and comments.
  static final _cssToken = RegExp(
    r'''/\*[\s\S]*?(?:\*/|$)|'''
    r'''(\burl\(\s*|@import\s*)?(?:"(?:[^"\\]|\\[\s\S])*"|'(?:[^'\\]|\\[\s\S])*')|'''
    r'''(\burl\(\s*)(?:[^"'\\()\s]|\\[\s\S])+''',
    caseSensitive: false,
  );

  static Iterable<int> _cssRoots(String css) sync* {
    for (final token in _cssToken.allMatches(css)) {
      final prefix = token[1] ?? token[2];
      if (prefix == null) continue;
      final start = token.start + prefix.length + (token[1] == null ? 0 : 1);
      if (css.startsWith('/', start) && !css.startsWith('//', start)) {
        yield start;
      }
    }
  }

  static bool _allowedType(String? mime) =>
      mime == 'text/html' ||
      mime == 'text/css' ||
      mime == 'text/javascript' ||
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
