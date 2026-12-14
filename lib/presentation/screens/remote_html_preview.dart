import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../domain/services/settings_service.dart';
import '../../domain/services/sftp_html_preview_server.dart';
import '../../domain/services/socks_browser_proxy_service.dart';
import '../widgets/adaptive_button_row.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/system_vertical_bar.dart';
import 'sftp_browser_logic.dart';

/// A remote HTML document, either full screen or inside the source editor.
class RemoteHtmlPreview extends ConsumerStatefulWidget {
  /// Opens a saved page with browser controls and access to its source.
  const RemoteHtmlPreview({
    required this.sftp,
    required this.remotePath,
    required this.edit,
    this.fragment,
    super.key,
  }) : draft = null,
       siteRoot = null;

  /// Previews unsaved HTML without opening another editor.
  const RemoteHtmlPreview.editor({
    required this.sftp,
    required this.remotePath,
    required this.draft,
    this.siteRoot,
    this.fragment,
    super.key,
  }) : edit = null;

  /// The browser's existing SFTP channel.
  final SftpClient sftp;

  /// Entry document on the host.
  final String remotePath;

  /// Folder where the preview began, when editing a linked document.
  final String? siteRoot;

  /// Initial anchor for a link from Markdown.
  final String? fragment;

  /// Source text in editor mode.
  final String? draft;

  /// Opens the current document in the editor and reports whether it saved.
  final Future<bool> Function(String remotePath)? edit;

  @override
  ConsumerState<RemoteHtmlPreview> createState() => _RemoteHtmlPreviewState();
}

