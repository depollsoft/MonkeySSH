import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/sftp/sftp_packet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/sftp_html_preview_server.dart';

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/slow_sftp_server.dart';

class _StalledSftp extends InMemorySftpClient {
  final resume = Completer<void>();
  final waitingAtOpen = Completer<void>();
  bool stallAtOpen = false;
  int stats = 0;
  int opens = 0;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    stats++;
    if (!stallAtOpen) await resume.future;
    return super.stat(path, followLink: followLink);
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    opens++;
    if (stallAtOpen && !waitingAtOpen.isCompleted) {
      waitingAtOpen.complete();
      await resume.future;
    }
    return super.open(path, mode: mode);
  }
}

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
    String? destination,
  }) async {
    final request = await client.openUrl(method, uri);
    if (from != null) request.headers.set('Referer', from.toString());
    if (host != null) request.headers.host = host;
    if (destination != null) {
      request.headers
        ..set('Origin', 'null')
        ..set('Sec-Fetch-Dest', destination);
    }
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

  test('srcset and inline CSS work without a referrer', () async {
    const source = '''
<meta name="referrer" content="no-referrer">
<style>
  /* url(/untouched) */
  .cover { background: url( '/logo.png?cover' ) }
  .label::before { content: "url(/untouched)" }
</style>
<picture>
  <source srcset="data:image/png;base64,/abc 1x,/logo.png?large 2x">
  <img srcset="/logo.png 1x, /logo.png?retina 2x, //example.org/x 3x"
       referrerpolicy="no-referrer" style="background:URL(/logo.png?inline)">
</picture>
<script>const unchanged = 'url(/untouched)'</script>
''';
    final preview = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 4096,
      draft: source,
    );
    addTearDown(preview.close);
    final image = preview.entry.resolve('logo.png');
    final html = await fetch(preview.entry);
    expect(utf8.decode(html.bytes), source.replaceAll('/logo.png', image.path));
    expect((await fetch(image)).bytes, [0, 1, 255]);
    expect((await fetch(image.resolve('/logo.png'))).status, 403);
  });

  test('consecutive quoted URLs and imports each receive a token', () async {
    const css = '''
@import "/one.css"; @import '/two.css';
a{background:url("/one.png")} b{background:url("/two.png")}
c{background:url('/three.png'),url('/four.png'),url(/five.png)}
''';
    final preview = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 1024,
    );
    addTearDown(preview.close);
    sftp.writeFile('$root/styles/base.css', utf8.encode(css));
    final response = await fetch(preview.entry.resolve('styles/base.css'));
    expect(
      utf8.decode(response.bytes),
      css.replaceAll('/', '/${preview.entry.pathSegments.first}/'),
    );
  });

  test(
    'timed-out SFTP work stays counted across closing and reopening',
    () async {
      final stalled = _StalledSftp()..writeFile(page, utf8.encode('ready'));
      addTearDown(() {
        if (!stalled.resume.isCompleted) stalled.resume.complete();
      });
      Future<SftpHtmlPreviewServer> start() => SftpHtmlPreviewServer.start(
        sftp: stalled,
        remotePath: page,
        maxBytes: 100,
        requestTimeout: const Duration(milliseconds: 50),
      );
      final first = await start();
      try {
        final responses = await Future.wait(
          List.generate(8, (_) => fetch(first.entry)),
        );
        expect(responses.map((r) => r.status), everyElement(504));
        expect((await fetch(first.entry)).status, 503);
      } finally {
        await first.close();
      }
      final second = await start();
      addTearDown(second.close);
      expect((await fetch(second.entry)).status, 503);
      expect(stalled.stats, 8);
      stalled.resume.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        stalled.opens,
        0,
        reason: 'Expired stat calls must not start reads.',
      );
      expect((await fetch(second.entry)).status, 200);
      expect(stalled.opens, 1);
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

  test('permits inline and local scripts without opening network or storage access', () async {
    final html = await fetch(entry);
    final policy = html.headers.value('content-security-policy');
    expect(policy, contains('sandbox allow-scripts;'));
    expect(policy, contains("script-src ${entry.origin} 'unsafe-inline';"));
    expect(policy, contains("connect-src 'none'"));
    expect(policy, isNot(contains('allow-same-origin')));
    for (final name in ['app.js', 'module.mjs']) {
      final script = entry.resolve(name);
      sftp.writeFile('$root/$name', utf8.encode('document.title = "Loaded"'));
      final loaded = await fetch(script, destination: 'script');
      expect(loaded.status, 200);
      expect(loaded.headers.contentType?.mimeType, 'text/javascript');
      expect(loaded.headers.value('Access-Control-Allow-Origin'), 'null');
      final xhr = await fetch(script, destination: 'empty');
      expect(xhr.headers.value('Access-Control-Allow-Origin'), isNull);
    }
    expect(
      (await fetch(
        entry,
        destination: 'script',
      )).headers.value('Access-Control-Allow-Origin'),
      isNull,
    );
  });

  test('saved files preserve declared encodings and only rooted HTML attributes change', () async {
    const source =
        '<meta charset=windows-1252>café\r\n<img src="/logo.png"><a href="//example.org/">é</a>';
    sftp
      ..writeFile(page, latin1.encode(source))
      ..writeFile(
        '$root/styles/base.css',
        latin1.encode('@charset "windows-1252"; /* café */'),
      );
    final saved = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 1024,
    );
    addTearDown(saved.close);
    final html = await fetch(saved.entry);
    expect(html.headers.contentType?.charset, isNull);
    expect(
      latin1.decode(html.bytes),
      source.replaceFirst('/logo.png', saved.entry.resolve('logo.png').path),
    );
    final css = await fetch(saved.entry.resolve('styles/base.css'));
    expect(css.headers.contentType?.charset, isNull);
    expect(latin1.decode(css.bytes), contains('café'));
  });

  test(
    'nested draft resolves parent assets and does not escape the original site',
    () async {
      final preview = await SftpHtmlPreviewServer.start(
        sftp: sftp,
        siteRoot: root,
        remotePath: '$root/docs/index.html',
        maxBytes: 100,
        draft: '<img src="/logo.png">',
      );
      addTearDown(preview.close);
      expect(preview.entry.pathSegments.skip(1), ['docs', 'index.html']);
      final draft = await fetch(preview.entry);
      expect(draft.headers.contentType?.charset, 'utf-8');
      final image = preview.entry.resolve('../logo.png');
      expect(utf8.decode(draft.bytes), contains(image.path));
      expect((await fetch(image)).bytes, [0, 1, 255]);
      expect(
        (await fetch(preview.entry.resolve('../../secret.html'))).status,
        403,
      );
      await expectLater(
        SftpHtmlPreviewServer.start(
          sftp: sftp,
          siteRoot: root,
          remotePath: '/home/demo/another/index.html',
          maxBytes: 100,
        ),
        throwsArgumentError,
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

  test(
    'serves an 18 MB single-file gallery intact with the same sandbox',
    () async {
      final gallery = Uint8List(18197054);
      final start = ascii.encode(
        '<style>body{background:url(data:image/png;base64,',
      );
      final end = ascii.encode(
        ')}</style><button onclick="next()">Next</button>',
      );
      gallery
        ..setAll(0, start)
        ..fillRange(start.length, gallery.length - end.length, 65)
        ..setAll(gallery.length - end.length, end);
      sftp.files[page] = gallery;
      final preview = await SftpHtmlPreviewServer.start(
        sftp: sftp,
        remotePath: page,
        maxBytes: 10 * 1024 * 1024,
        maxDocumentBytes: 32 * 1024 * 1024,
      );
      addTearDown(preview.close);
      final response = await (await client.getUrl(preview.entry)).close();
      expect(response.statusCode, 200);
      expect(response.contentLength, gallery.length);
      expect(response.headers.contentType?.mimeType, 'text/html');
      expect(response.headers.contentType?.charset, isNull);
      final policy = response.headers.value('content-security-policy');
      expect(policy, contains('sandbox allow-scripts;'));
      expect(policy, contains("connect-src 'none'"));
      expect(policy, isNot(contains('allow-same-origin')));
      expect(await sha256.bind(response).single, sha256.convert(gallery));
    },
  );

  test('only one large document per SFTP client can be pending', () async {
    final stalled = _StalledSftp()
      ..stallAtOpen = true
      ..writeFile(page, Uint8List(150))
      ..writeFile('$root/logo.png', [1, 2]);
    Future<SftpHtmlPreviewServer> start() => SftpHtmlPreviewServer.start(
      sftp: stalled,
      remotePath: page,
      maxBytes: 100,
      maxDocumentBytes: 200,
    );
    final first = await start();
    addTearDown(first.close);
    final second = await start();
    addTearDown(second.close);
    final pending = fetch(first.entry);
    await stalled.waitingAtOpen.future;
    try {
      expect((await fetch(second.entry)).status, 503);
      expect(stalled.opens, 1);
      expect((await fetch(second.entry.resolve('logo.png'))).bytes, [1, 2]);
    } finally {
      stalled.resume.complete();
    }
    expect((await pending).status, 200);
    expect((await fetch(second.entry)).status, 200);
  });

  test('the larger budget is only for the selected saved HTML file', () async {
    final preview = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 100,
      maxDocumentBytes: 200,
    );
    addTearDown(preview.close);
    final atLimit = Uint8List(200);
    final closed = <String>[];
    sftp
      ..afterClose = closed.add
      ..writeFile(page, atLimit);
    expect((await fetch(preview.entry)).bytes, atLimit);
    expect((await fetch(preview.entry, method: 'HEAD')).bytes, isEmpty);
    closed.clear();
    for (final name in ['nested.htm', 'image.png', 'app.js', 'style.css']) {
      sftp.writeFile('$root/$name', atLimit);
      expect((await fetch(preview.entry.resolve(name))).status, 413);
    }
    final draft = await SftpHtmlPreviewServer.start(
      sftp: sftp,
      remotePath: page,
      maxBytes: 100,
      maxDocumentBytes: 200,
      draft: 'x' * 101,
    );
    addTearDown(draft.close);
    expect((await fetch(draft.entry)).status, 413);
    sftp.writeFile(page, Uint8List(201));
    expect((await fetch(preview.entry)).status, 413);
    expect(closed, isEmpty);

    sftp.omitMetadata = true;
    final tooLarge = await fetch(preview.entry);
    expect(tooLarge.status, 413);
    expect(tooLarge.headers.contentType?.mimeType, 'text/plain');
    expect(closed, [page]);
    sftp.writeFile(page, atLimit);
    expect((await fetch(preview.entry)).bytes, atLimit);
    expect(closed, [page, page]);
  });

  test('a small asset takes one data read and one end check', () async {
    final link = SlowSftpServer(
      DistantSftpClient(sftp),
      bytesPerSecond: 1000000,
    );
    addTearDown(() => link.client.close().ignore());
    var reads = 0;
    link.forgets = (type) {
      if (type == SftpReadPacket.packetType) reads++;
      return false;
    };
    final preview = await SftpHtmlPreviewServer.start(
      sftp: link.client,
      remotePath: page,
      maxBytes: 8 * 1024 * 1024,
    );
    addTearDown(preview.close);

    final logo = await fetch(preview.entry.resolve('logo.png'));
    expect(logo.status, 200);
    expect(logo.bytes, [0, 1, 255]);
    expect(reads, 2);
  });

  for (final size in [1, 100, 101]) {
    test('a file reported as 3 bytes changes to size $size', () async {
      final changing = _StalledSftp()
        ..stallAtOpen = true
        ..writeFile(page, [1, 2, 3]);
      final preview = await SftpHtmlPreviewServer.start(
        sftp: changing,
        remotePath: page,
        maxBytes: 100,
      );
      addTearDown(preview.close);
      final pending = fetch(preview.entry);
      await changing.waitingAtOpen.future;
      final actual = List.generate(size, (i) => 65 + i % 26);
      changing.writeFile(page, actual);
      changing.resume.complete();

      final result = await pending;
      if (size > 100) {
        expect(result.status, 413);
      } else {
        expect(result.status, 200);
        expect(result.bytes, actual);
      }
    });
  }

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
