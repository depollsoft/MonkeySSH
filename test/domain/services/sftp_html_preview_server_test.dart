import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/sftp_html_preview_server.dart';

import '../../helpers/in_memory_sftp.dart';

void main() {
  const root = '/home/demo/site';
  const page = '$root/start #1.HTM';
  late InMemorySftpClient sftp;
  late SftpHtmlPreviewServer server;
  late HttpClient client;
  late Uri entry;

  setUp(() async {
    sftp = InMemorySftpClient()
      ..directories.addAll([root, '$root/docs', '$root/styles'])
      ..writeFile(page, utf8.encode('<a href="docs/">Read</a>'))
      ..writeFile('$root/docs/index.html', utf8.encode('<h1>Guide</h1>'))
      ..writeFile(
        '$root/styles/base.css',
        utf8.encode('body{background:url(../logo.png)}'),
      )
      ..writeFile('$root/logo.png', [0, 1, 255]);
    server = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 100,
    );
    entry = server.entry;
    client = HttpClient()..findProxy = (_) => 'DIRECT';
  });

  tearDown(() async {
    client.close(force: true);
    await server.close();
  });

  Future<({int status, HttpHeaders headers, List<int> bytes})> fetch(
    Uri uri, {
    String method = 'GET',
    Uri? from,
    String? host,
  }) async {
    final request = await client.openUrl(method, uri);
    if (from != null) request.headers.set('Referer', from.toString());
    if (host != null) request.headers.host = host;
    final response = await request.close();
    final bytes = await response.expand((chunk) => chunk).toList();
    return (
      status: response.statusCode,
      headers: response.headers,
      bytes: bytes,
    );
  }

  test(
    'serves the selected page and nested links with real web URLs',
    () async {
      expect(entry.host, '127.0.0.1');
      expect(entry.path, endsWith('/start%20%231.HTM'));
      expect(entry.path, isNot(contains(root)));
      final html = await fetch(entry);
      expect(html.status, 200);
      expect(html.headers.contentType?.mimeType, 'text/html');
      expect(html.headers.value('cache-control'), 'no-store');
      expect(
        html.headers.value('content-security-policy'),
        contains("default-src 'none'"),
      );
      expect(utf8.decode(html.bytes), contains('docs/'));

      for (final link in ['docs', 'docs/', 'docs/index.html?v=2#top']) {
        final doc = await fetch(entry.resolve(link));
        expect(utf8.decode(doc.bytes), '<h1>Guide</h1>', reason: link);
      }
      final nested = entry.resolve('docs/index.html');
      final cssUri = nested.resolve('../styles/base.css?theme=dark');
      final css = await fetch(cssUri);
      expect(css.headers.contentType?.mimeType, 'text/css');
      final image = await fetch(cssUri.resolve('../logo.png'));
      expect(image.headers.contentType?.mimeType, 'image/png');
      expect(image.bytes, [0, 1, 255]);
    },
  );

  test(
    'a root-relative request needs a referring document from the preview',
    () async {
      final logo = entry.resolve('/logo.png');
      expect((await fetch(logo)).status, 403);
      expect((await fetch(logo, from: entry.replace(port: 1))).status, 403);
      expect((await fetch(logo, from: entry)).bytes, [0, 1, 255]);
    },
  );

  test(
    'keeps Windows drive paths and literal percent escapes intact',
    () async {
      const folder = '/C:/sites/demo';
      sftp.writeFile('$folder/100%20.svg', [1, 2]);
      final windows = await SftpHtmlPreviewServer.start(
        sftp: sftp,
        remotePath: '$folder/index.html',
        maxBytes: 100,
      );
      addTearDown(windows.close);
      final image = windows.entry.resolve('100%2520.svg');
      expect(windows.remotePath(image), '$folder/100%20.svg');
      expect((await fetch(image)).bytes, [1, 2]);
      expect(windows.remotePath(windows.entry.resolve('%FF.html')), isNull);
      expect(
        windows.remotePath(windows.entry.resolve('..%5Coutside.html')),
        isNull,
      );
    },
  );

  test('editor serves unsaved text only at the entry URL', () async {
    final draft = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: '$root/new.html',
      maxBytes: 100,
      draft: '<p>Unsaved ✓</p>',
    );
    addTearDown(draft.close);
    final html = await fetch(draft.entry.resolve('?x=3'));
    expect(utf8.decode(html.bytes), '<p>Unsaved ✓</p>');
    expect((await fetch(draft.entry.resolve('logo.png'))).bytes, [0, 1, 255]);
    expect(sftp.writes, isEmpty);
    expect((await fetch(draft.entry.replace(port: entry.port))).status, 403);
  });

  test(
    'does not expose other folders, links, hidden files or non-web content',
    () async {
      sftp
        ..writeFile('/home/demo/secret.html', [1])
        ..writeFile('$root/.private.html', [2])
        ..writeFile('$root/key.pem', [3])
        ..links['$root/link.html'] = '/home/demo/secret.html'
        ..links['$root/sub'] = '/home/demo';
      final opened = <String>[];
      sftp.afterClose = opened.add;
      for (final url in [
        '../secret.html',
        '%2e%2e/secret.html',
        '..%2Fsecret.html',
        '..%5Csecret.html',
        'C%3A/secret.html',
        'logo.png%00.html',
        '.private.html',
        'key.pem',
        'link.html',
        'sub/secret.html',
        'missing.html',
      ]) {
        final result = await fetch(entry.resolve(url));
        expect(result.status, anyOf(403, 404), reason: url);
        expect(
          utf8.decode(result.bytes),
          isNot(contains('/home')),
          reason: url,
        );
      }
      expect((await fetch(entry, host: 'other.example')).status, 403);
      expect((await fetch(entry, method: 'POST')).status, 405);
      expect(opened, isEmpty);
    },
  );

  test('enforces size before and after reading and closes handles', () async {
    final closed = <String>[];
    sftp
      ..afterClose = closed.add
      ..writeFile(page, List.filled(101, 9));
    expect((await fetch(entry)).status, 413);
    expect(closed, isEmpty);
    sftp.omitMetadata = true;
    expect((await fetch(entry)).status, 413);
    expect(closed, [page]);
    sftp.writeFile(page, utf8.encode('reloaded'));
    expect(utf8.decode((await fetch(entry)).bytes), 'reloaded');
    expect(closed, [page, page]);
    expect((await fetch(entry, method: 'HEAD')).bytes, isEmpty);
  });
}
