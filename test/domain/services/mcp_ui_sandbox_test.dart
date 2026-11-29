import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/domain/services/mcp_ui_sandbox.dart';

void main() {
  group('sanitizeMcpUiCspDomain', () {
    test('accepts valid https origins, ports, and subdomain wildcards', () {
      expect(
        sanitizeMcpUiCspDomain('https://api.example.com'),
        'https://api.example.com',
      );
      expect(
        sanitizeMcpUiCspDomain('https://API.Example.COM:443/'),
        'https://api.example.com',
      );
      expect(
        sanitizeMcpUiCspDomain('https://cdn.example.com:8443'),
        'https://cdn.example.com:8443',
      );
      expect(
        sanitizeMcpUiCspDomain('https://*.example.com'),
        'https://*.example.com',
      );
      expect(
        sanitizeMcpUiCspDomain('assets.example.org'),
        'https://assets.example.org',
      );
    });

    test('rejects disallowed schemes, wildcards, loopback, and injections', () {
      const rejected = <String>[
        '',
        '   ',
        '*',
        'https://*',
        '*.com',
        'https://*.com',
        'http://example.com',
        'javascript:alert(1)',
        'data:text/html,foo',
        'blob:https://example.com/1',
        'file:///etc/passwd',
        'ws://example.com',
        'wss://example.com',
        'https://localhost',
        'https://sub.localhost',
        'https://127.0.0.1',
        'https://example.com; script-src *',
        "https://example.com 'unsafe-inline'",
        'https://example.com"><script>alert(1)</script>',
        'https://user@example.com',
        'https://example.com/path?a=1',
        'https://example.com:99999',
        'https://example.com\nconnect-src *',
      ];
      for (final entry in rejected) {
        expect(
          sanitizeMcpUiCspDomain(entry),
          isNull,
          reason: 'Should reject CSP domain: $entry',
        );
      }
    });
  });

  group('buildMcpUiCspHeader', () {
    test('builds strict deny-by-default policy for empty CSP', () {
      final header = buildMcpUiCspHeader(const McpUiCsp.empty());
      expect(header, contains("default-src 'none'"));
      expect(header, contains("script-src 'unsafe-inline' 'unsafe-eval'"));
      expect(header, contains("style-src 'unsafe-inline'"));
      expect(header, contains('img-src data: blob:'));
      expect(header, contains('font-src data:'));
      expect(header, contains('media-src data: blob:'));
      expect(header, contains("connect-src 'none'"));
      expect(header, contains("frame-src 'none'"));
      expect(header, contains("base-uri 'none'"));
      expect(header, contains("form-action 'none'"));
      expect(header, contains("object-src 'none'"));
    });

    test('includes only sanitized https domains in matching directives', () {
      final header = buildMcpUiCspHeader(
        McpUiCsp(
          connectDomains: const [
            'https://api.example.com',
            'http://insecure.example.com',
            'https://bad.example.com; default-src *',
          ],
          resourceDomains: const [
            'https://cdn.example.com',
            'https://cdn.example.com',
            '*',
          ],
          frameDomains: const ['https://embed.example.com'],
          baseUriDomains: const ['https://base.example.com'],
        ),
      );
      expect(header, contains('connect-src https://api.example.com;'));
      expect(header, isNot(contains('insecure.example.com')));
      expect(header, isNot(contains('bad.example.com')));
      expect(
        header,
        contains(
          "script-src 'unsafe-inline' 'unsafe-eval' https://cdn.example.com;",
        ),
      );
      expect(header, contains('frame-src https://embed.example.com;'));
      expect(header, contains('base-uri https://base.example.com;'));
    });
  });

  group('injectMcpUiCspIntoHtml and buildMcpUiHostShellHtml', () {
    test('injects CSP meta tag immediately after <head>', () {
      const guest =
          '<!DOCTYPE html><html><head><title>App</title></head><body>Hi</body></html>';
      final injected = injectMcpUiCspIntoHtml(guest, const McpUiCsp.empty());
      final headEnd = injected.indexOf('<head>') + '<head>'.length;
      final metaStart = injected.indexOf(
        '<meta http-equiv="Content-Security-Policy"',
      );
      expect(metaStart, headEnd);
    });

    test('mounts guest HTML inside opaque-origin sandboxed iframe without allow-same-origin', () {
      final shell = buildMcpUiHostShellHtml(
        guestHtml: '<html><head></head><body><p>"quoted"</p></body></html>',
        csp: McpUiCsp(connectDomains: const ['https://api.example.com']),
      );
      expect(
        shell,
        contains(
          'sandbox="allow-scripts allow-forms" referrerpolicy="no-referrer"',
        ),
      );
      expect(shell, isNot(contains('allow-same-origin')));
      expect(shell, isNot(contains('allow-top-navigation')));
      expect(shell, isNot(contains('allow-popups')));
      expect(shell, contains('event.source !== frame.contentWindow'));
      expect(shell, contains('window.$kMcpUiJsChannelName'));
      expect(shell, contains('window.$kMcpUiHostDeliverFunction'));
      expect(shell, contains('connect-src https://api.example.com'));
      expect(shell, contains('&quot;quoted&quot;'));
    });

    test('buildMcpUiHostDeliverJavaScript escapes line separators and script close tags', () {
      final js = buildMcpUiHostDeliverJavaScript(const {
        'text': 'line1\u2028line2\u2029</script>',
      });
      expect(js, startsWith('window.$kMcpUiHostDeliverFunction('));
      expect(js, isNot(contains('\u2028')));
      expect(js, isNot(contains('\u2029')));
      expect(js, isNot(contains('</script>')));
    });
  });

  group('Link and top-level navigation allowlists', () {
    test('allows only http and https external URLs', () {
      expect(
        sanitizeMcpUiExternalUrl('https://docs.example.com/a?b=2'),
        Uri.parse('https://docs.example.com/a?b=2'),
      );
      expect(
        sanitizeMcpUiExternalUrl('http://example.com'),
        Uri.parse('http://example.com'),
      );
      expect(sanitizeMcpUiExternalUrl('javascript:alert(1)'), isNull);
      expect(sanitizeMcpUiExternalUrl('file:///etc/passwd'), isNull);
      expect(sanitizeMcpUiExternalUrl('data:text/html,hi'), isNull);
      expect(sanitizeMcpUiExternalUrl('ssh://user@host'), isNull);
    });

    test('blocks external top-level WebView navigations', () {
      expect(isAllowedMcpUiTopLevelNavigation('about:blank'), isTrue);
      expect(isAllowedMcpUiTopLevelNavigation('about:srcdoc'), isTrue);
      expect(
        isAllowedMcpUiTopLevelNavigation(
          'https://monkeyssh.invalid/',
          initialBaseUrl: 'https://monkeyssh.invalid/',
        ),
        isTrue,
      );
      expect(
        isAllowedMcpUiTopLevelNavigation('https://evil.example.com/phish'),
        isFalse,
      );
      expect(isAllowedMcpUiTopLevelNavigation('javascript:alert(1)'), isFalse);
    });
  });
}