class _RemoteHtmlPreviewState extends ConsumerState<RemoteHtmlPreview> {
  SftpHtmlPreviewServer? _server;
  WebViewController? _controller;
  SocksBrowserProxyService? _directBrowser;
  String? _error;
  late String _path = widget.remotePath;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _loading = true;
  bool _editing = false;
  bool _confirmingLink = false;
  bool _offerDismissed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final proxy = ref.read(socksBrowserProxyServiceProvider);
      await proxy.clearBeforeDirectBrowsing();
      if (!mounted) {
        proxy.endDirectBrowsing();
        return;
      }
      _directBrowser = proxy;
      final server = await SftpHtmlPreviewServer.start(
        sftp: widget.sftp,
        remotePath: widget.remotePath,
        maxBytes: maxSftpPreviewBytes,
        maxDocumentBytes: maxSftpHtmlPreviewBytes,
        draft: widget.draft,
        siteRoot: widget.siteRoot,
      );
      if (!mounted) {
        await server.close();
        return;
      }
      _server = server;
      final controller = WebViewController();
      // The server's sandbox permits inline and local scripts only.
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (request.url == 'about:blank' && _controller == null) {
              return NavigationDecision.navigate;
            }
            final uri = Uri.tryParse(request.url);
            if (!mounted || controller != _controller || uri == null) {
              return NavigationDecision.prevent;
            }
            if (server.owns(uri)) return NavigationDecision.navigate;
            if (request.isMainFrame &&
                (uri.scheme == 'https' || uri.scheme == 'http') &&
                uri.host.isNotEmpty &&
                uri.userInfo.isEmpty &&
                !request.url.contains(server.entry.pathSegments.first)) {
              unawaited(_confirmExternalLink(uri));
            }
            return NavigationDecision.prevent;
          },
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
            });
          },
          onUrlChange: (change) => unawaited(_updateHistory(change.url)),
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() => _loading = false);
            unawaited(_updateHistory(url));
          },
          onWebResourceError: (error) {
            if (mounted && error.isForMainFrame == true) {
              setState(() => _error = 'Could not load this page.');
            }
          },
        ),
      );
      if (!mounted) return;
      setState(() => _controller = controller);
      await controller.loadRequest(
        server.entry.replace(fragment: widget.fragment),
      );
    } on SocksBrowserProxyException {
      if (mounted) {
        setState(() => _error = 'Close the SOCKS browser and try again.');
      }
    } on Object {
      _stop();
      if (mounted) {
        setState(() => _error = 'Could not start the embedded browser.');
      }
    }
  }

  // Script redirects and tapped links reach the same delegate. Show the
  // full destination and require a user action before leaving the preview.
  Future<void> _confirmExternalLink(Uri uri) async {
    if (_confirmingLink || ModalRoute.of(context)?.isCurrent != true) return;
    _confirmingLink = true;
    try {
      final open = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Open in browser?'),
          content: SingleChildScrollView(child: SelectableText(uri.toString())),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Open'),
            ),
          ],
        ),
      );
      if (!mounted || open != true) return;
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } on Exception {
      // Some devices have no browser registered for this URL.
    } finally {
      _confirmingLink = false;
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open this link.')),
      );
    }
  }

  Future<void> _updateHistory(String? url) async {
    final controller = _controller;
    if (controller == null || url == null) return;
    final uri = Uri.tryParse(url);
    final target = uri == null ? null : _server?.remotePath(uri);
    final back = await controller.canGoBack();
    final forward = await controller.canGoForward();
    if (mounted && controller == _controller) {
      setState(() {
        if (target != null) _path = target;
        _canGoBack = back;
        _canGoForward = forward;
      });
    }
  }

  void _stop() {
    unawaited(_server?.close());
    _server = null;
    final proxy = _directBrowser;
    final controller = _controller;
    _directBrowser = null;
    _controller = null;
    if (proxy == null) return;
    // Android can keep a WebView alive after disposal. Blank it before a
    // SOCKS browser can take over the process-wide proxy.
    if (controller == null) {
      proxy.endDirectBrowsing();
    } else {
      controller
          .loadRequest(Uri.parse('about:blank'))
          .whenComplete(proxy.endDirectBrowsing)
          .ignore();
    }
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _refresh() {
    setState(() {
      _error = null;
      _loading = true;
    });
    if (_controller == null) {
      unawaited(_start());
    } else {
      unawaited(_controller!.reload());
    }
  }

  Widget _buildDefaultOffer(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Preview HTML by default?',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'HTML previews run local JavaScript. This setting applies to all SFTP hosts.',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              AdaptiveButtonRow(
                children: [
                  Tooltip(
                    message: 'Dismiss offer',
                    child: OutlinedButton(
                      onPressed: () => setState(() => _offerDismissed = true),
                      child: const Text('Not now'),
                    ),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 14,
                      ),
                    ),
                    onPressed: _enableDefaultPreview,
                    child: const Text('Enable for all'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _enableDefaultPreview() async {
    try {
      await ref
          .read(sftpPreviewHtmlByDefaultNotifierProvider.notifier)
          .setEnabled(enabled: true);
    } on Exception {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not save the HTML preview setting.'),
        ),
      );
    }
  }

  Future<void> _edit() async {
    setState(() => _editing = true);
    try {
      final saved = await widget.edit!(_path);
      if (saved && mounted) _refresh();
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final previewByDefault = ref.watch(
      sftpPreviewHtmlByDefaultNotifierProvider,
    );
    final title = Text(
      path.posix.basename(_path),
      overflow: TextOverflow.ellipsis,
    );
    final controls = [
      IconButton(
        tooltip: 'Back',
        icon: const Icon(Icons.arrow_back),
        onPressed: _canGoBack ? controller?.goBack : null,
      ),
      IconButton(
        tooltip: 'Forward',
        icon: const Icon(Icons.arrow_forward),
        onPressed: _canGoForward ? controller?.goForward : null,
      ),
      IconButton(
        tooltip: 'Reload',
        icon: const Icon(Icons.refresh),
        onPressed: _loading && _error == null ? null : _refresh,
      ),
      if (widget.edit != null)
        IconButton(
          tooltip: 'Edit source',
          icon: const Icon(Icons.code),
          onPressed: !_editing && isHtmlFileName(_path) ? _edit : null,
        ),
    ];
    final body = SafeArea(
      top: false,
      child: LayoutBuilder(
        builder: (context, limits) => Column(
          children: [
            if (widget.draft != null)
              Row(
                children: [
                  const SizedBox(width: 16),
                  Expanded(child: title),
                  ...controls,
                ],
              ),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (controller != null) WebViewWidget(controller: controller),
                  if (_error case final message?)
                    ColoredBox(
                      color: Theme.of(context).colorScheme.surface,
                      child: BrandErrorState(
                        title: 'HTML preview unavailable',
                        message: message,
                        onRetry: _refresh,
                      ),
                    )
                  else if (_loading)
                    const Align(
                      alignment: Alignment.topCenter,
                      child: LinearProgressIndicator(),
                    ),
                ],
              ),
            ),
            if (controller != null &&
                _error == null &&
                !previewByDefault &&
                !_offerDismissed)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: limits.maxHeight * .45),
                child: SingleChildScrollView(
                  child: _buildDefaultOffer(context),
                ),
              ),
          ],
        ),
      ),
    );
    if (widget.draft != null) return body;
    return PopScope(
      canPop: !_canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canGoBack) unawaited(controller?.goBack());
      },
      child: Scaffold(
        appBar: VerticalBarAppBar(
          AppBar(
            leading: IconButton(
              tooltip: 'Close',
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.pop(context),
            ),
            titleSpacing: 0,
            title: title,
            actions: controls,
          ),
        ),
        body: body,
      ),
    );
  }
}
