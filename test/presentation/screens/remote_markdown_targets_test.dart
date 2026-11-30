// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/screens/remote_markdown_targets.dart';

const _document = '/home/demo/project/README.md';

MarkdownLinkTarget _link(String href, {String documentPath = _document}) =>
    resolveMarkdownLinkTarget(href, documentPath: documentPath);

MarkdownImageSource? _image(String src, {String documentPath = _document}) =>
    resolveMarkdownImageSource(src, documentPath: documentPath);

void main() {
  group('isMarkdownFileName', () {
    for (final name in [
      'README.md',
      'notes.MD',
      'guide.markdown',
      'guide.mdown',
      'guide.mkd',
      'guide.mkdn',
      'CHANGELOG.Markdown',
      'archive.tar.md',
    ]) {
      test('accepts $name', () {
        expect(isMarkdownFileName(name), isTrue);
      });
    }

    for (final name in [
      'notes.txt',
      'README',
      'md',
      'README.md.bak',
      'page.mdx',
      'readme_md',
      '.md',
    ]) {
      test('rejects $name', () {
        expect(isMarkdownFileName(name), isFalse);
      });
    }
  });

  group('resolveMarkdownLinkTarget', () {
    group('paths on the host', () {
      for (final (href, expected) in [
        ('docs/guide.md', '/home/demo/project/docs/guide.md'),
        ('./docs/guide.md', '/home/demo/project/docs/guide.md'),
        ('../other/notes.md', '/home/demo/other/notes.md'),
        ('a/./b/../c.md', '/home/demo/project/a/c.md'),
        ('docs/', '/home/demo/project/docs'),
        ('..', '/home/demo'),
        ('../../../../../../etc/hosts', '/etc/hosts'),
        ('  docs/guide.md  ', '/home/demo/project/docs/guide.md'),
      ]) {
        test('resolves "$href" against the document folder', () {
          expect(_link(href), MarkdownRemotePathTarget(expected));
        });
      }

      test('resolves a relative link in a document at the root', () {
        expect(
          _link('docs/a.md', documentPath: '/README.md'),
          const MarkdownRemotePathTarget('/docs/a.md'),
        );
      });

      test('keeps an absolute path and marks it root relative', () {
        final target = _link('/etc/hosts');
        expect(
          target,
          const MarkdownRemotePathTarget('/etc/hosts', rootRelative: true),
        );
        expect((target as MarkdownRemotePathTarget).rootRelative, isTrue);
      });

      test('normalizes an absolute path', () {
        expect(
          _link('/srv//app/./docs/../README.md'),
          const MarkdownRemotePathTarget(
            '/srv/app/README.md',
            rootRelative: true,
          ),
        );
      });

      test('relative links are not root relative', () {
        expect(
          (_link('docs/guide.md') as MarkdownRemotePathTarget).rootRelative,
          isFalse,
        );
      });

      test('decodes percent escapes in the path', () {
        expect(
          _link('my%20notes/caf%C3%A9.md'),
          const MarkdownRemotePathTarget('/home/demo/project/my notes/café.md'),
        );
      });

      test('keeps a malformed percent escape as written', () {
        expect(
          _link('100%.md'),
          const MarkdownRemotePathTarget('/home/demo/project/100%.md'),
        );
      });

      test('drops the query', () {
        expect(
          _link('docs/guide.md?plain=1'),
          const MarkdownRemotePathTarget('/home/demo/project/docs/guide.md'),
        );
      });

      test('keeps the fragment after a query', () {
        expect(
          _link('docs/guide.md?plain=1#L10'),
          const MarkdownRemotePathTarget(
            '/home/demo/project/docs/guide.md',
            fragment: 'L10',
          ),
        );
      });

      test('decodes the fragment', () {
        expect(
          _link('docs/guide.md#Install%20Steps'),
          const MarkdownRemotePathTarget(
            '/home/demo/project/docs/guide.md',
            fragment: 'Install Steps',
          ),
        );
      });

      test('treats an empty fragment as none', () {
        expect(
          _link('docs/guide.md#'),
          const MarkdownRemotePathTarget('/home/demo/project/docs/guide.md'),
        );
      });

      test('a link to the document itself is still a path', () {
        expect(
          _link('README.md#usage'),
          const MarkdownRemotePathTarget(_document, fragment: 'usage'),
        );
      });
    });

    group('anchors', () {
      test('a bare fragment names a heading in the same document', () {
        expect(_link('#usage'), const MarkdownAnchorTarget('usage'));
      });

      test('decodes the fragment', () {
        expect(_link('#caf%C3%A9'), const MarkdownAnchorTarget('café'));
      });

      test('keeps an undecodable fragment as written', () {
        expect(_link('#50%-off'), const MarkdownAnchorTarget('50%-off'));
      });

      test('a query with a fragment and no path is an anchor', () {
        expect(_link('?tab=1#usage'), const MarkdownAnchorTarget('usage'));
      });

      test('trims whitespace before reading the fragment', () {
        expect(_link('  #usage '), const MarkdownAnchorTarget('usage'));
      });
    });

    group('external links', () {
      for (final href in [
        'https://example.com/a?b=1#c',
        'http://example.com',
        'mailto:demo@example.com',
        'tel:+15551234567',
      ]) {
        test('opens $href outside the app', () {
          expect(_link(href), MarkdownExternalTarget(Uri.parse(href)));
        });
      }

      test('reads the scheme case-insensitively', () {
        expect(
          _link('HTTPS://Example.com/Docs'),
          MarkdownExternalTarget(Uri.parse('HTTPS://Example.com/Docs')),
        );
      });

      test('a protocol-relative link opens over https', () {
        expect(
          _link('//cdn.example.com/guide'),
          MarkdownExternalTarget(Uri.parse('https://cdn.example.com/guide')),
        );
      });
    });

    group('unsupported links', () {
      for (final href in [
        'javascript:alert(1)',
        'file:///etc/passwd',
        'ftp://example.com/file',
        'data:text/html,hi',
        'vscode://file/x',
      ]) {
        test('refuses $href', () {
          expect(_link(href), MarkdownUnsupportedTarget(href));
        });
      }

      for (final href in ['', '   ', '?only=query']) {
        test('refuses "$href", which has no target', () {
          expect(_link(href), MarkdownUnsupportedTarget(href));
        });
      }
    });

    test('a lone # is an anchor with no name, the top of the document', () {
      expect(_link('#'), const MarkdownAnchorTarget(''));
    });

    test('targets compare by value', () {
      expect(
        const MarkdownRemotePathTarget('/a', fragment: 'b'),
        isNot(const MarkdownRemotePathTarget('/a')),
      );
      expect(
        const MarkdownRemotePathTarget('/a'),
        isNot(const MarkdownRemotePathTarget('/a', rootRelative: true)),
      );
      expect(
        const MarkdownRemotePathTarget('/a', fragment: 'b').hashCode,
        const MarkdownRemotePathTarget('/a', fragment: 'b').hashCode,
      );
      expect(
        const MarkdownAnchorTarget('x'),
        isNot(const MarkdownUnsupportedTarget('x')),
      );
    });
  });

  group('resolveMarkdownRemotePath', () {
    for (final (input, expected) in [
      ('docs/a.png', '/home/demo/project/docs/a.png'),
      ('/abs/a.png', '/abs/a.png'),
      ('../../../../..', '/'),
      ('.', '/home/demo/project'),
    ]) {
      test('resolves $input', () {
        expect(
          resolveMarkdownRemotePath(input, documentPath: _document),
          expected,
        );
      });
    }

    for (final (document, input, expected) in [
      ('C:/Users/demo/README.md', 'guide.md', 'C:/Users/demo/guide.md'),
      ('C:/Users/demo/README.md', '../../../x.md', 'C:/x.md'),
      ('/C:/README.md', '../guide.md', '/C:/guide.md'),
      ('/C:/README.md', 'docs/a.png', '/C:/docs/a.png'),
    ]) {
      test('resolves $input from the Windows drive path $document', () {
        expect(
          resolveMarkdownRemotePath(input, documentPath: document),
          expected,
        );
      });
    }

    test('keeps spaces and backslashes in a rooted file name', () {
      expect(
        resolveMarkdownRemotePath(
          '/docs/two  spaces.md',
          documentPath: _document,
        ),
        '/docs/two  spaces.md',
      );
      expect(
        resolveMarkdownRemotePath(
          r'/docs/back\slash.md',
          documentPath: _document,
        ),
        r'/docs/back\slash.md',
      );
      expect(
        resolveMarkdownRemotePath('/docs/../a.md', documentPath: _document),
        '/a.md',
      );
    });

    test('resolves links and images from a Windows drive path', () {
      const document = 'C:/Users/demo/README.md';
      expect(
        resolveMarkdownLinkTarget(
          'docs/guide.md#setup',
          documentPath: document,
        ),
        const MarkdownRemotePathTarget(
          'C:/Users/demo/docs/guide.md',
          fragment: 'setup',
        ),
      );
      expect(
        resolveMarkdownImageSource('../shot.png', documentPath: document),
        const MarkdownRemoteImageSource('C:/Users/shot.png'),
      );
    });
  });

  group('resolveMarkdownImageSource', () {
    test('reads a relative image from the host', () {
      final source = _image('docs/logo.png');
      expect(
        source,
        const MarkdownRemoteImageSource('/home/demo/project/docs/logo.png'),
      );
      expect((source! as MarkdownRemoteImageSource).rootRelativeFrom, isNull);
      expect(source.cacheKey, 'sftp:/home/demo/project/docs/logo.png');
    });

    test('resolves ../ against the document folder', () {
      expect(
        _image('../shared/banner.svg'),
        const MarkdownRemoteImageSource('/home/demo/shared/banner.svg'),
      );
    });

    test('remembers the document for a /-rooted image', () {
      final source = _image('/assets/logo.png');
      expect(
        source,
        const MarkdownRemoteImageSource(
          '/assets/logo.png',
          rootRelativeFrom: _document,
        ),
      );
      expect(
        source!.cacheKey,
        'sftp:/assets/logo.png@/home/demo/project',
        reason: 'the same rooted src in another repository is another image',
      );
      expect(
        _image(
          '/assets/logo.png',
          documentPath: '/srv/other/README.md',
        )!.cacheKey,
        isNot(source.cacheKey),
      );
    });

    test('drops the query and fragment', () {
      for (final src in [
        'docs/logo.png?raw=true',
        'docs/logo.png#gh-dark-mode-only',
        'docs/logo.png?raw=true#x',
      ]) {
        expect(
          _image(src),
          const MarkdownRemoteImageSource('/home/demo/project/docs/logo.png'),
          reason: src,
        );
      }
    });

    test('decodes percent escapes', () {
      expect(
        _image('docs/my%20logo.png'),
        const MarkdownRemoteImageSource('/home/demo/project/docs/my logo.png'),
      );
    });

    test('fetches http and https images from the web', () {
      for (final src in [
        'https://img.shields.io/badge/build-passing-green.svg',
        'http://example.com/a.png',
      ]) {
        final source = _image(src);
        expect(source, MarkdownWebImageSource(Uri.parse(src)));
        expect(source!.cacheKey, 'web:$src');
      }
    });

    test('a protocol-relative image loads over https', () {
      expect(
        _image('//cdn.example.com/a.png'),
        MarkdownWebImageSource(Uri.parse('https://cdn.example.com/a.png')),
      );
    });

    test('reads a data URI', () {
      final bytes = [1, 2, 3, 250];
      final src = 'data:image/png;base64,${base64Encode(bytes)}';
      final source = _image(src);
      expect(source, isA<MarkdownDataImageSource>());
      final uri = (source! as MarkdownDataImageSource).uri;
      expect(uri.data!.mimeType, 'image/png');
      expect(uri.data!.contentAsBytes(), bytes);
      expect(source, MarkdownDataImageSource(Uri.parse(src)));
      expect(source.cacheKey, startsWith('data:'));
    });

    for (final src in [
      '',
      '   ',
      '?size=2',
      '#frag',
      'ftp://example.com/a.png',
      'file:///etc/a.png',
      'javascript:alert(1)',
    ]) {
      test('returns null for "$src"', () {
        expect(_image(src), isNull);
      });
    }
  });
}
